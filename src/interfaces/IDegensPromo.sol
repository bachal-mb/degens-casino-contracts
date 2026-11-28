// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title Degens Arcade promo contract: interface (ticket 12, "Contract interfaces for the house and promo contracts")
/// @notice A separate immutable contract that holds the promo pool and players' free-bet credit, and bets through
///         the house as an ordinary bettor (betFor, winningsOnly = true, payoutTo = the player). The house pulls
///         each stake from this contract; a win is paid by the house straight to the player.
///         Rules: ticket 11 (form, vouchers, P1) and ticket 06 (numbers). Compile with evmVersion shanghai.
/// @dev Errors raised by the house (NewBetsArePaused, DailyLossCapReached, StakeAboveMax, ...) bubble up
///      unchanged, so the page decodes them with the house ABI.
///      EIP-712 domain: name "Degens Casino Free Bets", version "1", chainId 9005, verifyingContract = this.
interface IDegensPromo {
    // =====================================================================
    // EIP-712 types: flat, at most 12 fields, no field named spender, operator,
    // approve(d), allowance or delegate(e)
    // =====================================================================

    /// @notice Signed by the player with eth_signTypedData_v4. The wallet shows "Sign FreeBet", then one row per field.
    ///         FreeBet(address player,string game,uint32 choice,uint256 stakeLAX,uint8 rounds,uint256 nonce,uint256 deadline)
    struct FreeBet {
        address player;
        string game; // "Coin Flip", "Dice", "Roulette", "Plinko", "Royal Slots" or "Crash"
        uint32 choice; // as in the house (README.md, "Tables")
        uint256 stakeLAX; // whole LAX per round, 1-5
        uint8 rounds; // stakeLAX x rounds must fit the player's credit
        uint256 nonce; // any number this player hasn't used; the page uses the time in ms
        uint256 deadline; // unix seconds; the page sets now + 10 minutes
    }

    /// @notice Signed by the voucher endpoint's key (ticket 15); never shown in a player's wallet.
    ///         Voucher(address player,uint256 amount,uint256 expiresAt)
    struct Voucher {
        address player;
        uint256 amount; // the grant: a whole number of LAX from 5 to 20, picked at random by the endpoint
        uint256 expiresAt; // 24 hours after signing
    }

    // =====================================================================
    // Anyone (the relayer, or the player)
    // =====================================================================

    /// @notice The player's first free bet: redeems the voucher (grant voucher.amount of credit, expiring CREDIT_LIFETIME
    ///         from now) and places the bet in one transaction, so nobody can start a player's expiry early.
    function claimAndBet(
        Voucher calldata voucher,
        bytes calldata voucherSignature,
        FreeBet calldata request,
        bytes calldata requestSignature
    ) external returns (uint256 betId);

    /// @notice A later free bet from the player's credit.
    function placeFreeBet(FreeBet calldata request, bytes calldata requestSignature) external returns (uint256 betId);

    /// @notice After a free bet's 72 h refund: refunds it at the house if nobody has yet, collects the stake (claiming
    ///         it from the house if the send was deferred), then gives it back to the player as credit, or to the
    ///         pool if their credit has expired. Each bet is restored once.
    function refundFreeBet(uint256 betId) external;

    /// @notice Adopts this contract's real LAX balance, read through the gateway. Used after a top-up.
    function sync() external;

    // =====================================================================
    // Owner (the Arcade multisig, fixed at deploy)
    // =====================================================================

    /// @notice Replaces the voucher signer at once. Unused vouchers from the old signer stop working.
    function setSigner(address signer) external;

    /// @notice Stops or reopens new grants at once. Credit already granted stays good until it expires.
    function setClaimsPaused(bool paused) external;

    /// @notice Grants allowed per UTC day, 1-1,000.
    function setDailyGrantCap(uint256 cap) external;

    /// @notice The most grants ever made ("first 1000 users"), 1-10,000 and never below grants already made.
    function setMaxGrants(uint256 max) external;

    /// @notice Announces a withdrawal of unallocated pool LAX to `to`. Only one may be pending.
    function announceWithdrawal(address to, uint256 amount) external;

    /// @notice Sends it WITHDRAWAL_DELAY after the announcement, if it still fits the unallocated pool.
    function executeWithdrawal() external;

    function cancelWithdrawal() external;

    /// @notice Replaces the guardian at once; address(0) removes it (ticket 16).
    function setGuardian(address guardian) external;

    // =====================================================================
    // Guardian (the same pause-only address as the houses; ticket 16)
    // =====================================================================

    /// @notice Pauses new grants, exactly like setClaimsPaused(true), and emits ClaimsPauseSet(true).
    ///         It can never unpause or move LAX. Only the guardian may call.
    function guardianPause() external;

    // =====================================================================
    // Views
    // =====================================================================

    /// @notice granted = the address has ever claimed its grant. Credit counts only while block.timestamp < expiresAt.
    function creditOf(address player) external view returns (uint256 credit, uint256 expiresAt, bool granted);

    /// @notice held = this contract's LAX by its own count; outstandingCredit counts credit by UTC expiry day and so
    ///         over-counts by credit that expired earlier today; unallocated = held - outstandingCredit.
    function pool() external view returns (uint256 held, uint256 outstandingCredit, uint256 unallocated);

    function grantsToday() external view returns (uint256 used, uint256 cap, uint256 resetsAt);

    /// @notice Grants ever made, and the most there will be.
    function grants() external view returns (uint256 total, uint256 max);

    /// @notice The smallest and largest grant a voucher may name: 5 and 20 LAX.
    function grantRange() external pure returns (uint256 min, uint256 max);

    function claimsPaused() external view returns (bool);

    function signer() external view returns (address);

    function guardian() external view returns (address);

    function nonceUsed(address player, uint256 nonce) external view returns (bool);

    /// @notice A free bet's value per LAX staked (winnings-only), in basis points, and whether it is within the cap.
    function freeBetValue(uint8 game, uint32 choice) external view returns (uint256 valueBps, bool allowed);

    function creditRestored(uint256 betId) external view returns (bool);

    function pendingWithdrawal() external view returns (address to, uint256 amount, uint256 executableAt);

    /// @notice EIP-5267, so wallets and tools can read the domain.
    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        );

    function owner() external view returns (address);

    function house() external view returns (address);

    function LAX() external view returns (address);

    function CREDIT_LIFETIME() external pure returns (uint256); // 7 days

    function VALUE_CAP_BPS() external pure returns (uint256); // 7,000 = 0.7

    function WITHDRAWAL_DELAY() external pure returns (uint256); // 48 h

    // =====================================================================
    // Events
    // =====================================================================

    event GrantClaimed(address indexed player, uint256 amount, uint256 expiresAt);

    /// @notice Links a signed request (player, nonce) to its house bet. The house's BetPlaced has payer = this.
    event FreeBetPlaced(uint256 indexed betId, address indexed player, uint256 indexed nonce, uint256 amount);

    event CreditRestored(uint256 indexed betId, address indexed player, uint256 amount, bool toPool);

    event SignerSet(address indexed signer);

    event ClaimsPauseSet(bool paused);

    event GuardianSet(address indexed guardian);

    event DailyGrantCapSet(uint256 cap);

    event MaxGrantsSet(uint256 max);

    event WithdrawalAnnounced(address indexed to, uint256 amount, uint256 executableAt);

    event WithdrawalCancelled(address indexed to, uint256 amount);

    event WithdrawalExecuted(address indexed to, uint256 amount);

    event PoolSynced(uint256 heldBefore, uint256 heldAfter);

    // =====================================================================
    // Errors
    // =====================================================================

    // grant
    error ClaimsArePaused();
    error PromoRunOut(uint256 unallocated);
    error DailyGrantCapReached(uint256 resetsAt);
    error BadVoucher(); // not from the current signer, or names another player
    error VoucherExpired(uint256 expiresAt);
    error AlreadyGranted(address player);
    error GrantOutOfRange(uint256 amount); // the voucher names less than 5, more than 20, or not whole LAX
    error GrantsExhausted(uint256 maxGrants);

    // free bet
    error NoCredit(address player); // never granted: the first free bet needs claimAndBet
    error CreditExpired(uint256 expiredAt);
    error CreditTooLow(uint256 credit);
    error FreeStakeOutOfRange(uint256 stakeLAX);
    error OverValueCap(uint256 valueBps);
    error UnknownGameName(string game);
    error RequestExpired(uint256 deadline);
    error NonceUsed(uint256 nonce);
    error BadRequestSignature();

    // refundFreeBet
    error NotAFreeBet(uint256 betId);
    error AlreadyRestored(uint256 betId);

    // sync, owner, guardian
    error BalanceReadFailed();
    error NotOwner();
    error NotGuardian();
    error CapOutOfRange(uint256 cap);
    error MaxGrantsOutOfRange(uint256 max);
    error WithdrawalPending();
    error NoWithdrawalPending();
    error WithdrawalNotReady(uint256 executableAt);
    error WithdrawalAboveUnallocated(uint256 unallocated);
    error WithdrawalSendFailed();
}
