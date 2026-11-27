// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";
import {TestBeacon} from "../utils/TestBeacon.sol";

/// Behaviour shared by both houses (SPEC 3.1). Each test runs twice: HouseLaxTest and HouseLithoTest below.
abstract contract HouseBehaviour is HouseFixture {
    // ================================================================ deployment and the clock

    function test_drandClockFollowsEvmnet() public view {
        assertEq(house.roundAt(1727521075), 1);
        assertEq(house.roundAt(1727521077), 1);
        assertEq(house.roundAt(1727521078), 2);
        assertEq(house.roundTime(1), 1727521075);
        assertEq(house.roundTime(22_674_875), 1_795_545_697);
    }

    function test_constantsMatchTheSpec() public view {
        assertEq(house.DRAND_GENESIS(), 1727521075);
        assertEq(house.DRAND_PERIOD(), 3);
        assertEq(house.TARGET_OFFSET(), 10);
        assertEq(house.REFUND_DELAY(), 72 hours);
        assertEq(house.WITHDRAWAL_DELAY(), 48 hours);
        assertEq(house.MAX_ROUNDS(), 20);
        assertEq(house.PAYOUT_GAS_FLOOR(), 350_000);
    }

    function test_deployFixesOwnerGuardianAssetBoundsAndLimits() public view {
        assertEq(house.owner(), owner);
        assertEq(house.guardian(), guardian);
        assertEq(house.asset(), _litho() ? address(0) : LAX_V13);
        assertEq(house.LAX(), house.asset());
        (uint256 risk, uint256 maxPay, uint256 minStake, uint256 cap) = house.limits();
        assertEq(abi.encode(risk, maxPay, minStake, cap), abi.encode(_launch()));
        (uint256 b0, uint256 b1, uint256 b2, uint256 b3, uint256 b4, uint256 b5, uint256 b6, uint256 b7) =
            house.limitBounds();
        assertEq(abi.encode(b0, b1, b2, b3, b4, b5, b6, b7), abi.encode(_bounds()));
        assertFalse(house.newBetsPaused());
        assertEq(house.nextBetId(), 1);
    }

    function test_theHouseFitsTheContractSizeLimit() public view {
        assertLe(address(house).code.length, 24_576, "EIP-170");
    }

    function test_deployRejectsLaunchLimitsOutsideTheBounds() public {
        uint256[8] memory b = _bounds();
        for (uint8 which = 0; which < 4; which++) {
            uint256[4] memory l = _launch();
            uint256 bad = which == 0 ? b[1] + 1 : b[2 * which] - 1; // riskBps above its top, the others below
            l[which] = bad;
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, which, bad));
            _deploy(TestBeacon.publicKey(), b, l);
        }
    }

    function test_deployRejectsBoundsThatCouldOverflowABetsFields() public {
        uint256[8] memory b = _bounds();
        b[3] = type(uint96).max / 100 + 1; // a max payout so large that a stake could pass 96 bits
        vm.expectRevert(bytes("bound too large"));
        _deploy(TestBeacon.publicKey(), b, _launch());
        b = _bounds();
        b[6] = b[7] + 1; // a range upside down
        vm.expectRevert(bytes("bound min above max"));
        _deploy(TestBeacon.publicKey(), b, _launch());
        b = _bounds();
        b[1] = 10_001; // a risk share above 100%
        vm.expectRevert(bytes("riskBps bound above 100%"));
        _deploy(TestBeacon.publicKey(), b, _launch());
    }

    function test_deployRejectsADrandKeyThatIsNotOnTheCurve() public {
        uint256[4] memory pk = TestBeacon.publicKey();
        (pk[0], pk[1]) = (pk[1], pk[0]); // the as-served word order (ticket 08, rule 2)
        vm.expectRevert();
        _deploy(pk, _bounds(), _launch());
    }

    // ================================================================ counting the bankroll

    function test_syncAdoptsTheFundedBankroll() public view {
        (uint256 held, uint256 reserved, uint256 claimable_, uint256 unreserved, uint256 maxNow, uint256 open) =
            house.bankroll();
        assertEq(held, _bankroll());
        assertEq(reserved, 0);
        assertEq(claimable_, 0);
        assertEq(unreserved, _bankroll());
        assertEq(maxNow, _maxPayout()); // 1% of 20,000 LAX = 200 = the max payout setting (LITHO: a tenth)
        assertEq(open, 0);
    }

    function test_aDirectTopUpCountsOnlyAfterSync() public {
        uint256 topUp = 500 * _unit();
        if (_litho()) {
            vm.deal(bob, topUp);
            vm.prank(bob);
            (bool ok,) = address(house).call{value: topUp}("");
            assertTrue(ok, "receive() takes LITHO");
        } else {
            gw.mint(address(house), topUp);
        }
        (uint256 held,,,,,) = house.bankroll();
        assertEq(held, _bankroll(), "uncounted until sync");
        vm.expectEmit(address(house));
        emit IDegensHouse.BankrollSynced(_bankroll(), _bankroll() + topUp);
        vm.prank(bob);
        house.sync();
        (held,,,,,) = house.bankroll();
        assertEq(held, _bankroll() + topUp);
    }

    function test_maxPayoutNowFollowsTheRiskShareOfAThinBankroll() public {
        DegensHouse thin = _deploy(TestBeacon.publicKey(), _bounds(), _launch());
        house = thin;
        _fundHouse(_bankroll() / 4); // 1% of a quarter bankroll is a quarter of the max payout setting
        (,,,, uint256 maxNow,) = house.bankroll();
        assertEq(maxNow, _maxPayout() / 4);
    }

    // ================================================================ placing a bet

    function test_aBetTakesStakeTimesRoundsAndStoresItsTerms() public {
        uint256 stake = 2 * _minStake();
        uint256 aliceBefore = _balance(alice);
        uint64 target = house.roundAt(block.timestamp) + 10;
        uint256 reserved = _minStake() * 1188 / 100; // 3 rounds x floor(2 x 1.98) stakes = 11.88 min stakes

        vm.expectEmit(address(house));
        emit IDegensHouse.BetPlaced(1, alice, alice, FLIP, 0, stake, 3, false, target, reserved);
        uint256 id = _bet(alice, FLIP, 0, stake, 3);

        assertEq(id, 1);
        assertEq(_balance(alice), aliceBefore - 3 * stake, "stake x rounds taken");
        IDegensHouse.Bet memory b = house.getBet(id);
        assertEq(b.id, 1);
        assertEq(b.payer, alice);
        assertEq(b.payoutTo, alice);
        assertEq(b.game, FLIP);
        assertEq(b.choice, 0);
        assertEq(b.rounds, 3);
        assertFalse(b.winningsOnly);
        assertEq(uint8(b.status), uint8(IDegensHouse.BetStatus.Open));
        assertEq(b.targetRound, target);
        assertEq(b.stake, stake);
        assertEq(b.reserved, reserved);
        assertEq(b.payout, 0);
        assertEq(b.entries.length, 0);
        assertEq(b.prevBetId, 0);
        assertEq(house.nextBetId(), 2);
        assertEq(house.lastBetOf(alice), 1);
        (uint256 held, uint256 res,,,, uint256 open) = house.bankroll();
        assertEq(held, _bankroll() + 3 * stake);
        assertEq(res, reserved);
        assertEq(open, 1);
    }

    function test_betForPaysAnotherAddressAndReservesTheWinningsOnlyTop() public {
        uint256 first = _bet(alice, DICE, 5000, _minStake(), 1);
        uint256 reserved = 2 * (_minStake() * 98 / 100); // Flip winnings-only top 0.98x, 2 rounds
        vm.expectEmit(address(house));
        emit IDegensHouse.BetPlaced(2, bob, alice, FLIP, 1, _minStake(), 2, true, house.roundAt(block.timestamp) + 10, reserved);
        uint256 id = _betFor(bob, FLIP, 1, _minStake(), 2, alice, true);
        IDegensHouse.Bet memory b = house.getBet(id);
        assertEq(b.payer, bob);
        assertEq(b.payoutTo, alice);
        assertTrue(b.winningsOnly);
        assertEq(b.reserved, reserved);
        assertEq(b.prevBetId, first, "listed under payoutTo, after alice's own bet");
        assertEq(house.lastBetOf(alice), id);
        assertEq(house.lastBetOf(bob), 0);
    }

    function test_maxStakeIsTheLargestStakeThatFitsTheMaxPayout() public {
        // Flip pays 1.98x; the max payout now is 200 LAX (20 LITHO): floor(s x 1.98) <= 200 LAX.
        uint256 expected = _litho() ? 10_101_010_101_010_101_010 : 101_010_101_010_101_010_101;
        assertEq(house.maxStake(FLIP, 0, 1, false), expected);
        _bet(alice, FLIP, 0, expected, 1); // fits exactly
        // Now 1% of the unreserved bankroll is below the setting (binary search in Python, as in gen_vectors.py).
        assertEq(house.maxStake(FLIP, 0, 1, false), _litho() ? 10_051_015_202_530_354_045 : 100_510_152_025_303_540_455);
    }

    function test_aStakeOneAboveMaxStakeReverts() public {
        uint256 max = house.maxStake(DICE, 500, 4, false);
        _expectBetRevert(alice, DICE, 500, max + 1, 4, abi.encodeWithSelector(IDegensHouse.StakeAboveMax.selector, max));
        _bet(alice, DICE, 500, max, 4);
    }

    function test_aStakeBelowTheMinimumReverts() public {
        _expectBetRevert(
            alice, ROULETTE, 0, _minStake() - 1, 1, abi.encodeWithSelector(IDegensHouse.StakeBelowMin.selector, _minStake())
        );
    }

    function test_unknownGamesChoicesAndRoundCountsRevert() public {
        uint256 s = _minStake();
        _expectBetRevert(alice, 6, 0, s, 1, abi.encodeWithSelector(IDegensHouse.UnknownGame.selector, uint8(6)));
        _expectBetRevert(alice, DICE, 501, s, 1, abi.encodeWithSelector(IDegensHouse.BadChoice.selector, DICE, uint32(501)));
        _expectBetRevert(alice, FLIP, 0, s, 0, abi.encodeWithSelector(IDegensHouse.BadRounds.selector, uint8(0)));
        _expectBetRevert(alice, FLIP, 0, s, 21, abi.encodeWithSelector(IDegensHouse.BadRounds.selector, uint8(21)));
    }

    function test_betForRejectsAZeroOrHousePayoutAddress() public {
        uint256 v = _litho() ? _minStake() : 0;
        vm.startPrank(alice);
        vm.expectRevert(IDegensHouse.BadPayoutTo.selector);
        house.betFor{value: v}(FLIP, 0, _minStake(), 1, address(0), false);
        vm.expectRevert(IDegensHouse.BadPayoutTo.selector);
        house.betFor{value: v}(FLIP, 0, _minStake(), 1, address(house), false);
        vm.stopPrank();
    }

    // ================================================================ settling

    function test_settlingBeforeTheRoundIsPublishedReverts() public {
        uint256 id = _bet(alice, FLIP, 0, _minStake(), 1);
        uint64 target = house.getBet(id).targetRound;
        vm.warp(_roundTime(target) - 1);
        uint256[2] memory sig = _sign(target);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.NotSettleableYet.selector, target, _roundTime(target)));
        house.settle(target, sig, _ids(id));
    }

    function test_anotherRoundsSignatureIsAnInvalidBeacon() public {
        uint256 id = _bet(alice, FLIP, 0, _minStake(), 1);
        uint64 target = house.getBet(id).targetRound;
        vm.warp(_roundTime(target + 1));
        uint256[2] memory next = _sign(target + 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.InvalidBeacon.selector, target));
        house.settle(target, next, _ids(id));
    }

    function test_aLosingBetSettlesWithItsEntriesAndNoPayout() public {
        uint256 id = _betWithOutcome(alice, ROULETTE, 1, _minStake(), 1, false);
        IDegensHouse.Bet memory b = house.getBet(id);
        (, bytes memory entries) = _outcome(b.targetRound, id, ROULETTE, 1, 1, false);
        assertEq(entries, hex"01", "the 19 other pockets");
        uint256 aliceBefore = _balance(alice);
        vm.warp(_roundTime(b.targetRound));
        uint256[2] memory sig = _sign(b.targetRound);
        vm.expectEmit(address(house));
        emit IDegensHouse.BetSettled(id, alice, b.targetRound, sig, entries, 0);
        vm.prank(settler);
        house.settle(b.targetRound, sig, _ids(id));

        b = house.getBet(id);
        assertEq(uint8(b.status), uint8(IDegensHouse.BetStatus.Settled));
        assertEq(b.payout, 0);
        assertEq(b.entries, entries);
        assertEq(_balance(alice), aliceBefore);
        (uint256 held, uint256 reserved,,,, uint256 open) = house.bankroll();
        assertEq(held, _bankroll() + _minStake(), "the house keeps the stake");
        assertEq(reserved, 0);
        assertEq(open, 0);
    }

    function test_aWinningBetPaysItsPayoutAddress() public {
        uint256 id = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, true);
        uint256 aliceBefore = _balance(alice);
        _settleBet(id);
        uint256 payout = _minStake() * 198 / 100;
        assertEq(house.getBet(id).payout, payout);
        assertEq(house.getBet(id).entries, hex"00", "heads");
        assertEq(_balance(alice), aliceBefore + payout);
        (uint256 held,,,,,) = house.bankroll();
        assertEq(held, _bankroll() + _minStake() - payout);
    }

    function test_aMultiRoundPayoutSumsEveryRound() public {
        uint256 id = _bet(alice, DICE, 5000, _minStake(), 20); // a 50% chance at 1.98x, twenty times
        IDegensHouse.Bet memory b = house.getBet(id);
        (uint256 total, bytes memory entries) = _outcome(b.targetRound, id, DICE, 5000, 20, false);
        uint256 wins = total / 19800;
        assertGt(wins, 0);
        assertLt(wins, 20);
        _settleBet(id);
        b = house.getBet(id);
        assertEq(b.payout, wins * (_minStake() * 198 / 100));
        assertEq(b.entries, entries);
        assertEq(b.entries.length, 20);
    }

    function test_settleSkipsFinishedBetsAndRevertsWhenNoneIsOpen() public {
        uint256 a = _bet(alice, FLIP, 0, _minStake(), 1);
        uint256 b = _bet(bob, FLIP, 1, _minStake(), 1);
        uint64 target = house.getBet(a).targetRound;
        assertEq(house.getBet(b).targetRound, target);
        _settle(target, _ids(a));
        _settle(target, _ids(a, b)); // a is skipped, b settles
        assertEq(uint8(house.getBet(b).status), uint8(IDegensHouse.BetStatus.Settled));
        uint256[2] memory sig = _sign(target);
        vm.expectRevert(IDegensHouse.NothingToSettle.selector);
        house.settle(target, sig, _ids(a, b));
    }

    function test_settlingAnUnknownBetOrTheWrongRoundReverts() public {
        uint256 id = _bet(alice, FLIP, 0, _minStake(), 1);
        uint64 target = house.getBet(id).targetRound;
        vm.warp(_roundTime(target + 1));
        uint256[2] memory sig = _sign(target);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.UnknownBet.selector, 99));
        house.settle(target, sig, _ids(99));
        uint256[2] memory sigNext = _sign(target + 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WrongRound.selector, id, target));
        house.settle(target + 1, sigNext, _ids(id));
    }

    function test_aRefusedPayoutBecomesClaimable() public {
        uint256 id = _betWithOutcome(alice, FLIP, 1, _minStake(), 1, true);
        _refuse(alice, true);
        uint256 payout = _minStake() * 198 / 100;
        uint64 target = house.getBet(id).targetRound;
        vm.warp(_roundTime(target));
        uint256[2] memory sig = _sign(target);
        vm.expectEmit(address(house));
        emit IDegensHouse.PayoutDeferred(id, alice, payout);
        house.settle(target, sig, _ids(id));
        assertEq(house.claimable(alice), payout);
        assertEq(house.getBet(id).payout, payout, "the payout is recorded either way");
        (uint256 held,, uint256 owed,,,) = house.bankroll();
        assertEq(owed, payout);
        assertEq(held, _bankroll() + _minStake(), "the LAX stays in the house until claimed");
    }

    function test_aPushNeedsThePayoutGasFloor() public {
        uint256 win = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, true);
        uint64 target = house.getBet(win).targetRound;
        vm.warp(_roundTime(target));
        uint256[2] memory sig = _sign(target);
        vm.expectRevert(IDegensHouse.PayoutGasTooLow.selector);
        house.settle{gas: 450_000}(target, sig, _ids(win)); // verification leaves less than 350k for the push
        house.settle{gas: 1_000_000}(target, sig, _ids(win));
        assertEq(uint8(house.getBet(win).status), uint8(IDegensHouse.BetStatus.Settled));
    }

    function test_aLosingBetNeedsNoPayoutGas() public {
        uint256 lose = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, false);
        uint64 target = house.getBet(lose).targetRound;
        vm.warp(_roundTime(target));
        uint256[2] memory sig = _sign(target);
        house.settle{gas: 450_000}(target, sig, _ids(lose));
        assertEq(uint8(house.getBet(lose).status), uint8(IDegensHouse.BetStatus.Settled));
    }

    // ================================================================ the daily loss cap

    function _capMin() internal pure returns (uint256) {
        return _bounds()[6]; // 100 LAX, or 10 LITHO
    }

    /// A house whose daily loss cap is the bottom of its range, so one Dice win at 19.8x trips it.
    function _lowCapHouse() internal {
        uint256[4] memory l = _launch();
        l[3] = _capMin();
        house = _deploy(TestBeacon.publicKey(), _bounds(), l);
        _fundHouse(_bankroll());
        _approve(alice, type(uint256).max);
        _approve(bob, type(uint256).max);
    }

    function _nextMidnight() internal view returns (uint256) {
        return (block.timestamp / 1 days + 1) * 1 days;
    }

    function test_todayStartsEmpty() public view {
        (int256 net, uint256 cap, bool reached, uint256 reopensAt) = house.today();
        assertEq(net, 0);
        assertEq(cap, _launch()[3]);
        assertFalse(reached);
        assertEq(reopensAt, 0);
    }

    function test_settledBetsMoveTodaysNetByPayoutMinusStakes() public {
        uint256 lose = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, false);
        uint256 win = _betWithOutcome(bob, FLIP, 1, 2 * _minStake(), 1, true);
        _settleBet(lose);
        (int256 net,,,) = house.today();
        assertEq(net, -int256(_minStake()));
        _settleBet(win);
        (net,,,) = house.today();
        assertEq(net, -int256(_minStake()) + int256(_minStake() * 196 / 100)); // win: 3.96 - 2 stakes
    }

    function test_reachingTheCapTripsItAndClosesNewBetsUntilMidnight() public {
        _lowCapHouse();
        uint256 stake = 6 * _minStake(); // Dice at 5%: 6 stakes x 19.8 = 118.8 stakes, net +112.8 (cap: 100)
        uint256 win = _betWithOutcome(alice, DICE, 500, stake, 1, true);
        uint256 day = block.timestamp / 1 days;
        int256 expectNet = int256(stake * 198_000 / 10_000) - int256(stake);
        IDegensHouse.Bet memory b = house.getBet(win);
        vm.warp(_roundTime(b.targetRound));
        uint256[2] memory sig = _sign(b.targetRound);
        vm.expectEmit(address(house));
        emit IDegensHouse.DailyLossCapTripped(day, expectNet, _capMin());
        house.settle(b.targetRound, sig, _ids(win));

        (int256 net, uint256 cap, bool reached, uint256 reopensAt) = house.today();
        assertEq(net, expectNet);
        assertEq(cap, _capMin());
        assertTrue(reached);
        assertEq(reopensAt, _nextMidnight());
        _expectBetRevert(
            bob, FLIP, 0, _minStake(), 1, abi.encodeWithSelector(IDegensHouse.DailyLossCapReached.selector, _nextMidnight())
        );

        vm.warp(_nextMidnight());
        (net,, reached, reopensAt) = house.today();
        assertEq(net, 0);
        assertFalse(reached);
        assertEq(reopensAt, 0);
        _bet(bob, FLIP, 0, _minStake(), 1);
    }

    function test_aTrippedCapStaysTrippedWhenLaterLossesBringTheNetBack() public {
        _lowCapHouse();
        uint256 open = _betWithOutcome(bob, FLIP, 0, 10 * _minStake(), 2, false); // placed before the trip
        uint256 win = _betWithOutcome(alice, DICE, 500, 6 * _minStake(), 1, true);
        _settleBet(win); // net +112.8 stakes
        _settleBet(open); // a 20-stake house win takes it to +92.8, below the cap; settling is never gated
        (int256 net,, bool reached,) = house.today();
        assertLt(net, int256(_capMin()));
        assertTrue(reached, "closed until 00:00 UTC");
        _expectBetRevert(
            bob, FLIP, 0, _minStake(), 1, abi.encodeWithSelector(IDegensHouse.DailyLossCapReached.selector, _nextMidnight())
        );
    }

    function test_aDeferredPayoutCountsAsPaid() public {
        uint256 win = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, true);
        _refuse(alice, true);
        _settleBet(win);
        (int256 net,,,) = house.today();
        assertEq(net, int256(_minStake() * 98 / 100));
    }

    function test_aBetCountsOnTheDayItSettles() public {
        vm.warp(_nextMidnight() - 20); // the target round is ~30 s away, after midnight
        uint256 id = _bet(alice, FLIP, 0, _minStake(), 1);
        uint256 betDay = block.timestamp / 1 days;
        _settleBet(id);
        assertEq(block.timestamp / 1 days, betDay + 1);
        (int256 net,,,) = house.today();
        assertTrue(net != 0, "counted today, the settle day");
    }

    // ================================================================ claims

    function _deferredWin() internal returns (uint256 id, uint256 payout) {
        id = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, true);
        _refuse(alice, true);
        _settleBet(id);
        payout = _minStake() * 198 / 100;
    }

    function test_anyoneCanClaimForAPlayerOnceTheRefusalClears() public {
        (, uint256 payout) = _deferredWin();
        _refuse(alice, false);
        uint256 before = _balance(alice);
        vm.expectEmit(address(house));
        emit IDegensHouse.Claimed(alice, payout);
        vm.prank(bob);
        house.claim(alice);
        assertEq(_balance(alice), before + payout, "paid to the player, not the caller");
        assertEq(house.claimable(alice), 0);
        (uint256 held,, uint256 owed,,,) = house.bankroll();
        assertEq(owed, 0);
        assertEq(held, _bankroll() + _minStake() - payout);
    }

    function test_aClaimStillRefusedRevertsAndKeepsTheCredit() public {
        (, uint256 payout) = _deferredWin();
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.ClaimSendFailed.selector, alice));
        house.claim(alice);
        assertEq(house.claimable(alice), payout);
    }

    function test_claimingNothingReverts() public {
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.NothingToClaim.selector, alice));
        house.claim(alice);
    }

    // ================================================================ refunds

    function _unsettledBetFor() internal returns (uint256 id, uint256 refundableAt) {
        id = _betFor(bob, DICE, 2000, _minStake(), 3, alice, false); // bob pays, alice would be paid
        refundableAt = _roundTime(house.getBet(id).targetRound) + 72 hours;
    }

    function test_aBetUnsettled72HoursAfterItsRoundRefundsThePayer() public {
        (uint256 id, uint256 refundableAt) = _unsettledBetFor();
        uint256 bobBefore = _balance(bob);
        vm.warp(refundableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.NotRefundableYet.selector, id, refundableAt));
        house.refund(id);

        vm.warp(refundableAt);
        vm.expectEmit(address(house));
        emit IDegensHouse.BetRefunded(id, bob, 3 * _minStake());
        vm.prank(settler);
        house.refund(id);
        assertEq(_balance(bob), bobBefore + 3 * _minStake());
        assertEq(uint8(house.getBet(id).status), uint8(IDegensHouse.BetStatus.Refunded));
        (uint256 held, uint256 reserved,,,, uint256 open) = house.bankroll();
        assertEq(held, _bankroll());
        assertEq(reserved, 0);
        assertEq(open, 0);
        (int256 net,,,) = house.today();
        assertEq(net, 0, "refunds don't count toward the daily net");
    }

    function test_aRefundedBetNeitherSettlesNorRefundsAgain() public {
        (uint256 id, uint256 refundableAt) = _unsettledBetFor();
        vm.warp(refundableAt);
        house.refund(id);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BetNotOpen.selector, id));
        house.refund(id);
        uint64 target = house.getBet(id).targetRound;
        uint256[2] memory sig = _sign(target);
        vm.expectRevert(IDegensHouse.NothingToSettle.selector);
        house.settle(target, sig, _ids(id)); // never a re-roll
    }

    function test_aSettledOrUnknownBetCannotBeRefunded() public {
        (uint256 id, uint256 refundableAt) = _unsettledBetFor();
        _settleBet(id);
        vm.warp(refundableAt);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BetNotOpen.selector, id));
        house.refund(id);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.UnknownBet.selector, 42));
        house.refund(42);
    }

    function test_aRefusedRefundIsCreditedToThePayer() public {
        (uint256 id, uint256 refundableAt) = _unsettledBetFor();
        _refuse(bob, true);
        vm.warp(refundableAt);
        vm.expectEmit(address(house));
        emit IDegensHouse.PayoutDeferred(id, bob, 3 * _minStake());
        house.refund(id);
        assertEq(house.claimable(bob), 3 * _minStake());
        assertEq(uint8(house.getBet(id).status), uint8(IDegensHouse.BetStatus.Refunded));
    }

    function test_aRefundNeedsThePayoutGasFloor() public {
        (uint256 id, uint256 refundableAt) = _unsettledBetFor();
        vm.warp(refundableAt);
        vm.expectRevert(IDegensHouse.PayoutGasTooLow.selector);
        house.refund{gas: 300_000}(id);
    }

    // ================================================================ owner and guardian

    function test_ownerCallsRejectEveryoneElse() public {
        vm.startPrank(guardian);
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.setNewBetsPaused(true);
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.setNewBetsPaused(false); // the guardian can never unpause
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.setLimits(100, _maxPayout(), _minStake(), _launch()[3]);
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.announceWithdrawal(guardian, 1);
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.executeWithdrawal();
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.cancelWithdrawal();
        vm.expectRevert(IDegensHouse.NotOwner.selector);
        house.setGuardian(guardian);
        vm.stopPrank();
    }

    function test_pausingStopsNewBetsButNeverSettleClaimOrRefund() public {
        uint256 toSettle = _bet(alice, FLIP, 0, _minStake(), 1);
        (uint256 toRefund, uint256 refundableAt) = _unsettledBetFor();
        (, uint256 owed) = _deferredWin();
        _refuse(alice, false);

        vm.expectEmit(address(house));
        emit IDegensHouse.NewBetsPauseSet(true);
        vm.prank(owner);
        house.setNewBetsPaused(true);
        assertTrue(house.newBetsPaused());
        _expectBetRevert(bob, FLIP, 0, _minStake(), 1, abi.encodeWithSelector(IDegensHouse.NewBetsArePaused.selector));

        _settleBet(toSettle);
        house.claim(alice);
        assertEq(house.claimable(alice), 0);
        assertGt(owed, 0);
        vm.warp(refundableAt);
        house.refund(toRefund);

        vm.prank(owner);
        house.setNewBetsPaused(false);
        _bet(bob, FLIP, 0, _minStake(), 1);
    }

    function test_setLimitsChangesAllFourWithinTheBoundsAndOpenBetsKeepTheirTerms() public {
        uint256 open = _bet(alice, PLINKO, 0, _minStake(), 5);
        uint256 reservedBefore = house.getBet(open).reserved;
        uint256[8] memory b = _bounds();
        vm.expectEmit(address(house));
        emit IDegensHouse.LimitsSet(b[0], b[3], b[4], b[7]);
        vm.prank(owner);
        house.setLimits(b[0], b[3], b[4], b[7]); // risk at its floor, the rest at the pilot ceiling
        (uint256 risk, uint256 maxPay, uint256 minStake, uint256 cap) = house.limits();
        assertEq(abi.encode(risk, maxPay, minStake, cap), abi.encode(b[0], b[3], b[4], b[7]));
        assertEq(house.getBet(open).reserved, reservedBefore);

        uint256[4] memory l = _launch();
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(0), b[0] - 1));
        house.setLimits(b[0] - 1, l[1], l[2], l[3]);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(1), b[3] + 1));
        house.setLimits(l[0], b[3] + 1, l[2], l[3]);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(2), b[5] + 1));
        house.setLimits(l[0], l[1], b[5] + 1, l[3]);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.LimitOutOfRange.selector, uint8(3), b[6] - 1));
        house.setLimits(l[0], l[1], l[2], b[6] - 1);
        vm.stopPrank();
    }

    function test_aWithdrawalWaits48HoursAndTakesOnlyUnreservedBankroll() public {
        address vault = makeAddr("vault");
        uint256 amount = 1_000 * _unit();
        vm.expectEmit(address(house));
        emit IDegensHouse.WithdrawalAnnounced(vault, amount, block.timestamp + 48 hours);
        vm.prank(owner);
        house.announceWithdrawal(vault, amount);
        (address to, uint256 amt, uint256 at) = house.pendingWithdrawal();
        assertEq(abi.encode(to, amt, at), abi.encode(vault, amount, block.timestamp + 48 hours));

        vm.startPrank(owner);
        vm.expectRevert(IDegensHouse.WithdrawalPending.selector);
        house.announceWithdrawal(vault, 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WithdrawalNotReady.selector, at));
        house.executeWithdrawal();
        vm.warp(at);
        vm.expectEmit(address(house));
        emit IDegensHouse.WithdrawalExecuted(vault, amount);
        house.executeWithdrawal();
        vm.stopPrank();

        assertEq(_balance(vault), amount);
        (uint256 held,,,,,) = house.bankroll();
        assertEq(held, _bankroll() - amount);
        (to, amt, at) = house.pendingWithdrawal();
        assertEq(abi.encode(to, amt, at), abi.encode(address(0), 0, 0));
        vm.prank(owner);
        vm.expectRevert(IDegensHouse.NoWithdrawalPending.selector);
        house.executeWithdrawal();
    }

    function test_aWithdrawalAboveTheUnreservedBankrollReverts() public {
        vm.prank(owner);
        house.announceWithdrawal(owner, _bankroll());
        _bet(alice, CRASH, 5000, _minStake(), 1); // reserves 50 stakes; the stake comes in too
        (,,, uint256 unreserved,,) = house.bankroll();
        assertEq(unreserved, _bankroll() + _minStake() - 50 * _minStake());
        vm.warp(block.timestamp + 48 hours);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WithdrawalAboveUnreserved.selector, unreserved));
        house.executeWithdrawal();
    }

    function test_aWithdrawalCanBeCancelled() public {
        vm.startPrank(owner);
        vm.expectRevert(IDegensHouse.NoWithdrawalPending.selector);
        house.cancelWithdrawal();
        house.announceWithdrawal(owner, 5 * _unit());
        vm.expectEmit(address(house));
        emit IDegensHouse.WithdrawalCancelled(owner, 5 * _unit());
        house.cancelWithdrawal();
        house.announceWithdrawal(bob, 1); // a new one may follow
        vm.stopPrank();
    }

    function test_aWithdrawalTheTokenRefusesReverts() public {
        address vault = makeAddr("vault");
        vm.prank(owner);
        house.announceWithdrawal(vault, _unit());
        _refuse(vault, true);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(owner);
        vm.expectRevert(IDegensHouse.WithdrawalSendFailed.selector);
        house.executeWithdrawal();
    }

    function test_theGuardianCanOnlyPause() public {
        vm.prank(bob);
        vm.expectRevert(IDegensHouse.NotGuardian.selector);
        house.guardianPause();

        vm.expectEmit(address(house));
        emit IDegensHouse.NewBetsPauseSet(true);
        vm.prank(guardian);
        house.guardianPause();
        assertTrue(house.newBetsPaused());
        _expectBetRevert(bob, FLIP, 0, _minStake(), 1, abi.encodeWithSelector(IDegensHouse.NewBetsArePaused.selector));
        (int256 net,,,) = house.today();
        (uint256 held,,,,,) = house.bankroll();
        assertEq(net, 0);
        assertEq(held, _bankroll(), "no tokens moved");
    }

    function test_theOwnerReplacesOrRemovesTheGuardian() public {
        address next = makeAddr("next guardian");
        vm.expectEmit(address(house));
        emit IDegensHouse.GuardianSet(next);
        vm.prank(owner);
        house.setGuardian(next);
        assertEq(house.guardian(), next);
        vm.prank(guardian);
        vm.expectRevert(IDegensHouse.NotGuardian.selector);
        house.guardianPause();

        vm.prank(owner);
        house.setGuardian(address(0));
        vm.prank(address(0));
        vm.expectRevert(IDegensHouse.NotGuardian.selector);
        house.guardianPause();
    }

    // ================================================================ a player's bets

    function _idsOf(IDegensHouse.Bet[] memory bets) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](bets.length);
        for (uint256 i = 0; i < bets.length; i++) {
            ids[i] = bets[i].id;
        }
    }

    function _list(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory l) {
        l = new uint256[](3);
        (l[0], l[1], l[2]) = (a, b, c);
    }

    function test_betsOfPagesThroughAPlayersBetsNewestFirst() public {
        _bet(alice, FLIP, 0, _minStake(), 1); // 1
        _bet(bob, FLIP, 0, _minStake(), 1); // 2
        _betFor(bob, FLIP, 1, _minStake(), 1, alice, false); // 3: bob pays, listed under alice
        _bet(bob, FLIP, 0, _minStake(), 1); // 4
        _bet(alice, DICE, 5000, _minStake(), 2); // 5

        assertEq(_idsOf(house.betsOf(alice, 0, 10)), _list(5, 3, 1));
        assertEq(_idsOf(house.betsOf(alice, 0, 2)), _ids(5, 3));
        assertEq(_idsOf(house.betsOf(alice, 3, 10)), _ids(1));
        assertEq(_idsOf(house.betsOf(alice, 4, 10)), _ids(3, 1), "beforeId need not be the player's own bet");
        assertEq(house.betsOf(alice, 1, 10).length, 0);
        assertEq(house.betsOf(alice, 0, 0).length, 0);
        assertEq(house.betsOf(makeAddr("carol"), 0, 10).length, 0);
        assertEq(_idsOf(house.betsOf(bob, 0, 10)), _ids(4, 2));
        assertEq(house.betsOf(alice, 0, 10)[0].rounds, 2, "full bets, not just ids");
    }

    function test_maxStakeRejectsWhatABetWouldReject() public {
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BadRounds.selector, uint8(0)));
        house.maxStake(FLIP, 0, 0, false);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BadChoice.selector, CRASH, uint32(100)));
        house.maxStake(CRASH, 100, 1, false);
    }
}

contract HouseLaxTest is HouseBehaviour {
    function _litho() internal pure override returns (bool) {
        return false;
    }
}

contract HouseLithoTest is HouseBehaviour {
    function _litho() internal pure override returns (bool) {
        return true;
    }
}
