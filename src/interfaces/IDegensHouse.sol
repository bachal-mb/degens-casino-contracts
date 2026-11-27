// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title Degens Arcade house contract: interface (ticket 12, "Contract interfaces for the house and promo contracts")
/// @notice One immutable contract. It holds a bankroll, takes bets on six built-in games, settles them with
///         drand evmnet, and pays winners. There is no proxy and no upgrade. Compile with evmVersion shanghai.
///         One codebase, deployed twice (ticket 17): the LAX house holds native LAX through the LithoVM
///         gateway (0x…f000); the LITHO house holds native LITHO, taken as msg.value.
/// @dev Amounts are base units of the house's token (18 decimals). Multipliers are in 1/10,000 (19800 = 1.98x).
///      Tables, draw rule and decoders: README.md in this folder. Design: tickets 05, 06, 09 and 11.
interface IDegensHouse {
    // =====================================================================
    // Types
    // =====================================================================

    enum BetStatus {
        None,
        Open,
        Settled,
        Refunded
    }

    /// @notice One bet as the page and the relayer read it.
    struct Bet {
        uint256 id;
        address payer; // LAX was pulled from here; a refund goes back here
        address payoutTo; // winnings go here; the bet is listed under this address
        uint8 game; // 0 Coin Flip, 1 Dice, 2 Roulette, 3 Plinko, 4 Royal Slots, 5 Crash
        uint32 choice; // per game (README.md, "Tables")
        uint8 rounds; // 1-20; every round stakes `stake` and uses the same drand round
        bool winningsOnly; // every multiplier lowered by 1x, never below 0 (free bets)
        BetStatus status;
        uint64 targetRound; // drand evmnet round fixed at bet time: roundAt(block.timestamp) + 10
        uint256 stake; // per round
        uint256 reserved; // rounds x stake x top multiplier, set aside while the bet is open
        uint256 payout; // total paid or credited at settlement (0 until then)
        bytes entries; // one table-entry index per round, once settled (empty before)
        uint256 prevBetId; // this payoutTo's previous bet (0 = none)
    }

    // =====================================================================
    // Players and anyone
    // =====================================================================

    /// @notice Bet `stake` per round for `rounds` rounds. Winnings go to the caller.
    ///         LAX house: pulls stake x rounds from the caller through the gateway, so it spends the caller's
    ///         session budget; msg.value must be 0 (UnexpectedValue). LITHO house: msg.value must equal
    ///         stake x rounds (WrongValue).
    function bet(uint8 game, uint32 choice, uint256 stake, uint8 rounds) external payable returns (uint256 betId);

    /// @notice The same, for a contract betting for someone else (the promo contract, LAX house only). The stake
    ///         comes from the caller as in `bet`. Winnings go to `payoutTo`, and a refund goes back to the
    ///         caller. Anyone may use it.
    function betFor(uint8 game, uint32 choice, uint256 stake, uint8 rounds, address payoutTo, bool winningsOnly)
        external
        payable
        returns (uint256 betId);

    /// @notice Settles the listed bets whose target round is `round`, using that round's drand evmnet
    ///         signature. Anyone may call. It verifies the signature once, skips bets that are no longer open,
    ///         and reverts NothingToSettle if none was open. Each payout is pushed inside try/catch behind a
    ///         PAYOUT_GAS_FLOOR check; a send that LAX refuses is credited as claimable.
    function settle(uint64 round, uint256[2] calldata signature, uint256[] calldata betIds) external;

    /// @notice Pays `player` everything credited to them. Anyone may call; the LAX always goes to `player`.
    ///         Reverts ClaimSendFailed (and keeps the credit) while LAX refuses the send.
    function claim(address player) external;

    /// @notice Returns the stake (stake x rounds) of a bet still unsettled REFUND_DELAY after its target
    ///         round, to its payer. Anyone may call. A refused send is credited as claimable to the payer.
    function refund(uint256 betId) external;

    /// @notice Adopts the house's real balance: LAX read through the gateway (about 190k gas), or LITHO as
    ///         address(this).balance. Anyone may call. Used after a direct top-up, and to reflect a LAX-admin burn.
    ///         The LITHO house also has receive(), which accepts top-ups without counting them until sync().
    function sync() external;

    // =====================================================================
    // Owner (the Arcade multisig, fixed at deploy)
    // =====================================================================

    /// @notice Stops or reopens new bets at once. Never blocks settle, claim or refund.
    function setNewBetsPaused(bool paused) external;

    /// @notice Sets all four settings at once. Each must sit inside its fixed range (limitBounds).
    ///         Takes effect at once; open bets keep their stored terms.
    function setLimits(uint256 riskBps, uint256 maxPayout, uint256 minStake, uint256 dailyLossCap) external;

    /// @notice Announces a withdrawal of bankroll to `to`. Only one may be pending.
    function announceWithdrawal(address to, uint256 amount) external;

    /// @notice Sends the pending withdrawal, WITHDRAWAL_DELAY after its announcement. Reverts if the amount
    ///         exceeds the unreserved bankroll at that moment.
    function executeWithdrawal() external;

    function cancelWithdrawal() external;

    /// @notice Replaces the guardian at once; address(0) removes it (ticket 16).
    function setGuardian(address guardian) external;

    // =====================================================================
    // Guardian (one pause-only address, set at deploy, replaceable by the owner; ticket 16)
    // =====================================================================

    /// @notice Pauses new bets, exactly like setNewBetsPaused(true), and emits NewBetsPauseSet(true).
    ///         It can never unpause, change limits or move tokens. Only the guardian may call.
    function guardianPause() external;

    // =====================================================================
    // Views
    // =====================================================================

    function getBet(uint256 betId) external view returns (Bet memory);

    /// @notice Up to `max` of `player`'s bets (as payoutTo), newest first, starting below `beforeId`
    ///         (0 = from the newest).
    function betsOf(address player, uint256 beforeId, uint256 max) external view returns (Bet[] memory);

    function lastBetOf(address player) external view returns (uint256 betId);

    function nextBetId() external view returns (uint256);

    function claimable(address player) external view returns (uint256);

    /// @notice The exact table a bet with these terms uses. Weights sum to the draw range W.
    function outcomeTable(uint8 game, uint32 choice, bool winningsOnly)
        external
        pure
        returns (uint256[] memory weights, uint256[] memory multipliers);

    /// @notice The largest stake per round that fits the current max payout for these terms.
    function maxStake(uint8 game, uint32 choice, uint8 rounds, bool winningsOnly) external view returns (uint256);

    function limits() external view returns (uint256 riskBps, uint256 maxPayout, uint256 minStake, uint256 dailyLossCap);

    /// @notice The fixed ranges for setLimits, set at deploy and immutable. The tops are the pilot ceiling.
    function limitBounds()
        external
        view
        returns (
            uint256 riskBpsMin,
            uint256 riskBpsMax,
            uint256 maxPayoutMin,
            uint256 maxPayoutMax,
            uint256 minStakeMin,
            uint256 minStakeMax,
            uint256 dailyLossCapMin,
            uint256 dailyLossCapMax
        );

    /// @notice held = the house's LAX by its own count; unreserved = held - reserved - totalClaimable;
    ///         maxPayoutNow = min(maxPayout setting, riskBps x unreserved / 10,000).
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
        );

    /// @notice Today's (UTC) net house loss over bets settled today: payouts (claimable included) minus
    ///         stakes. Negative = the house is up. New bets reopen at `reopensAt` once the cap is reached.
    function today() external view returns (int256 netLoss, uint256 cap, bool capReached, uint256 reopensAt);

    function newBetsPaused() external view returns (bool);

    /// @notice The token this house takes: LAX v13 for the LAX house, address(0) for native LITHO.
    function asset() external view returns (address);

    function guardian() external view returns (address);

    function pendingWithdrawal() external view returns (address to, uint256 amount, uint256 executableAt);

    /// @notice drand evmnet: roundAt(t) = (t - DRAND_GENESIS) / DRAND_PERIOD + 1.
    function roundAt(uint256 timestamp) external pure returns (uint64);

    /// @notice The unix time at which drand evmnet publishes `round`.
    function roundTime(uint64 round) external pure returns (uint256);

    function owner() external view returns (address);

    function LAX() external view returns (address);

    function DRAND_GENESIS() external pure returns (uint256); // 1727521075

    function DRAND_PERIOD() external pure returns (uint256); // 3 s

    function TARGET_OFFSET() external pure returns (uint64); // 10 rounds

    function REFUND_DELAY() external pure returns (uint256); // 72 h

    function WITHDRAWAL_DELAY() external pure returns (uint256); // 48 h

    function MAX_ROUNDS() external pure returns (uint8); // 20

    function PAYOUT_GAS_FLOOR() external pure returns (uint256); // 350,000

    // =====================================================================
    // Events: none shares a signature with ERC-20 Transfer/Approval or ERC-1155 TransferSingle
    // =====================================================================

    event BetPlaced(
        uint256 indexed betId,
        address indexed payer,
        address indexed payoutTo,
        uint8 game,
        uint32 choice,
        uint256 stake,
        uint8 rounds,
        bool winningsOnly,
        uint64 targetRound,
        uint256 reserved
    );

    /// @param entries one table-entry index per round; with `signature` anyone can recompute each draw value.
    event BetSettled(
        uint256 indexed betId,
        address indexed payoutTo,
        uint64 indexed round,
        uint256[2] signature,
        bytes entries,
        uint256 payout
    );

    /// @notice LAX refused a settlement payout or a refund (LAX paused, or the recipient or house frozen).
    ///         The amount is now claimable by `to`. LAX gives no reason; the page reads paused()/is_frozen().
    event PayoutDeferred(uint256 indexed betId, address indexed to, uint256 amount);

    event BetRefunded(uint256 indexed betId, address indexed payer, uint256 amount);

    event Claimed(address indexed player, uint256 amount);

    /// @notice Emitted by the settle that first takes today's net loss to the cap.
    event DailyLossCapTripped(uint256 indexed day, int256 netLoss, uint256 cap);

    event NewBetsPauseSet(bool paused);

    event GuardianSet(address indexed guardian);

    event LimitsSet(uint256 riskBps, uint256 maxPayout, uint256 minStake, uint256 dailyLossCap);

    event WithdrawalAnnounced(address indexed to, uint256 amount, uint256 executableAt);

    event WithdrawalCancelled(address indexed to, uint256 amount);

    event WithdrawalExecuted(address indexed to, uint256 amount);

    event BankrollSynced(uint256 heldBefore, uint256 heldAfter);

    // =====================================================================
    // Errors: the page maps each to a plain message (README.md, "Errors")
    // =====================================================================

    // bet / betFor
    error NewBetsArePaused();
    error DailyLossCapReached(uint256 reopensAt);
    error UnknownGame(uint8 game);
    error BadChoice(uint8 game, uint32 choice);
    error BadRounds(uint8 rounds);
    error BadPayoutTo();
    error StakeBelowMin(uint256 minStake);
    error StakeAboveMax(uint256 maxStake);
    error StakePullFailed(); // LAX refused the pull: budget, balance, LAX paused or a frozen wallet
    error UnexpectedValue(); // LAX house: LITHO was sent with a bet
    error WrongValue(uint256 expected); // LITHO house: msg.value must equal stake x rounds

    // settle
    error UnknownBet(uint256 betId);
    error WrongRound(uint256 betId, uint64 targetRound);
    error NotSettleableYet(uint64 round, uint256 roundTime);
    error InvalidBeacon(uint64 round);
    error NothingToSettle();
    error PayoutGasTooLow();

    // refund / claim / sync
    error BetNotOpen(uint256 betId);
    error NotRefundableYet(uint256 betId, uint256 refundableAt);
    error NothingToClaim(address player);
    error ClaimSendFailed(address player);
    error BalanceReadFailed();

    // owner, guardian
    error NotOwner();
    error NotGuardian();
    error LimitOutOfRange(uint8 which, uint256 value); // which: 0 riskBps, 1 maxPayout, 2 minStake, 3 dailyLossCap
    error WithdrawalPending();
    error NoWithdrawalPending();
    error WithdrawalNotReady(uint256 executableAt);
    error WithdrawalAboveUnreserved(uint256 unreserved);
    error WithdrawalSendFailed();
}
