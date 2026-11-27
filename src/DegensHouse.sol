// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "./interfaces/IDegensHouse.sol";
import {Tables} from "./lib/Tables.sol";
import {LaxGateway} from "./lib/LaxGateway.sol";
import {BLS} from "./vendor/bls-bn254/BLS.sol";

/// @title Degens Casino house
/// @notice One immutable codebase, deployed twice (SPEC 3.1-3.3): the LAX house takes native LAX through the
///         LithoVM gateway; the LITHO house (asset = address(0)) takes native LITHO as msg.value.
///         Normative: interfaces/README.md (tables, the draw, settling, refunds, the daily cap, the guardian).
contract DegensHouse is IDegensHouse {
    uint256 internal constant _DRAND_GENESIS = 1727521075;
    uint256 internal constant _DRAND_PERIOD = 3;
    uint64 internal constant _TARGET_OFFSET = 10;
    uint256 internal constant _REFUND_DELAY = 72 hours;
    uint256 internal constant _WITHDRAWAL_DELAY = 48 hours;
    uint8 internal constant _MAX_ROUNDS = 20;
    uint256 internal constant _PAYOUT_GAS_FLOOR = 350_000;
    uint256 internal constant _BPS = 10_000;
    bytes internal constant _DST = bytes("BLS_SIG_BN254G1_XMD:KECCAK-256_SVDW_RO_NUL_");

    address internal immutable _owner;
    address internal immutable _asset; // address(0) = native LITHO
    uint256 internal immutable _pk0;
    uint256 internal immutable _pk1;
    uint256 internal immutable _pk2;
    uint256 internal immutable _pk3;
    uint256 internal immutable _riskBpsMin;
    uint256 internal immutable _riskBpsMax;
    uint256 internal immutable _maxPayoutMin;
    uint256 internal immutable _maxPayoutMax;
    uint256 internal immutable _minStakeMin;
    uint256 internal immutable _minStakeMax;
    uint256 internal immutable _dailyLossCapMin;
    uint256 internal immutable _dailyLossCapMax;

    // Counts. held >= reserved + totalClaimable while nobody burns the house's tokens.
    uint128 internal _held;
    uint128 internal _reserved;
    uint128 internal _totalClaimable;
    uint64 internal _nextBetId;
    uint32 internal _openBets;
    uint8 internal _lock; // 1 = free, 2 = entered

    // Settings (inside the immutable bounds, all of which fit these widths).
    uint16 internal _riskBps;
    uint96 internal _maxPayout;
    uint96 internal _minStake;
    uint128 internal _dailyLossCap;

    address internal _guardian;
    bool internal _newBetsPaused;

    struct Withdrawal {
        address to;
        uint64 executableAt; // 0 = none pending
        uint256 amount;
    }

    Withdrawal internal _withdrawal;

    // The daily loss cap: today's net (payouts - stakes of bets settled today, UTC) and whether it tripped.
    uint64 internal _day;
    int128 internal _dayNet;
    bool internal _dayTripped;

    /// One bet in at most four slots; a plain bet() writes two. Amounts fit 96 bits: a bet's reserve is capped by
    /// maxPayout (<= 2^96 at deploy), and its stake by maxStake, at most (maxPayout + 1) x 10,000 / 100. A drand round
    /// fits 32 bits for 400 years.
    struct BetData {
        // slot 0, written by every bet
        address payer;
        uint8 game;
        uint32 choice;
        uint8 rounds;
        bool winningsOnly;
        BetStatus status;
        uint32 targetRound;
        // slot 1, written by every bet
        uint96 stake;
        uint96 reserved;
        uint64 prevBetId;
        // slot 2, written only by a betFor whose payoutTo isn't the payer; zero means "the payer"
        address payoutTo;
        // slot 3, written at settlement
        bytes20 entries; // one table-entry index per round
        uint96 payout;
    }

    mapping(uint256 => BetData) internal _bets;
    mapping(address => uint256) internal _lastBetOf;
    mapping(address => uint256) internal _claimable;

    constructor(
        address owner_,
        address guardian_,
        address asset_,
        uint256[4] memory drandPublicKey,
        uint256[8] memory bounds,
        uint256[4] memory launchLimits
    ) {
        require(owner_ != address(0), "owner is zero");
        require(BLS.isValidPublicKey(drandPublicKey), "drand key not on G2 (swap each word pair)");
        require(bounds[1] <= _BPS, "riskBps bound above 100%");
        for (uint256 i = 0; i < 8; i += 2) {
            require(bounds[i] <= bounds[i + 1], "bound min above max");
        }
        // A stake can reach about 100x the max payout (the lowest top multiplier is 0.01x, winnings-only Crash 1.01x),
        // so this keeps every stake, reserve and payout inside the 96-bit fields of a bet.
        require(bounds[3] <= type(uint96).max / 100 && bounds[5] <= type(uint96).max, "bound too large");
        require(bounds[7] <= type(uint128).max, "bound too large");
        _owner = owner_;
        _asset = asset_;
        (_pk0, _pk1, _pk2, _pk3) = (drandPublicKey[0], drandPublicKey[1], drandPublicKey[2], drandPublicKey[3]);
        (_riskBpsMin, _riskBpsMax, _maxPayoutMin, _maxPayoutMax) = (bounds[0], bounds[1], bounds[2], bounds[3]);
        (_minStakeMin, _minStakeMax, _dailyLossCapMin, _dailyLossCapMax) = (bounds[4], bounds[5], bounds[6], bounds[7]);
        _nextBetId = 1;
        _lock = 1;
        _setLimits(launchLimits[0], launchLimits[1], launchLimits[2], launchLimits[3]);
        _guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    modifier onlyOwner() {
        if (msg.sender != _owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        require(_lock == 1); // no reason string: it never fires from a legitimate call, and bytecode is tight
        _lock = 2;
        _;
        _lock = 1;
    }

    /// LITHO top-ups from anyone, uncounted until sync(). The LAX house takes no LITHO.
    receive() external payable {
        if (_asset != address(0)) revert UnexpectedValue();
    }

    // ---------------------------------------------------------------- players and anyone

    function bet(uint8 game, uint32 choice, uint256 stake, uint8 rounds)
        external
        payable
        nonReentrant
        returns (uint256)
    {
        return _placeBet(game, choice, stake, rounds, msg.sender, false);
    }

    function betFor(uint8 game, uint32 choice, uint256 stake, uint8 rounds, address payoutTo, bool winningsOnly)
        external
        payable
        nonReentrant
        returns (uint256)
    {
        return _placeBet(game, choice, stake, rounds, payoutTo, winningsOnly);
    }

    function settle(uint64 round, uint256[2] calldata signature, uint256[] calldata betIds) external nonReentrant {
        uint256 publishedAt = roundTime(round);
        if (block.timestamp < publishedAt) revert NotSettleableYet(round, publishedAt);
        _verifyBeacon(round, signature);

        // Effects first: every listed bet's result is stored, and today's net updated, before any payout is pushed.
        uint256[] memory toPay = new uint256[](betIds.length);
        uint256 settled;
        int256 net;
        for (uint256 j = 0; j < betIds.length; j++) {
            (bool open, int256 betNet, bool pays) = _settleOne(betIds[j], round, signature);
            if (!open) continue;
            net += betNet;
            if (pays) toPay[settled] = betIds[j];
            settled++;
        }
        if (settled == 0) revert NothingToSettle();
        _addToToday(net);

        for (uint256 j = 0; j < settled; j++) {
            uint256 id = toPay[j];
            if (id != 0) _push(id, _payoutTo(_bets[id]), _bets[id].payout);
        }
    }

    function claim(address player) external nonReentrant {
        uint256 amount = _claimable[player];
        if (amount == 0) revert NothingToClaim(player);
        _claimable[player] = 0;
        _totalClaimable -= uint128(amount);
        _held = _held > amount ? _held - uint128(amount) : 0;
        if (!_send(player, amount)) revert ClaimSendFailed(player);
        emit Claimed(player, amount);
    }

    function refund(uint256 betId) external nonReentrant {
        BetData storage b = _bets[betId];
        if (b.status == BetStatus.None) revert UnknownBet(betId);
        if (b.status != BetStatus.Open) revert BetNotOpen(betId);
        uint256 refundableAt = roundTime(b.targetRound) + _REFUND_DELAY;
        if (block.timestamp < refundableAt) revert NotRefundableYet(betId, refundableAt);
        b.status = BetStatus.Refunded;
        _reserved -= b.reserved;
        _openBets -= 1;
        uint256 amount = uint256(b.stake) * b.rounds;
        emit BetRefunded(betId, b.payer, amount);
        _push(betId, b.payer, amount);
    }

    function sync() external nonReentrant {
        uint256 balance;
        if (_asset == address(0)) {
            balance = address(this).balance;
        } else {
            bool ok;
            (ok, balance) = LaxGateway.balanceOf(_asset, address(this));
            if (!ok) revert BalanceReadFailed();
        }
        if (balance > type(uint128).max) revert BalanceReadFailed(); // never for LAX or LITHO supplies
        emit BankrollSynced(_held, balance);
        _held = uint128(balance);
    }

    // ---------------------------------------------------------------- owner

    function setNewBetsPaused(bool paused) external onlyOwner {
        _newBetsPaused = paused;
        emit NewBetsPauseSet(paused);
    }

    function setLimits(uint256 riskBps, uint256 maxPayout, uint256 minStake, uint256 dailyLossCap) external onlyOwner {
        _setLimits(riskBps, maxPayout, minStake, dailyLossCap);
    }

    function announceWithdrawal(address to, uint256 amount) external onlyOwner {
        if (_withdrawal.executableAt != 0) revert WithdrawalPending();
        uint256 at = block.timestamp + _WITHDRAWAL_DELAY;
        _withdrawal = Withdrawal(to, uint64(at), amount);
        emit WithdrawalAnnounced(to, amount, at);
    }

    function executeWithdrawal() external onlyOwner nonReentrant {
        Withdrawal memory w = _withdrawal;
        if (w.executableAt == 0) revert NoWithdrawalPending();
        if (block.timestamp < w.executableAt) revert WithdrawalNotReady(w.executableAt);
        uint256 unreserved = _unreserved();
        if (w.amount > unreserved) revert WithdrawalAboveUnreserved(unreserved);
        delete _withdrawal;
        _held -= uint128(w.amount);
        if (!_send(w.to, w.amount)) revert WithdrawalSendFailed();
        emit WithdrawalExecuted(w.to, w.amount);
    }

    function cancelWithdrawal() external onlyOwner {
        Withdrawal memory w = _withdrawal;
        if (w.executableAt == 0) revert NoWithdrawalPending();
        delete _withdrawal;
        emit WithdrawalCancelled(w.to, w.amount);
    }

    function setGuardian(address guardian_) external onlyOwner {
        _guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    /// Exactly setNewBetsPaused(true), for the guardian only. Nothing else.
    function guardianPause() external {
        if (msg.sender != _guardian || msg.sender == address(0)) revert NotGuardian();
        _newBetsPaused = true;
        emit NewBetsPauseSet(true);
    }

    // ---------------------------------------------------------------- views

    /// An unknown id gives an empty Bet (status None).
    function getBet(uint256 betId) external view returns (Bet memory) {
        return _view(betId);
    }

    /// Walks the player's list (lastBetOf, then each bet's prevBetId). When `beforeId` is one of the player's own
    /// bets, the walk starts just below it without scanning the newer ones.
    function betsOf(address player, uint256 beforeId, uint256 max) external view returns (Bet[] memory out) {
        uint256 id = _lastBetOf[player];
        if (beforeId != 0) {
            if (_payoutTo(_bets[beforeId]) == player) id = _bets[beforeId].prevBetId;
            while (id >= beforeId) id = _bets[id].prevBetId; // id 0 ends the walk
        }
        uint256 n;
        for (uint256 j = id; j != 0 && n < max; j = _bets[j].prevBetId) n++;
        out = new Bet[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = _view(id);
            id = _bets[id].prevBetId;
        }
    }

    function lastBetOf(address player) external view returns (uint256) {
        return _lastBetOf[player];
    }

    function nextBetId() external view returns (uint256) {
        return _nextBetId;
    }

    function claimable(address player) external view returns (uint256) {
        return _claimable[player];
    }

    function outcomeTable(uint8 game, uint32 choice, bool winningsOnly)
        external
        pure
        returns (uint256[] memory weights, uint256[] memory multipliers)
    {
        return Tables.build(game, choice, winningsOnly);
    }

    function maxStake(uint8 game, uint32 choice, uint8 rounds, bool winningsOnly) external view returns (uint256) {
        uint256 top = _top(game, choice, winningsOnly);
        _checkRounds(rounds);
        return _maxStakeFor(top, rounds);
    }

    function limits() external view returns (uint256, uint256, uint256, uint256) {
        return (_riskBps, _maxPayout, _minStake, _dailyLossCap);
    }

    function limitBounds() external view returns (uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256) {
        return (
            _riskBpsMin,
            _riskBpsMax,
            _maxPayoutMin,
            _maxPayoutMax,
            _minStakeMin,
            _minStakeMax,
            _dailyLossCapMin,
            _dailyLossCapMax
        );
    }

    function bankroll()
        external
        view
        returns (
            uint256 held,
            uint256 reserved,
            uint256 totalClaimable,
            uint256 unreserved,
            uint256 maxPayoutNow,
            uint256 openBets
        )
    {
        (held, reserved, totalClaimable, openBets) = (_held, _reserved, _totalClaimable, _openBets);
        unreserved = _unreserved();
        maxPayoutNow = _maxPayoutNow();
    }

    /// reopensAt is the next 00:00 UTC while the cap is reached, else 0.
    function today() external view returns (int256 netLoss, uint256 cap, bool capReached, uint256 reopensAt) {
        uint256 day;
        (netLoss, capReached, day) = _today();
        cap = _dailyLossCap;
        if (capReached) reopensAt = (day + 1) * 1 days;
    }

    function newBetsPaused() external view returns (bool) {
        return _newBetsPaused;
    }

    function asset() external view returns (address) {
        return _asset;
    }

    function guardian() external view returns (address) {
        return _guardian;
    }

    function pendingWithdrawal() external view returns (address to, uint256 amount, uint256 executableAt) {
        return (_withdrawal.to, _withdrawal.amount, _withdrawal.executableAt);
    }

    function roundAt(uint256 timestamp) public pure returns (uint64) {
        return uint64((timestamp - _DRAND_GENESIS) / _DRAND_PERIOD + 1);
    }

    function roundTime(uint64 round) public pure returns (uint256) {
        return _DRAND_GENESIS + (uint256(round) - 1) * _DRAND_PERIOD;
    }

    function owner() external view returns (address) {
        return _owner;
    }

    /// The house's token: LAX v13 for the LAX house, address(0) for the LITHO house (the same as asset()).
    function LAX() external view returns (address) {
        return _asset;
    }

    function DRAND_GENESIS() external pure returns (uint256) {
        return _DRAND_GENESIS;
    }

    function DRAND_PERIOD() external pure returns (uint256) {
        return _DRAND_PERIOD;
    }

    function TARGET_OFFSET() external pure returns (uint64) {
        return _TARGET_OFFSET;
    }

    function REFUND_DELAY() external pure returns (uint256) {
        return _REFUND_DELAY;
    }

    function WITHDRAWAL_DELAY() external pure returns (uint256) {
        return _WITHDRAWAL_DELAY;
    }

    function MAX_ROUNDS() external pure returns (uint8) {
        return _MAX_ROUNDS;
    }

    function PAYOUT_GAS_FLOOR() external pure returns (uint256) {
        return _PAYOUT_GAS_FLOOR;
    }

    // ---------------------------------------------------------------- internals

    /// drand evmnet verification, step for step as anyrand's DrandBeacon.verifyBeaconRound (MIT, src/vendor):
    /// message = keccak256(round as 8 big-endian bytes) hashed to G1 under DST, then one pairing check.
    /// A failed precompile call trips the assert (ticket 08, rule 3): a starved verifier reverts, and never reports
    /// a good signature as invalid.
    function _verifyBeacon(uint64 round, uint256[2] calldata signature) internal view {
        bytes memory hashedRound = new bytes(32);
        assembly {
            mstore(0x00, round)
            mstore(add(0x20, hashedRound), keccak256(0x18, 0x08))
        }
        uint256[2] memory message = BLS.hashToPoint(_DST, hashedRound);
        uint256[2] memory sig = signature;
        if (!BLS.isValidSignature(sig)) revert InvalidBeacon(round);
        (bool pairingSuccess, bool callSuccess) = BLS.verifySingle(sig, [_pk0, _pk1, _pk2, _pk3], message);
        assert(callSuccess);
        if (!pairingSuccess) revert InvalidBeacon(round);
    }

    /// Stores one bet's result. Returns open = false for a bet that is no longer open (skipped).
    function _settleOne(uint256 id, uint64 round, uint256[2] calldata signature)
        internal
        returns (bool open, int256 net, bool pays)
    {
        BetData storage b = _bets[id];
        if (b.status == BetStatus.None) revert UnknownBet(id);
        if (b.targetRound != round) revert WrongRound(id, b.targetRound);
        if (b.status != BetStatus.Open) return (false, 0, false);
        (uint256 payout, bytes20 entries) = _draw(b, id, signature);
        b.status = BetStatus.Settled;
        b.payout = uint96(payout);
        b.entries = entries;
        _reserved -= b.reserved;
        _openBets -= 1;
        emit BetSettled(id, _payoutTo(b), round, signature, _entries(entries, b.rounds), payout);
        return (true, int256(payout) - int256(uint256(b.stake) * b.rounds), payout > 0);
    }

    /// README "The draw": r_i = uint256(keccak256(abi.encode(s0, s1, betId, i))) % W; the entry whose cumulative
    /// weight range holds r_i pays floor(stake x m / 10,000) for round i.
    function _draw(BetData storage b, uint256 id, uint256[2] calldata sig)
        internal
        view
        returns (uint256 payout, bytes20 entries)
    {
        (uint256[] memory w, uint256[] memory m) = Tables.build(b.game, b.choice, b.winningsOnly);
        uint256 total;
        for (uint256 k = 0; k < w.length; k++) {
            total += w[k];
        }
        uint256 stake = b.stake;
        uint8 rounds = b.rounds;
        for (uint256 i = 0; i < rounds; i++) {
            uint256 r = uint256(keccak256(abi.encode(sig[0], sig[1], id, i))) % total;
            uint256 k;
            uint256 acc = w[0];
            while (r >= acc) {
                k++;
                acc += w[k];
            }
            payout += stake * m[k] / _BPS;
            entries |= bytes20(bytes1(uint8(k))) >> (8 * i);
        }
    }

    /// Pays `amount` to `to`, or credits it as claimable if the token refuses (LAX paused or frozen; a LITHO
    /// recipient that reverts). Never below the gas floor, so running out of gas can't turn a payout into a credit.
    function _push(uint256 id, address to, uint256 amount) internal {
        if (gasleft() < _PAYOUT_GAS_FLOOR) revert PayoutGasTooLow();
        bool ok;
        if (_asset == address(0)) {
            assembly {
                ok := call(50000, to, amount, 0, 0, 0, 0) // a capped native push; no return data copied
            }
        } else {
            ok = LaxGateway.transfer(_asset, to, amount);
        }
        if (ok) {
            _held = _held > amount ? _held - uint128(amount) : 0;
        } else {
            _claimable[to] += amount;
            _totalClaimable += uint128(amount);
            emit PayoutDeferred(id, to, amount);
        }
    }

    function _placeBet(uint8 game, uint32 choice, uint256 stake, uint8 rounds, address payoutTo, bool winningsOnly)
        internal
        returns (uint256 id)
    {
        uint256 reserved = _checkBet(game, choice, stake, rounds, payoutTo, winningsOnly);
        uint256 total = stake * rounds;
        if (_asset == address(0)) {
            if (msg.value != total) revert WrongValue(total);
        } else if (msg.value != 0) {
            revert UnexpectedValue();
        }
        id = _record(game, choice, stake, rounds, payoutTo, winningsOnly, reserved);
        _held += uint128(total);
        if (_asset != address(0) && !LaxGateway.transferFrom(_asset, msg.sender, address(this), total)) {
            revert StakePullFailed();
        }
    }

    /// Every bet-time rule but the stake's arrival. Returns the bet's reserve: rounds x floor(stake x top / 10,000).
    function _checkBet(uint8 game, uint32 choice, uint256 stake, uint8 rounds, address payoutTo, bool winningsOnly)
        internal
        view
        returns (uint256 reserved)
    {
        if (_newBetsPaused) revert NewBetsArePaused();
        (, bool capReached, uint256 day) = _today();
        if (capReached) revert DailyLossCapReached((day + 1) * 1 days);
        uint256 top = _top(game, choice, winningsOnly);
        _checkRounds(rounds);
        if (payoutTo == address(0) || payoutTo == address(this)) revert BadPayoutTo();
        if (stake < _minStake) revert StakeBelowMin(_minStake);
        uint256 max = _maxStakeFor(top, rounds); // before this bet's own stake is counted, as maxStake() reports
        if (stake > max) revert StakeAboveMax(max);
        reserved = rounds * (stake * top / _BPS);
    }

    function _record(
        uint8 game,
        uint32 choice,
        uint256 stake,
        uint8 rounds,
        address payoutTo,
        bool winningsOnly,
        uint256 reserved
    ) internal returns (uint256 id) {
        id = _nextBetId;
        uint64 target = roundAt(block.timestamp) + _TARGET_OFFSET;
        BetData storage b = _bets[id];
        b.payer = msg.sender;
        b.game = game;
        b.choice = choice;
        b.rounds = rounds;
        b.winningsOnly = winningsOnly;
        b.status = BetStatus.Open;
        b.targetRound = uint32(target);
        b.stake = uint96(stake);
        b.reserved = uint96(reserved);
        b.prevBetId = uint64(_lastBetOf[payoutTo]);
        if (payoutTo != msg.sender) b.payoutTo = payoutTo; // slots 2 and 3 stay untouched for a plain bet
        _lastBetOf[payoutTo] = id;
        _nextBetId = uint64(id + 1);
        _openBets += 1;
        _reserved += uint128(reserved);
        emit BetPlaced(id, msg.sender, payoutTo, game, choice, stake, rounds, winningsOnly, target, reserved);
    }

    /// The table's top multiplier. Also re-checks that the table returns <= 99% (README "Tables"); every built-in
    /// table does, so the BadChoice here is unreachable unless Tables is broken.
    function _top(uint8 game, uint32 choice, bool winningsOnly) internal pure returns (uint256 top) {
        (uint256[] memory w, uint256[] memory m) = Tables.build(game, choice, winningsOnly);
        uint256 total;
        uint256 paid;
        for (uint256 k = 0; k < w.length; k++) {
            total += w[k];
            paid += w[k] * m[k];
            if (m[k] > top) top = m[k];
        }
        if (100 * paid > 99 * total * _BPS) revert BadChoice(game, choice);
    }

    function _checkRounds(uint8 rounds) internal pure {
        if (rounds == 0 || rounds > _MAX_ROUNDS) revert BadRounds(rounds);
    }

    /// The largest s with rounds x floor(s x top / 10,000) <= maxPayoutNow.
    function _maxStakeFor(uint256 top, uint8 rounds) internal view returns (uint256) {
        uint256 perRound = _maxPayoutNow() / rounds;
        return ((perRound + 1) * _BPS - 1) / top;
    }

    /// A send with no catch: LAX through the gateway, or LITHO with all gas forwarded (claims and withdrawals).
    function _send(address to, uint256 amount) internal returns (bool ok) {
        if (_asset != address(0)) return LaxGateway.transfer(_asset, to, amount);
        assembly {
            ok := call(gas(), to, amount, 0, 0, 0, 0)
        }
    }

    function _view(uint256 betId) internal view returns (Bet memory v) {
        BetData storage b = _bets[betId];
        if (b.status == BetStatus.None) return v;
        v = Bet({
            id: betId,
            payer: b.payer,
            payoutTo: _payoutTo(b),
            game: b.game,
            choice: b.choice,
            rounds: b.rounds,
            winningsOnly: b.winningsOnly,
            status: b.status,
            targetRound: b.targetRound,
            stake: b.stake,
            reserved: b.reserved,
            payout: b.payout,
            entries: b.status == BetStatus.Settled ? _entries(b.entries, b.rounds) : bytes(""),
            prevBetId: b.prevBetId
        });
    }

    function _payoutTo(BetData storage b) internal view returns (address) {
        address to = b.payoutTo;
        return to == address(0) ? b.payer : to;
    }

    function _entries(bytes20 packed, uint8 rounds) internal pure returns (bytes memory out) {
        out = new bytes(rounds);
        for (uint256 i = 0; i < rounds; i++) {
            out[i] = packed[i];
        }
    }

    function _setLimits(uint256 riskBps, uint256 maxPayout, uint256 minStake, uint256 dailyLossCap) internal {
        if (riskBps < _riskBpsMin || riskBps > _riskBpsMax) revert LimitOutOfRange(0, riskBps);
        if (maxPayout < _maxPayoutMin || maxPayout > _maxPayoutMax) revert LimitOutOfRange(1, maxPayout);
        if (minStake < _minStakeMin || minStake > _minStakeMax) revert LimitOutOfRange(2, minStake);
        if (dailyLossCap < _dailyLossCapMin || dailyLossCap > _dailyLossCapMax) {
            revert LimitOutOfRange(3, dailyLossCap);
        }
        (_riskBps, _maxPayout, _minStake, _dailyLossCap) =
            (uint16(riskBps), uint96(maxPayout), uint96(minStake), uint128(dailyLossCap));
        emit LimitsSet(riskBps, maxPayout, minStake, dailyLossCap);
    }

    /// Today's net and whether new bets are closed: the cap tripped today (it stays tripped until 00:00 UTC, even if
    /// later settles bring the net back down), or today's net is at or above the cap now (after a lowered cap).
    function _today() internal view returns (int256 net, bool capReached, uint256 day) {
        day = block.timestamp / 1 days;
        bool tripped;
        if (_day == day) (net, tripped) = (_dayNet, _dayTripped);
        capReached = tripped || net >= int256(uint256(_dailyLossCap));
    }

    /// Adds a settle's net to today's, and trips the cap on the settle that first takes it there.
    function _addToToday(int256 net) internal {
        (int256 current,, uint256 day) = _today();
        bool tripped = _day == day && _dayTripped;
        current += net;
        if (!tripped && current >= int256(uint256(_dailyLossCap))) {
            tripped = true;
            emit DailyLossCapTripped(day, current, _dailyLossCap);
        }
        (_day, _dayNet, _dayTripped) = (uint64(day), int128(current), tripped);
    }

    /// held - reserved - totalClaimable, or 0 if a burn has taken the count below what is owed.
    function _unreserved() internal view returns (uint256) {
        uint256 owed = uint256(_reserved) + _totalClaimable;
        return _held > owed ? _held - owed : 0;
    }

    function _maxPayoutNow() internal view returns (uint256) {
        uint256 byRisk = _unreserved() * _riskBps / _BPS;
        return byRisk < _maxPayout ? byRisk : _maxPayout;
    }
}
