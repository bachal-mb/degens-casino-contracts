// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensPromo} from "./interfaces/IDegensPromo.sol";
import {IDegensHouse} from "./interfaces/IDegensHouse.sol";
import {LaxGateway} from "./lib/LaxGateway.sol";

/// @title Degens Casino free bets
/// @notice Holds the promo pool and players' free-bet credit, and bets through the LAX house as an ordinary bettor:
///         betFor(..., payoutTo = the player, winningsOnly = true). SPEC 3.4; README "Promo" is normative.
contract DegensPromo is IDegensPromo {
    uint256 internal constant _MIN_GRANT = 5 ether; // a grant is a whole number of LAX in [5, 20]: the voucher names it
    uint256 internal constant _MAX_GRANT = 20 ether;
    uint256 internal constant _MAX_TOTAL_GRANTS = 10_000; // the most setMaxGrants can allow
    uint256 internal constant _CREDIT_LIFETIME = 7 days;
    uint256 internal constant _VALUE_CAP_BPS = 7_000;
    uint256 internal constant _WITHDRAWAL_DELAY = 48 hours;
    uint256 internal constant _BPS = 10_000;
    uint256 internal constant _MAX_GRANT_CAP = 1_000;

    bytes32 internal constant _DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant _FREE_BET_TYPEHASH = keccak256(
        "FreeBet(address player,string game,uint32 choice,uint256 stakeLAX,uint8 rounds,uint256 nonce,uint256 deadline)"
    );
    bytes32 internal constant _VOUCHER_TYPEHASH = keccak256("Voucher(address player,uint256 amount,uint256 expiresAt)");
    string internal constant _NAME = "Degens Casino Free Bets";
    string internal constant _VERSION = "1";

    address internal immutable _owner;
    IDegensHouse internal immutable _house;
    address internal immutable _lax;

    address internal _signer;
    address internal _guardian;
    bool internal _claimsPaused;
    uint8 internal _lock; // 1 = free, 2 = entered
    uint256 internal _dailyGrantCap;
    uint256 internal _held;
    uint64 internal _grantDay;
    uint64 internal _grantsUsed;
    uint64 internal _grantsTotal; // grants ever made; claims stop at _maxGrants ("first 1000 users", 2026-11-28)
    uint64 internal _maxGrants;

    struct Credit {
        uint128 amount;
        uint64 expiresAt;
        bool granted;
    }

    mapping(address => Credit) internal _credit;
    /// Credit by UTC expiry day. Outstanding credit = the buckets from today on, so no sweep is ever needed.
    mapping(uint256 => uint256) internal _bucket;
    mapping(address => mapping(uint256 => bool)) internal _nonceUsed;
    mapping(uint256 => bool) internal _restored;

    struct Withdrawal {
        address to;
        uint64 executableAt; // 0 = none pending
        uint256 amount;
    }

    Withdrawal internal _withdrawal;

    constructor(
        address owner_,
        address house_,
        address signer_,
        address guardian_,
        uint256 dailyGrantCap_,
        uint256 maxGrants_
    ) {
        require(owner_ != address(0) && house_ != address(0), "zero address");
        address lax = IDegensHouse(house_).asset();
        require(lax != address(0), "not a LAX house");
        _owner = owner_;
        _house = IDegensHouse(house_);
        _lax = lax;
        _lock = 1;
        _setDailyGrantCap(dailyGrantCap_);
        _setMaxGrants(maxGrants_);
        _signer = signer_;
        emit SignerSet(signer_);
        _guardian = guardian_;
        emit GuardianSet(guardian_);
        // Safe at any size: the house only ever pulls from its caller, and only this contract calls betFor from here.
        require(LaxGateway.approve(lax, house_, type(uint256).max), "gateway approve failed");
    }

    modifier onlyOwner() {
        if (msg.sender != _owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        require(_lock == 1);
        _lock = 2;
        _;
        _lock = 1;
    }

    // ---------------------------------------------------------------- anyone

    function claimAndBet(
        Voucher calldata voucher,
        bytes calldata voucherSignature,
        FreeBet calldata request,
        bytes calldata requestSignature
    ) external nonReentrant returns (uint256) {
        bytes32 voucherHash = keccak256(abi.encode(_VOUCHER_TYPEHASH, voucher.player, voucher.amount, voucher.expiresAt));
        address from = _recover(_typedHash(voucherHash), voucherSignature);
        if (from == address(0) || from != _signer || voucher.player != request.player) revert BadVoucher();
        if (block.timestamp >= voucher.expiresAt) revert VoucherExpired(voucher.expiresAt);
        uint256 grant = voucher.amount;
        // Bounded here too, so even the voucher key can't grant more than 20 LAX to an address.
        if (grant < _MIN_GRANT || grant > _MAX_GRANT || grant % 1 ether != 0) revert GrantOutOfRange(grant);
        Credit storage c = _credit[request.player];
        if (c.granted) revert AlreadyGranted(request.player);
        if (_claimsPaused) revert ClaimsArePaused();
        if (_grantsTotal >= _maxGrants) revert GrantsExhausted(_maxGrants);
        uint256 unallocated = _unallocated();
        if (unallocated < grant) revert PromoRunOut(unallocated);
        uint256 day = block.timestamp / 1 days;
        uint256 used = _grantDay == day ? _grantsUsed : 0;
        if (used >= _dailyGrantCap) revert DailyGrantCapReached((day + 1) * 1 days);

        (_grantDay, _grantsUsed, _grantsTotal) = (uint64(day), uint64(used + 1), _grantsTotal + 1);
        uint256 expiresAt = block.timestamp + _CREDIT_LIFETIME;
        (c.amount, c.expiresAt, c.granted) = (uint128(grant), uint64(expiresAt), true);
        _bucket[expiresAt / 1 days] += grant;
        emit GrantClaimed(request.player, grant, expiresAt);
        return _placeFreeBet(request, requestSignature);
    }

    function placeFreeBet(FreeBet calldata request, bytes calldata requestSignature)
        external
        nonReentrant
        returns (uint256)
    {
        return _placeFreeBet(request, requestSignature);
    }

    /// README "Promo", refundFreeBet. The LAX this brings back is counted as it arrives: a refund pushed to this
    /// contract, then anything the house holds as claimable for it. If someone already refunded the bet at the house,
    /// the push landed uncounted, so the count is re-read from the gateway before the credit is restored. That keeps
    /// held <= the real balance, and held >= outstanding credit.
    function refundFreeBet(uint256 betId) external nonReentrant {
        IDegensHouse.Bet memory b = _house.getBet(betId);
        if (b.payer != address(this)) revert NotAFreeBet(betId);
        if (_restored[betId]) revert AlreadyRestored(betId);
        uint256 amount = b.stake * b.rounds;
        bool refundedElsewhere = b.status == IDegensHouse.BetStatus.Refunded;
        if (!refundedElsewhere) {
            uint256 owedBefore = _house.claimable(address(this));
            _house.refund(betId); // NotRefundableYet or BetNotOpen bubble up
            uint256 deferred = _house.claimable(address(this)) - owedBefore;
            _held += amount - deferred;
        }
        uint256 owed = _house.claimable(address(this));
        if (owed > 0) {
            _house.claim(address(this)); // ClaimSendFailed bubbles up while LAX still refuses
            _held += owed;
        }
        if (refundedElsewhere) _sync();

        _restored[betId] = true;
        Credit storage c = _credit[b.payoutTo];
        bool toPool = block.timestamp >= c.expiresAt;
        if (!toPool) {
            c.amount += uint128(amount);
            _bucket[c.expiresAt / 1 days] += amount;
        }
        emit CreditRestored(betId, b.payoutTo, amount, toPool);
    }

    function sync() external nonReentrant {
        _sync();
    }

    // ---------------------------------------------------------------- owner

    function setSigner(address signer_) external onlyOwner {
        _signer = signer_;
        emit SignerSet(signer_);
    }

    function setClaimsPaused(bool paused) external onlyOwner {
        _claimsPaused = paused;
        emit ClaimsPauseSet(paused);
    }

    function setDailyGrantCap(uint256 cap) external onlyOwner {
        _setDailyGrantCap(cap);
    }

    function setMaxGrants(uint256 max) external onlyOwner {
        _setMaxGrants(max);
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
        uint256 unallocated = _unallocated();
        if (w.amount > unallocated) revert WithdrawalAboveUnallocated(unallocated);
        delete _withdrawal;
        _held -= w.amount;
        if (!LaxGateway.transfer(_lax, w.to, w.amount)) revert WithdrawalSendFailed();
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

    /// Exactly setClaimsPaused(true), for the guardian only. Nothing else.
    function guardianPause() external {
        if (msg.sender != _guardian || msg.sender == address(0)) revert NotGuardian();
        _claimsPaused = true;
        emit ClaimsPauseSet(true);
    }

    // ---------------------------------------------------------------- views

    /// `credit` is what can still be spent: 0 once `expiresAt` has passed.
    function creditOf(address player) external view returns (uint256 credit, uint256 expiresAt, bool granted) {
        Credit memory c = _credit[player];
        credit = block.timestamp < c.expiresAt ? c.amount : 0;
        return (credit, c.expiresAt, c.granted);
    }

    function pool() external view returns (uint256 held, uint256 outstandingCredit, uint256 unallocated) {
        return (_held, _outstanding(), _unallocated());
    }

    function grants() external view returns (uint256 total, uint256 max) {
        return (_grantsTotal, _maxGrants);
    }

    function grantRange() external pure returns (uint256 min, uint256 max) {
        return (_MIN_GRANT, _MAX_GRANT);
    }

    function grantsToday() external view returns (uint256 used, uint256 cap, uint256 resetsAt) {
        uint256 day = block.timestamp / 1 days;
        return (_grantDay == day ? _grantsUsed : 0, _dailyGrantCap, (day + 1) * 1 days);
    }

    function claimsPaused() external view returns (bool) {
        return _claimsPaused;
    }

    function signer() external view returns (address) {
        return _signer;
    }

    function guardian() external view returns (address) {
        return _guardian;
    }

    function nonceUsed(address player, uint256 nonce) external view returns (bool) {
        return _nonceUsed[player][nonce];
    }

    function freeBetValue(uint8 game, uint32 choice) public view returns (uint256 valueBps, bool allowed) {
        (uint256[] memory w, uint256[] memory m) = _house.outcomeTable(game, choice, true);
        uint256 total;
        uint256 paid;
        for (uint256 k = 0; k < w.length; k++) {
            total += w[k];
            paid += w[k] * m[k];
        }
        // README: 10 x sum(w x m') <= 7 x W x 10,000, which is sum(w x m') <= 7,000 x W.
        return (paid / total, paid <= _VALUE_CAP_BPS * total);
    }

    function creditRestored(uint256 betId) external view returns (bool) {
        return _restored[betId];
    }

    function pendingWithdrawal() external view returns (address to, uint256 amount, uint256 executableAt) {
        return (_withdrawal.to, _withdrawal.amount, _withdrawal.executableAt);
    }

    function eip712Domain()
        external
        view
        returns (bytes1, string memory, string memory, uint256, address, bytes32, uint256[] memory)
    {
        return (hex"0f", _NAME, _VERSION, block.chainid, address(this), bytes32(0), new uint256[](0));
    }

    function owner() external view returns (address) {
        return _owner;
    }

    function house() external view returns (address) {
        return address(_house);
    }

    function LAX() external view returns (address) {
        return _lax;
    }

    function CREDIT_LIFETIME() external pure returns (uint256) {
        return _CREDIT_LIFETIME;
    }

    function VALUE_CAP_BPS() external pure returns (uint256) {
        return _VALUE_CAP_BPS;
    }

    function WITHDRAWAL_DELAY() external pure returns (uint256) {
        return _WITHDRAWAL_DELAY;
    }

    // ---------------------------------------------------------------- internals

    function _placeFreeBet(FreeBet calldata r, bytes calldata signature) internal returns (uint256 betId) {
        if (block.timestamp > r.deadline) revert RequestExpired(r.deadline);
        if (_nonceUsed[r.player][r.nonce]) revert NonceUsed(r.nonce);
        address from = _recover(_typedHash(_freeBetHash(r)), signature);
        if (from == address(0) || from != r.player) revert BadRequestSignature();
        uint8 game = _gameId(r.game);
        if (r.stakeLAX < 1 || r.stakeLAX > 5) revert FreeStakeOutOfRange(r.stakeLAX);
        (uint256 valueBps, bool allowed) = freeBetValue(game, r.choice);
        if (!allowed) revert OverValueCap(valueBps);
        Credit storage c = _credit[r.player];
        if (!c.granted) revert NoCredit(r.player);
        if (block.timestamp >= c.expiresAt) revert CreditExpired(c.expiresAt);
        uint256 total = r.stakeLAX * 1 ether * r.rounds;
        if (c.amount < total) revert CreditTooLow(c.amount);

        _nonceUsed[r.player][r.nonce] = true;
        c.amount -= uint128(total);
        _bucket[c.expiresAt / 1 days] -= total;
        _held = _held > total ? _held - total : 0;
        betId = _house.betFor(game, r.choice, r.stakeLAX * 1 ether, r.rounds, r.player, true);
        emit FreeBetPlaced(betId, r.player, r.nonce, total);
    }

    /// The game's name as the wallet shows it (README "Promo") to the house's game id.
    function _gameId(string calldata name) internal pure returns (uint8) {
        bytes32 h = keccak256(bytes(name));
        if (h == keccak256("Coin Flip")) return 0;
        if (h == keccak256("Dice")) return 1;
        if (h == keccak256("Roulette")) return 2;
        if (h == keccak256("Plinko")) return 3;
        if (h == keccak256("Royal Slots")) return 4;
        if (h == keccak256("Crash")) return 5;
        revert UnknownGameName(name);
    }

    function _freeBetHash(FreeBet calldata r) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                _FREE_BET_TYPEHASH, r.player, keccak256(bytes(r.game)), r.choice, r.stakeLAX, r.rounds, r.nonce, r.deadline
            )
        );
    }

    function _typedHash(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(_DOMAIN_TYPEHASH, keccak256(bytes(_NAME)), keccak256(bytes(_VERSION)), block.chainid, address(this))
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    /// A 65-byte (r, s, v) signature's signer, or address(0) for any malformed, malleable (high s) or failed one.
    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) return address(0);
        return ecrecover(digest, v, r, s);
    }

    /// Credit in the buckets from today on. A grant lasts 7 days, so no bucket lies more than 7 days ahead.
    function _outstanding() internal view returns (uint256 sum) {
        uint256 today_ = block.timestamp / 1 days;
        for (uint256 d = today_; d <= today_ + _CREDIT_LIFETIME / 1 days; d++) {
            sum += _bucket[d];
        }
    }

    function _unallocated() internal view returns (uint256) {
        uint256 owed = _outstanding();
        return _held > owed ? _held - owed : 0;
    }

    function _sync() internal {
        (bool ok, uint256 balance) = LaxGateway.balanceOf(_lax, address(this));
        if (!ok) revert BalanceReadFailed();
        emit PoolSynced(_held, balance);
        _held = balance;
    }

    function _setDailyGrantCap(uint256 cap) internal {
        if (cap == 0 || cap > _MAX_GRANT_CAP) revert CapOutOfRange(cap);
        _dailyGrantCap = cap;
        emit DailyGrantCapSet(cap);
    }

    /// Never below the grants already made, so a lowered cap only stops new claims.
    function _setMaxGrants(uint256 max) internal {
        if (max == 0 || max < _grantsTotal || max > _MAX_TOTAL_GRANTS) revert MaxGrantsOutOfRange(max);
        _maxGrants = uint64(max);
        emit MaxGrantsSet(max);
    }
}
