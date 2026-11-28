// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {IDegensPromo} from "../../src/interfaces/IDegensPromo.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {DegensPromo} from "../../src/DegensPromo.sol";
import {MockLaxGateway} from "../mocks/MockLaxGateway.sol";
import {TestBeacon} from "../utils/TestBeacon.sol";

/// Drives the promo and its LAX house: claims, free bets, settles, refunds (through the promo and directly at the
/// house), gateway refusals, time across expiry days, top-ups, withdrawals and the guardian. It keeps a ghost of
/// every player's credit so the invariants can check the buckets independently.
contract PromoHandler is Test {
    DegensHouse public immutable house;
    DegensPromo public immutable promo;
    MockLaxGateway public immutable gw;
    address public immutable owner;
    address public immutable guardian;
    uint256 internal immutable signerKey;

    address[] public players;
    mapping(address => uint256) public keyOf;
    mapping(address => uint256) public ghostCredit;
    mapping(address => uint256) public ghostExpiry;
    uint256[] public freeBets; // every free bet's id
    uint256 internal nonce = 1;

    bool public grantedTwice;
    bool public restoredTwice;
    uint256 public grants;
    uint256 public placed;
    uint256 public restored;

    constructor(DegensHouse h, DegensPromo p, MockLaxGateway g, address owner_, address guardian_, uint256 signerKey_) {
        (house, promo, gw, owner, guardian, signerKey) = (h, p, g, owner_, guardian_, signerKey_);
        for (uint256 i = 0; i < 24; i++) {
            (address a, uint256 k) = makeAddrAndKey(string.concat("player", vm.toString(i)));
            players.push(a);
            keyOf[a] = k;
        }
    }

    function playerCount() external view returns (uint256) {
        return players.length;
    }

    function freeBetCount() external view returns (uint256) {
        return freeBets.length;
    }

    // ---------------------------------------------------------------- actions

    function claimAndBet(uint256 who, uint256 gameSeed, uint256 stakeSeed, uint8 rounds, uint256 amountSeed) external {
        address p = players[who % players.length];
        uint256 amount = (5 + amountSeed % 16) * 1 ether; // any grant the endpoint may pick: 5-20 LAX
        (IDegensPromo.FreeBet memory r, bytes memory rs) = _request(p, gameSeed, stakeSeed, rounds, 5);
        (IDegensPromo.Voucher memory v, bytes memory vsig) = _voucher(p, amount);
        (,, bool wasGranted) = promo.creditOf(p);
        try promo.claimAndBet(v, vsig, r, rs) returns (uint256 id) {
            if (wasGranted) grantedTwice = true;
            grants++;
            ghostExpiry[p] = block.timestamp + 7 days;
            ghostCredit[p] = amount - r.stakeLAX * r.rounds * 1 ether;
            _placed(id);
        } catch {}
    }

    function placeFreeBet(uint256 who, uint256 gameSeed, uint256 stakeSeed, uint8 rounds) external {
        address p = players[who % players.length];
        (uint256 credit,,) = promo.creditOf(p);
        if (credit < 1 ether) return;
        (IDegensPromo.FreeBet memory r, bytes memory rs) = _request(p, gameSeed, stakeSeed, rounds, credit / 1 ether);
        try promo.placeFreeBet(r, rs) returns (uint256 id) {
            ghostCredit[p] -= r.stakeLAX * r.rounds * 1 ether;
            _placed(id);
        } catch {}
    }

    function settle(uint256 seed) external {
        uint256 id = _openFreeBet(seed);
        if (id == 0) return;
        uint64 round = house.getBet(id).targetRound;
        if (block.timestamp < house.roundTime(round)) vm.warp(house.roundTime(round));
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        house.settle(round, TestBeacon.sign(round), ids);
    }

    function refundFreeBet(uint256 seed, bool atTheHouseFirst) external {
        if (freeBets.length == 0) return;
        uint256 id = freeBets[seed % freeBets.length];
        IDegensHouse.Bet memory b = house.getBet(id);
        if (b.status == IDegensHouse.BetStatus.Settled) return;
        if (b.status == IDegensHouse.BetStatus.Open) {
            uint256 opensAt = house.roundTime(b.targetRound) + 72 hours;
            if (block.timestamp < opensAt) vm.warp(opensAt);
            if (atTheHouseFirst) house.refund(id); // anyone may; the LAX lands in the promo uncounted
        }
        bool before = promo.creditRestored(id);
        try promo.refundFreeBet(id) {
            if (before) restoredTwice = true;
            restored++;
            if (block.timestamp < ghostExpiry[b.payoutTo]) ghostCredit[b.payoutTo] += b.stake * b.rounds;
        } catch {}
    }

    function freezePromo(bool on) external {
        gw.setFrozen(address(promo), on);
    }

    function warp(uint32 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 1 days)); // many small steps still cross expiry days
    }

    function topUp(uint256 amount, bool andSync) external {
        gw.mint(address(promo), bound(amount, 1, 50 ether));
        if (andSync) promo.sync();
    }

    function ownerWithdraw(uint256 amount, bool execute) external {
        (address to,,) = promo.pendingWithdrawal();
        vm.startPrank(owner);
        if (to == address(0)) {
            (,, uint256 unallocated) = promo.pool();
            if (unallocated > 0) promo.announceWithdrawal(owner, bound(amount, 1, unallocated));
        } else if (execute) {
            vm.warp(block.timestamp + 48 hours);
            try promo.executeWithdrawal() {} catch {
                promo.cancelWithdrawal();
            }
        } else {
            promo.cancelWithdrawal();
        }
        vm.stopPrank();
    }

    function guardianPauses() external {
        vm.prank(guardian);
        promo.guardianPause();
        vm.prank(owner);
        promo.setClaimsPaused(false);
    }

    // ---------------------------------------------------------------- helpers

    function _request(address p, uint256 gameSeed, uint256 stakeSeed, uint8 rounds, uint256 maxStakeLAX)
        internal
        returns (IDegensPromo.FreeBet memory r, bytes memory sig)
    {
        uint256 stakeLAX = bound(stakeSeed, 1, maxStakeLAX < 5 ? maxStakeLAX : 5);
        rounds = uint8(bound(rounds, 1, maxStakeLAX / stakeLAX));
        (string memory name, uint32 choice) = _game(gameSeed);
        r = IDegensPromo.FreeBet(p, name, choice, stakeLAX, rounds, nonce++, block.timestamp + 10 minutes);
        sig = _sign(keyOf[p], _digest(_freeBetHash(r)));
    }

    /// A game by name and a choice inside the 0.7 value cap.
    function _game(uint256 seed) internal pure returns (string memory, uint32) {
        string[6] memory names = ["Coin Flip", "Dice", "Roulette", "Plinko", "Royal Slots", "Crash"];
        uint256 g = seed % 6;
        uint256 c = seed >> 8;
        if (g == 1) return (names[g], uint32(2900 + 50 * (c % 133)));
        if (g == 5) return (names[g], uint32(101 + c % 241));
        if (g == 4) return (names[g], uint32(1 + c % 3));
        if (g == 3) return (names[g], 0);
        return (names[g], uint32(c % (g == 2 ? 4 : 2)));
    }

    function _voucher(address p, uint256 amount) internal view returns (IDegensPromo.Voucher memory v, bytes memory sig) {
        v = IDegensPromo.Voucher(p, amount, block.timestamp + 1 days);
        sig = _sign(signerKey, _digest(_voucherHash(v)));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _placed(uint256 id) internal {
        freeBets.push(id);
        placed++;
    }

    function _openFreeBet(uint256 seed) internal view returns (uint256) {
        for (uint256 k = 0; k < freeBets.length; k++) {
            uint256 id = freeBets[(seed % freeBets.length + k) % freeBets.length];
            if (house.getBet(id).status == IDegensHouse.BetStatus.Open) return id;
        }
        return 0;
    }

    function _freeBetHash(IDegensPromo.FreeBet memory r) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "FreeBet(address player,string game,uint32 choice,uint256 stakeLAX,uint8 rounds,uint256 nonce,uint256 deadline)"
                ),
                r.player,
                keccak256(bytes(r.game)),
                r.choice,
                r.stakeLAX,
                r.rounds,
                r.nonce,
                r.deadline
            )
        );
    }

    function _voucherHash(IDegensPromo.Voucher memory v) internal pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("Voucher(address player,uint256 amount,uint256 expiresAt)"), v.player, v.amount, v.expiresAt));
    }

    function _digest(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Degens Casino Free Bets"),
                keccak256("1"),
                block.chainid,
                address(promo)
            )
        );
        return keccak256(abi.encodePacked(hex"1901", domain, structHash));
    }
}
