// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {MockLaxGateway} from "../mocks/MockLaxGateway.sol";
import {TestBeacon} from "../utils/TestBeacon.sol";
import {RefusingReceiver} from "../utils/HouseFixture.sol";

/// Drives one house through random bets, settles, refunds, claims, refusals, time, top-ups, owner and guardian
/// calls. It records what the invariants need and raises a flag when a rule is broken mid-sequence.
contract HouseHandler is Test {
    address internal constant LAX_V13 = 0x29147bEbb1C49C3a54aA464137611FE708886df3;
    bytes32 internal constant APPROVE = keccak256("approve(address,u256)");

    DegensHouse public immutable house;
    MockLaxGateway public immutable gw; // address(0) in LITHO mode
    bool public immutable litho;
    address public immutable owner;
    address public immutable guardian;
    address[] public actors;

    uint256[] public openIds;
    mapping(uint256 => bytes32) public settledFingerprint; // keccak(payout, entries) at first settlement
    uint256[] public settledIds;
    uint256 public uncountedTopUps; // sent to the house without a sync since
    mapping(address => bool) public refusing;

    bool public refundBefore72h;
    bool public settledTwice;
    bool public claimWhileRefused;
    bool public guardianDidMore;
    bool public tableAbove99;
    mapping(bytes4 => uint256) public calls;
    uint256 public placed;
    uint256 public settledBets;
    uint256 public refunded;
    uint256 public claimed;

    constructor(DegensHouse h, MockLaxGateway g, address owner_, address guardian_) {
        house = h;
        gw = g;
        litho = address(g) == address(0);
        owner = owner_;
        guardian = guardian_;
        for (uint256 i = 0; i < 4; i++) {
            address a = makeAddr(string.concat("actor", vm.toString(i)));
            actors.push(a);
            if (litho) {
                vm.deal(a, 1e30);
            } else {
                g.mint(a, 1e30);
                vm.prank(a);
                g.call(LAX_V13, APPROVE, abi.encodePacked(bytes5(0x4c56414c01), uint16(2), uint8(4), bytes32(uint256(uint160(address(h)))), uint8(2), type(uint256).max));
            }
        }
    }

    function openCount() external view returns (uint256) {
        return openIds.length;
    }

    function settledCount() external view returns (uint256) {
        return settledIds.length;
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function realBalance() public view returns (uint256) {
        return litho ? address(house).balance : gw.balanceOf(address(house));
    }

    // ---------------------------------------------------------------- actions

    function bet(uint256 who, uint256 gameSeed, uint256 choiceSeed, uint256 stakeSeed, uint8 rounds, bool wo, uint256 forSeed)
        external
    {
        calls[this.bet.selector]++;
        address a = actors[who % actors.length];
        uint8 game = uint8(gameSeed % 6);
        uint32 choice = _choice(game, choiceSeed);
        rounds = uint8(bound(rounds, 1, 20));
        _checkTable(game, choice, wo);
        uint256 stake = _stake(game, choice, rounds, wo, stakeSeed);
        if (stake == 0) return;
        vm.prank(a);
        try house.betFor{value: litho ? stake * rounds : 0}(game, choice, stake, rounds, actors[forSeed % actors.length], wo)
        returns (uint256 id) {
            openIds.push(id);
            placed++;
        } catch (bytes memory err) {
            require(_explained(bytes4(err), a), "unexpected bet revert");
        }
    }

    /// A stake between the minimum and the current max, or 0 if none fits.
    function _stake(uint8 game, uint32 choice, uint8 rounds, bool wo, uint256 seed) internal view returns (uint256) {
        (,, uint256 minStake,) = house.limits();
        uint256 max = house.maxStake(game, choice, rounds, wo);
        return max < minStake ? 0 : bound(seed, minStake, max);
    }

    function _explained(bytes4 sel, address bettor) internal view returns (bool) {
        (,, bool capReached,) = house.today();
        return (sel == IDegensHouse.NewBetsArePaused.selector && house.newBetsPaused())
            || (sel == IDegensHouse.DailyLossCapReached.selector && capReached)
            || (sel == IDegensHouse.StakePullFailed.selector && !litho && refusing[bettor]);
    }

    function settle(uint256 seed, uint256 subset) external {
        calls[this.settle.selector]++;
        if (openIds.length == 0) return;
        uint64 round = house.getBet(openIds[seed % openIds.length]).targetRound;
        uint256 t = house.roundTime(round);
        if (block.timestamp < t) vm.warp(t);
        uint256[] memory ids = new uint256[](openIds.length);
        uint256 n;
        for (uint256 i = 0; i < openIds.length; i++) {
            IDegensHouse.Bet memory b = house.getBet(openIds[i]);
            if (b.targetRound == round && (n == 0 || (subset >> i) & 1 == 1)) ids[n++] = openIds[i];
        }
        assembly {
            mstore(ids, n)
        }
        uint256[2] memory sig = TestBeacon.sign(round);
        house.settle(round, sig, ids);
        for (uint256 i = 0; i < n; i++) {
            IDegensHouse.Bet memory b = house.getBet(ids[i]);
            settledFingerprint[ids[i]] = keccak256(abi.encode(b.payout, b.entries));
            settledIds.push(ids[i]);
            settledBets++;
            _dropOpen(ids[i]);
        }
    }

    /// Sometimes tries too early (that must fail), otherwise waits out the 72 h and refunds.
    function refund(uint256 seed, uint32 extra, bool early) external {
        calls[this.refund.selector]++;
        if (openIds.length == 0) return;
        uint256 id = openIds[seed % openIds.length];
        uint256 opensAt = house.roundTime(house.getBet(id).targetRound) + 72 hours;
        if (early && block.timestamp < opensAt) {
            try house.refund(id) {
                refundBefore72h = true;
            } catch {}
            return;
        }
        if (block.timestamp < opensAt) vm.warp(opensAt + bound(extra, 0, 1 days));
        house.refund(id);
        refunded++;
        _dropOpen(id);
    }

    /// Settling a finished bet again must change nothing.
    function resettle(uint256 seed) external {
        calls[this.resettle.selector]++;
        if (settledIds.length == 0) return;
        uint256 id = settledIds[seed % settledIds.length];
        uint64 round = house.getBet(id).targetRound;
        uint256[2] memory sig = TestBeacon.sign(round);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        try house.settle(round, sig, ids) {
            settledTwice = true;
        } catch {}
    }

    /// Claims for the actor with credit; while still refused that must fail and keep the credit, otherwise the
    /// refusal is lifted first half of the time (the freeze ends, or the contract learns to take LITHO).
    function claim(uint256 who, bool lift) external {
        calls[this.claim.selector]++;
        address a = actors[who % actors.length];
        uint256 owed = house.claimable(a);
        if (owed == 0) return;
        if (refusing[a] && lift) _setRefusing(a, false);
        if (refusing[a]) {
            try house.claim(a) {
                claimWhileRefused = true;
            } catch {}
            if (house.claimable(a) != owed) claimWhileRefused = true;
            return;
        }
        house.claim(a);
        claimed++;
    }

    function refuse(uint256 who, bool on) external {
        calls[this.refuse.selector]++;
        _setRefusing(actors[who % actors.length], on);
    }

    function _setRefusing(address a, bool on) internal {
        refusing[a] = on;
        if (litho) vm.etch(a, on ? type(RefusingReceiver).runtimeCode : bytes(""));
        else gw.setFrozen(a, on);
    }

    function warp(uint32 secs) external {
        calls[this.warp.selector]++;
        vm.warp(block.timestamp + bound(secs, 1, 2 days));
    }

    function topUp(uint256 amount, bool andSync) external {
        calls[this.topUp.selector]++;
        amount = bound(amount, 1, 1_000 ether);
        if (litho) vm.deal(address(house), address(house).balance + amount);
        else gw.mint(address(house), amount);
        uncountedTopUps += amount;
        if (andSync) {
            house.sync();
            uncountedTopUps = 0;
        }
    }

    function ownerSetLimits(uint256 r, uint256 m, uint256 s, uint256 c) external {
        calls[this.ownerSetLimits.selector]++;
        (uint256 b0, uint256 b1, uint256 b2, uint256 b3, uint256 b4, uint256 b5, uint256 b6, uint256 b7) =
            house.limitBounds();
        vm.prank(owner);
        house.setLimits(bound(r, b0, b1), bound(m, b2, b3), bound(s, b4, b5), bound(c, b6, b7));
    }

    /// Pauses a quarter of the time, so most sequences still take bets.
    function ownerPause(uint8 seed) external {
        calls[this.ownerPause.selector]++;
        vm.prank(owner);
        house.setNewBetsPaused(seed % 4 == 0);
    }

    function ownerWithdraw(uint256 amount, bool execute) external {
        calls[this.ownerWithdraw.selector]++;
        (address to,,) = house.pendingWithdrawal();
        vm.startPrank(owner);
        if (to == address(0)) {
            (,,, uint256 unreserved,,) = house.bankroll();
            if (unreserved == 0) {
                vm.stopPrank();
                return;
            }
            house.announceWithdrawal(owner, bound(amount, 1, unreserved));
        } else if (execute) {
            vm.warp(block.timestamp + 48 hours);
            try house.executeWithdrawal() {} catch {
                house.cancelWithdrawal(); // above the unreserved bankroll by now
            }
        } else {
            house.cancelWithdrawal();
        }
        vm.stopPrank();
    }

    /// The guardian pauses, then tries everything else; nothing else may succeed or change anything.
    function guardianActs(uint256 seed) external {
        calls[this.guardianActs.selector]++;
        (uint256 heldBefore,,,,,) = house.bankroll();
        bytes32 limitsBefore = _limitsHash();
        vm.startPrank(guardian);
        house.guardianPause();
        bytes[5] memory tries = [
            abi.encodeCall(IDegensHouse.setNewBetsPaused, (false)),
            abi.encodeCall(IDegensHouse.setLimits, (10, 10 ether, 0.1 ether, 100 ether)),
            abi.encodeCall(IDegensHouse.announceWithdrawal, (guardian, 1)),
            abi.encodeCall(IDegensHouse.setGuardian, (address(0))),
            abi.encodeCall(IDegensHouse.cancelWithdrawal, ())
        ];
        (bool ok,) = address(house).call(tries[seed % 5]);
        vm.stopPrank();
        (uint256 heldAfter,,,,,) = house.bankroll();
        if (ok || heldAfter != heldBefore || _limitsHash() != limitsBefore) {
            guardianDidMore = true;
        }
        vm.prank(owner);
        house.setNewBetsPaused(false);
    }

    // ---------------------------------------------------------------- helpers

    function _choice(uint8 game, uint256 seed) internal pure returns (uint32) {
        if (game == 0) return uint32(seed % 2);
        if (game == 1) return uint32(500 + 50 * (seed % 181));
        if (game == 2) return uint32(seed % 4);
        if (game == 3) return 0;
        if (game == 4) return uint32(1 + seed % 3);
        return uint32(101 + seed % 4900);
    }

    function _checkTable(uint8 game, uint32 choice, bool wo) internal {
        (uint256[] memory w, uint256[] memory m) = house.outcomeTable(game, choice, wo);
        uint256 total;
        uint256 paid;
        for (uint256 k = 0; k < w.length; k++) {
            total += w[k];
            paid += w[k] * m[k];
        }
        if (100 * paid > 99 * total * 10_000) tableAbove99 = true;
    }

    function _limitsHash() internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c, uint256 d) = house.limits();
        return keccak256(abi.encode(a, b, c, d));
    }

    function _dropOpen(uint256 id) internal {
        for (uint256 i = 0; i < openIds.length; i++) {
            if (openIds[i] == id) {
                openIds[i] = openIds[openIds.length - 1];
                openIds.pop();
                return;
            }
        }
    }
}
