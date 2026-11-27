// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// SPEC 3.7 fuzz tests for the house, run for both asset modes: stakes, rounds, choices and limits; settlement
/// against the table; the daily-cap arithmetic across UTC midnight; the refund boundary; the drand clock.
abstract contract HouseFuzz is HouseFixture {
    function _game(uint256 seed) internal pure returns (uint8) {
        return uint8(seed % 6);
    }

    /// Any valid choice of the game.
    function _choice(uint8 game, uint256 seed) internal pure returns (uint32) {
        if (game == FLIP) return uint32(seed % 2);
        if (game == DICE) return uint32(500 + 50 * (seed % 181));
        if (game == ROULETTE) return uint32(seed % 4);
        if (game == PLINKO) return 0;
        if (game == SLOTS) return uint32(1 + seed % 3);
        return uint32(101 + seed % 4900);
    }

    function _top(uint8 game, uint32 choice, bool wo) internal view returns (uint256 top) {
        (, uint256[] memory m) = house.outcomeTable(game, choice, wo);
        for (uint256 k = 0; k < m.length; k++) {
            if (m[k] > top) top = m[k];
        }
    }

    function testFuzz_aBetIsAcceptedExactlyWhenItsStakeAndReserveFit(
        uint256 gameSeed,
        uint256 choiceSeed,
        uint256 stake,
        uint8 rounds,
        bool wo
    ) public {
        uint8 game = _game(gameSeed);
        uint32 choice = _choice(game, choiceSeed);
        rounds = uint8(bound(rounds, 1, 20));
        stake = bound(stake, 0, 5_000 * _unit());
        uint256 value = _litho() ? stake * rounds : 0;
        _give(alice, value);
        (uint256 reserved, bool fits, uint256 maxBefore) = _expectBet(game, choice, stake, rounds, wo);
        vm.prank(alice);
        uint256 id = house.betFor{value: value}(game, choice, stake, rounds, alice, wo);
        if (fits) {
            assertEq(house.getBet(id).reserved, reserved);
            assertLe(stake, maxBefore, "accepted stakes are <= the maxStake read before the bet");
        }
    }

    /// The reserve rounds x floor(stake x top / 10,000), whether the bet fits, and the expected revert if not.
    function _expectBet(uint8 game, uint32 choice, uint256 stake, uint8 rounds, bool wo)
        internal
        returns (uint256 reserved, bool fits, uint256 maxBefore)
    {
        (,,,, uint256 maxNow,) = house.bankroll();
        reserved = rounds * (stake * _top(game, choice, wo) / 10_000);
        maxBefore = house.maxStake(game, choice, rounds, wo);
        fits = stake >= _minStake() && reserved <= maxNow;
        if (stake < _minStake()) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.StakeBelowMin.selector, _minStake()));
        } else if (!fits) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.StakeAboveMax.selector, maxBefore));
        }
    }

    function testFuzz_maxStakeIsTightAtEveryBankroll(
        uint256 gameSeed,
        uint256 choiceSeed,
        uint8 rounds,
        bool wo,
        uint256 extra
    ) public {
        uint8 game = _game(gameSeed);
        uint32 choice = _choice(game, choiceSeed);
        rounds = uint8(bound(rounds, 1, 20));
        _fundHouse(bound(extra, 0, 50_000 * _unit())); // moves maxPayoutNow when the bankroll is thin... or not
        uint256 max = house.maxStake(game, choice, rounds, wo);
        vm.assume(max >= _minStake());
        _betFor(alice, game, choice, max, rounds, alice, wo); // the max fits
        uint256 max2 = house.maxStake(game, choice, rounds, wo);
        uint256 v = _litho() ? (max2 + 1) * rounds : 0;
        _give(bob, v);
        vm.prank(bob);
        if (max2 + 1 < _minStake()) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.StakeBelowMin.selector, _minStake())); // checked first
        } else {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.StakeAboveMax.selector, max2));
        }
        house.betFor{value: v}(game, choice, max2 + 1, rounds, bob, wo); // one more never fits
    }

    function testFuzz_settlementPaysTheTableAndNeverMoreThanItReserved(
        uint256 gameSeed,
        uint256 choiceSeed,
        uint256 stakeSeed,
        uint8 rounds,
        bool wo,
        uint16 wait
    ) public {
        uint8 game = _game(gameSeed);
        uint32 choice = _choice(game, choiceSeed);
        rounds = uint8(bound(rounds, 1, 20));
        vm.warp(block.timestamp + wait);
        uint256 max = house.maxStake(game, choice, rounds, wo);
        vm.assume(max >= _minStake());
        uint256 stake = bound(stakeSeed, _minStake(), max);
        uint256 id = _betFor(bob, game, choice, stake, rounds, alice, wo);
        IDegensHouse.Bet memory b = house.getBet(id);
        (uint256 totalMult, bytes memory entries) = _outcome(b.targetRound, id, game, choice, rounds, wo);
        (, uint256[] memory m) = house.outcomeTable(game, choice, wo);
        uint256 expected;
        for (uint256 i = 0; i < rounds; i++) {
            expected += stake * m[uint8(entries[i])] / 10_000;
        }
        assertLe(expected, stake * totalMult / 10_000);
        (uint256 heldBefore,,,,,) = house.bankroll();
        uint256 aliceBefore = _balance(alice);
        _settleBet(id);
        b = house.getBet(id);
        assertEq(b.payout, expected);
        assertEq(b.entries, entries);
        assertLe(b.payout, b.reserved, "a payout never exceeds its reserve");
        assertEq(_balance(alice), aliceBefore + expected);
        (uint256 heldAfter, uint256 reserved,,,,) = house.bankroll();
        assertEq(heldAfter, heldBefore - expected);
        assertEq(reserved, 0);
    }

    function testFuzz_setLimitsAcceptsExactlyTheBounds(uint256 risk, uint256 maxPay, uint256 minStake, uint256 cap)
        public
    {
        uint256[8] memory b = _bounds();
        risk = bound(risk, 0, b[1] * 2);
        maxPay = bound(maxPay, 0, b[3] * 2);
        minStake = bound(minStake, 0, b[5] * 2);
        cap = bound(cap, 0, b[7] * 2);
        vm.prank(owner);
        if (risk < b[0] || risk > b[1]) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(0), risk));
        } else if (maxPay < b[2] || maxPay > b[3]) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(1), maxPay));
        } else if (minStake < b[4] || minStake > b[5]) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(2), minStake));
        } else if (cap < b[6] || cap > b[7]) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(3), cap));
        }
        house.setLimits(risk, maxPay, minStake, cap);
    }

    function testFuzz_theClockMapsEveryTimeToItsRound(uint256 t) public view {
        t = bound(t, DRAND_GENESIS, type(uint64).max);
        uint64 r = house.roundAt(t);
        assertLe(house.roundTime(r), t);
        assertGt(house.roundTime(r + 1), t);
    }

    function testFuzz_aRefundOpensExactly72HoursAfterTheRound(int256 offset) public {
        offset = bound(offset, -3 days, 3 days);
        uint256 id = _bet(alice, FLIP, 0, _minStake(), 2);
        uint256 opensAt = house.roundTime(house.getBet(id).targetRound) + 72 hours;
        vm.warp(uint256(int256(opensAt) + offset));
        if (offset < 0) vm.expectRevert(abi.encodeWithSelector(IDegensHouse.NotRefundableYet.selector, id, opensAt));
        house.refund(id);
    }

    /// Two bets settled at times on either side of (or both before) a UTC midnight: today's net holds only the
    /// bets settled on the current UTC day.
    function testFuzz_theDailyNetHoldsOnlyTodaysSettles(uint32 gap1, uint32 gap2) public {
        uint256 midnight = (block.timestamp / 1 days + 1) * 1 days;
        vm.warp(midnight - 1 hours);
        uint256 a = _bet(alice, DICE, 5000, _minStake(), 3);
        uint256 b = _bet(bob, ROULETTE, 2, 2 * _minStake(), 2);
        uint256 t1 = _roundTime(house.getBet(a).targetRound) + bound(gap1, 0, 2 hours);
        uint256 t2 = t1 + bound(gap2, 0, 2 days);
        vm.warp(t1);
        _settle(house.getBet(a).targetRound, _ids(a));
        int256 netA = int256(house.getBet(a).payout) - int256(3 * _minStake());
        vm.warp(t2);
        _settle(house.getBet(b).targetRound, _ids(b));
        int256 netB = int256(house.getBet(b).payout) - int256(4 * _minStake());
        (int256 net,,,) = house.today();
        if (t1 / 1 days == t2 / 1 days) assertEq(net, netA + netB);
        else assertEq(net, netB);
        vm.warp((t2 / 1 days + 1) * 1 days);
        (net,,,) = house.today();
        assertEq(net, 0, "every day starts empty");
    }
}

contract HouseFuzzLax is HouseFuzz {
    function _litho() internal pure override returns (bool) {
        return false;
    }
}

contract HouseFuzzLitho is HouseFuzz {
    function _litho() internal pure override returns (bool) {
        return true;
    }
}
