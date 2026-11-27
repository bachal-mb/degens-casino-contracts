// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {IDegensPromo} from "../../src/interfaces/IDegensPromo.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";
import {PromoFixture} from "../utils/PromoFixture.sol";

/// SPEC 3.7 "Gas": whole-transaction figures to compare with ticket 08's devnet table. The LAX mock charges each
/// gateway call exactly 08's measured gateway part, so a figure here = the house's own work + 08's gateway cost.
/// Receipt-style: 21,000 + calldata + execution, less the capped refund. Run with -vv to print the table.
abstract contract GasMeter {
    Vm private constant vm_ = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function _receipt(bytes memory data) internal view returns (uint256) {
        Vm.Gas memory g = vm_.lastFrameGas();
        uint256 calldataGas;
        for (uint256 i = 0; i < data.length; i++) {
            calldataGas += data[i] == 0 ? 4 : 16;
        }
        uint256 used = 21_000 + calldataGas + g.gasTotalUsed;
        uint256 refund = uint256(uint64(g.gasRefunded));
        return used - (refund < used / 5 ? refund : used / 5);
    }

    function _row(string memory what, uint256 gas, string memory devnet) internal pure {
        console2.log(string.concat(what, " | ", _fmt(gas), " | ", devnet));
    }

    function _fmt(uint256 n) internal pure returns (string memory) {
        if (n < 1000) return vm_.toString(n);
        string memory rest = vm_.toString(n % 1000);
        while (bytes(rest).length < 3) rest = string.concat("0", rest);
        return string.concat(_fmt(n / 1000), ",", rest);
    }
}

abstract contract HouseGas is HouseFixture, GasMeter {
    function setUp() public override {
        super.setUp();
        if (!_litho()) gw.setRealisticGas(true);
    }

    function _betGas(address who, uint8 game, uint32 choice, uint256 stake, uint8 rounds)
        internal
        returns (uint256 id, uint256 gas)
    {
        uint256 value = _litho() ? stake * rounds : 0;
        bytes memory data = abi.encodeCall(IDegensHouse.bet, (game, choice, stake, rounds));
        vm.prank(who);
        id = house.bet{value: value}(game, choice, stake, rounds);
        gas = _receipt(data);
    }

    function _settleGas(uint256[] memory ids) internal returns (uint256) {
        uint64 round = house.getBet(ids[0]).targetRound;
        if (block.timestamp < _roundTime(round)) vm.warp(_roundTime(round));
        uint256[2] memory sig = _sign(round);
        bytes memory data = abi.encodeCall(IDegensHouse.settle, (round, sig, ids));
        vm.prank(settler);
        house.settle(round, sig, ids);
        return _receipt(data);
    }

    function test_gasTable() public {
        string memory m = _litho() ? "LITHO" : "LAX";
        console2.log(string.concat("--- ", m, " house: step | gas | ticket 08 devnet"));
        (, uint256 g) = _betGas(alice, FLIP, 0, _minStake(), 1);
        _row("bet, a player's first", g, _litho() ? "-" : "251,768 (probe, first)");
        (, g) = _betGas(alice, FLIP, 1, _minStake(), 1);
        _row("bet, later", g, _litho() ? "-" : "234,668 (probe); about 0.25M expected");
        (, g) = _betGas(alice, PLINKO, 0, _minStake(), 20);
        _row("bet, Plinko x 20 rounds", g, "-");

        uint256 lose = _betWithOutcome(bob, FLIP, 0, _minStake(), 1, false);
        _row("settle 1 losing bet (no push)", _settleGas(_ids(lose)), "drand verify 157,696-159,731");
        uint256 win = _betWithOutcome(bob, FLIP, 0, _minStake(), 1, true);
        _row("settle 1 win, existing holder", _settleGas(_ids(win)), _litho() ? "-" : "about 0.4M expected");
        address fresh = makeAddr("fresh holder");
        _give(fresh, 10 * _unit());
        _approve(fresh, type(uint256).max);
        address never = makeAddr("never held");
        _warpForOutcome(FLIP, 0, 1, false, true);
        uint256 toNew = _betFor(fresh, FLIP, 0, _minStake(), 1, never, false);
        _row("settle 1 win, recipient never held LAX", _settleGas(_ids(toNew)), _litho() ? "-" : "push alone 332,029");
        uint256 big = _betWithOutcome(bob, PLINKO, 0, _minStake(), 20, true);
        _row("settle Plinko x 20 rounds, a win", _settleGas(_ids(big)), "-");
        uint256 slots = _betWithOutcome(bob, SLOTS, 3, _minStake(), 7, true);
        _row("settle Slots 3 lines x 7 rounds, a win", _settleGas(_ids(slots)), "-");

        _warpForOutcome(DICE, 9500, 1, false, true);
        uint256[] memory five = new uint256[](5);
        for (uint256 i = 0; i < 5; i++) {
            five[i] = _bet(i % 2 == 0 ? alice : bob, DICE, 9500, _minStake(), 1);
        }
        _row("settle a batch of 5 bets (1 verify)", _settleGas(five), "-");

        uint256 deferred = _betWithOutcome(bob, FLIP, 0, _minStake(), 1, true);
        _refuse(bob, true);
        _row("settle 1 win, payout refused -> claimable", _settleGas(_ids(deferred)), _litho() ? "-" : "failed payout 200,847-236,460");
        _refuse(bob, false);
        bytes memory data = abi.encodeCall(IDegensHouse.claim, (bob));
        house.claim(bob);
        _row("claim", _receipt(data), _litho() ? "-" : "213,486");

        uint256 stuck = _bet(alice, DICE, 5000, _minStake(), 3);
        vm.warp(_roundTime(house.getBet(stuck).targetRound) + 72 hours);
        data = abi.encodeCall(IDegensHouse.refund, (stuck));
        house.refund(stuck);
        _row("refund", _receipt(data), "-");
        data = abi.encodeCall(IDegensHouse.sync, ());
        house.sync();
        _row("sync", _receipt(data), _litho() ? "-" : "balance read 189,896");
    }

    /// Ticket 08, rule 5: with the floor, no gas limit turns a payout into a claimable credit; a short settle just
    /// reverts. The heaviest push (a recipient that never held LAX) gets every limit from 380k to 1.2M.
    function test_noGasLimitDefersAPayout() public {
        address never = makeAddr("never held");
        _warpForOutcome(FLIP, 0, 1, false, true);
        uint256 id = _betFor(alice, FLIP, 0, _minStake(), 1, never, false);
        uint64 round = house.getBet(id).targetRound;
        vm.warp(_roundTime(round));
        uint256[2] memory sig = _sign(round);
        bytes memory data = abi.encodeCall(IDegensHouse.settle, (round, sig, _ids(id)));
        uint256 paid;
        uint256 tooLow;
        for (uint256 g = 380_000; g <= 1_200_000; g += 4_000) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes memory ret) = address(house).call{gas: g}(data);
            if (ok) {
                assertEq(house.claimable(never), 0, "a payout became a credit for lack of gas");
                paid++;
            } else {
                assertEq(bytes4(ret), IDegensHouse.PayoutGasTooLow.selector);
                tooLow++;
            }
            vm.revertToState(snap);
        }
        assertGt(paid, 0);
        assertGt(tooLow, 0);
    }
}

contract HouseGasLax is HouseGas {
    function _litho() internal pure override returns (bool) {
        return false;
    }
}

contract HouseGasLitho is HouseGas {
    function _litho() internal pure override returns (bool) {
        return true;
    }
}

contract PromoGas is PromoFixture, GasMeter {
    function setUp() public override {
        super.setUp();
        gw.setRealisticGas(true);
    }

    function test_gasTable() public {
        console2.log("--- Promo: step | gas | ticket 08 devnet");
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 5000, 2, 1);
        IDegensPromo.Voucher memory v = _voucher(alice);
        bytes memory vs = _sig(signerKey, _voucherDigest(v));
        bytes memory rs = _sig(aliceKey, _freeBetDigest(r));
        bytes memory data = abi.encodeCall(IDegensPromo.claimAndBet, (v, vs, r, rs));
        promo.claimAndBet(v, vs, r, rs);
        _row("claimAndBet (grant + first free bet)", _receipt(data), "free bet via promo 286,668");
        r = _request(alice, "Coin Flip", 1, 1, 1);
        rs = _sig(aliceKey, _freeBetDigest(r));
        data = abi.encodeCall(IDegensPromo.placeFreeBet, (r, rs));
        uint256 id = promo.placeFreeBet(r, rs);
        _row("placeFreeBet", _receipt(data), "free bet via promo 286,668");
        vm.warp(_roundTime(house.getBet(id).targetRound) + 72 hours);
        data = abi.encodeCall(IDegensPromo.refundFreeBet, (id));
        promo.refundFreeBet(id);
        _row("refundFreeBet (house refund + restore)", _receipt(data), "-");
        data = abi.encodeCall(IDegensPromo.sync, ());
        promo.sync();
        _row("sync", _receipt(data), "balance read 189,896");
    }
}
