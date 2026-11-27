// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensPromo} from "../../src/interfaces/IDegensPromo.sol";
import {PromoFixture} from "../utils/PromoFixture.sol";

/// SPEC 3.7 fuzz tests for the promo: credit buckets across expiry days, and stake x rounds against credit.
contract PromoFuzzTest is PromoFixture {
    /// Two players claim at fuzzed times (same or different UTC days), spend part of their credit, and the pool is
    /// read at a fuzzed later time. Outstanding credit = every player's remaining credit whose expiry DAY is today
    /// or later (README: it over-counts by credit that expired earlier today).
    function testFuzz_outstandingCreditFollowsExpiryDays(uint32 gap, uint8 spendA, uint8 spendB, uint32 later) public {
        spendA = uint8(bound(spendA, 1, 5));
        spendB = uint8(bound(spendB, 1, 5));
        _claimAndBet(_request(alice, "Coin Flip", 0, spendA, 1));
        (, uint256 expA,) = promo.creditOf(alice);
        vm.warp(block.timestamp + bound(gap, 0, 9 days));
        _claimAndBet(_request(bob, "Roulette", 2, spendB, 1));
        (, uint256 expB,) = promo.creditOf(bob);
        vm.warp(block.timestamp + bound(later, 0, 20 days));

        uint256 today = block.timestamp / 1 days;
        uint256 expected;
        if (expA / 1 days >= today) expected += (5 - uint256(spendA)) * 1 ether;
        if (expB / 1 days >= today) expected += (5 - uint256(spendB)) * 1 ether;
        (uint256 held, uint256 outstanding, uint256 unallocated) = promo.pool();
        assertEq(outstanding, expected);
        assertEq(held, POOL - uint256(spendA + spendB) * 1 ether);
        assertEq(unallocated, held - outstanding);
        assertGe(held, outstanding, "held >= outstanding credit");
    }

    function testFuzz_stakeTimesRoundsMustFitTheCredit(uint8 first, uint8 stakeLAX, uint8 rounds) public {
        first = uint8(bound(first, 1, 5));
        stakeLAX = uint8(bound(stakeLAX, 1, 5));
        rounds = uint8(bound(rounds, 1, 20));
        _claimAndBet(_request(alice, "Coin Flip", 0, first, 1));
        uint256 left = (5 - uint256(first)) * 1 ether;
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 9500, stakeLAX, rounds);
        bytes memory sig = _sig(aliceKey, _freeBetDigest(r));
        if (uint256(stakeLAX) * rounds * 1 ether > left) {
            vm.expectRevert(abi.encodeWithSelector(IDegensPromo.CreditTooLow.selector, left));
        }
        promo.placeFreeBet(r, sig);
    }
}
