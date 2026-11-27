// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console2} from "forge-std/console2.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";
import {HouseHandler} from "./HouseHandler.sol";

/// SPEC 3.7 invariants for each house: held >= reserved + totalClaimable, no bet settled twice, refunds only from
/// 72 h, the guardian can only pause, every table <= 99%; plus the counts agree with the bets and the real balance.
abstract contract HouseInvariants is HouseFixture {
    HouseHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new HouseHandler(house, gw, owner, guardian);
        targetContract(address(handler));
        // Weighted towards the money paths: a selector listed n times is picked n times as often.
        bytes4[] memory s = new bytes4[](19);
        (s[0], s[1], s[2]) = (HouseHandler.bet.selector, HouseHandler.bet.selector, HouseHandler.bet.selector);
        (s[3], s[4], s[5]) = (HouseHandler.settle.selector, HouseHandler.settle.selector, HouseHandler.settle.selector);
        (s[6], s[7]) = (HouseHandler.claim.selector, HouseHandler.claim.selector);
        (s[8], s[9]) = (HouseHandler.refund.selector, HouseHandler.refund.selector);
        (s[10], s[11], s[12]) = (HouseHandler.refuse.selector, HouseHandler.warp.selector, HouseHandler.topUp.selector);
        (s[13], s[14], s[15]) =
            (HouseHandler.ownerSetLimits.selector, HouseHandler.ownerPause.selector, HouseHandler.ownerWithdraw.selector);
        (s[16], s[17], s[18]) = (HouseHandler.guardianActs.selector, HouseHandler.resettle.selector, HouseHandler.bet.selector);
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
    }

    function invariant_heldCoversReservedAndClaimable() public view {
        (uint256 held, uint256 reserved, uint256 owed,,,) = house.bankroll();
        assertGe(held, reserved + owed);
    }

    function invariant_theCountIsTheRealBalanceLessUnsyncedTopUps() public view {
        (uint256 held,,,,,) = house.bankroll();
        assertEq(handler.realBalance(), held + handler.uncountedTopUps());
    }

    function invariant_reservedAndOpenBetsAreTheOpenBetsSums() public view {
        uint256 reserved;
        uint256 open;
        for (uint256 id = 1; id < house.nextBetId(); id++) {
            IDegensHouse.Bet memory b = house.getBet(id);
            if (b.status == IDegensHouse.BetStatus.Open) {
                reserved += b.reserved;
                open++;
            }
        }
        (, uint256 r,,,, uint256 o) = house.bankroll();
        assertEq(r, reserved);
        assertEq(o, open);
        assertEq(open, handler.openCount());
    }

    function invariant_aRefusedClaimKeepsTheCredit() public view {
        assertFalse(handler.claimWhileRefused());
    }

    function invariant_totalClaimableIsTheSumOfCredits() public view {
        uint256 sum;
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            sum += house.claimable(handler.actors(i));
        }
        (,, uint256 owed,,,) = house.bankroll();
        assertEq(owed, sum);
    }

    function invariant_noBetIsSettledTwice() public view {
        assertFalse(handler.settledTwice());
        for (uint256 i = 0; i < handler.settledCount(); i++) {
            uint256 id = handler.settledIds(i);
            IDegensHouse.Bet memory b = house.getBet(id);
            assertEq(uint8(b.status), uint8(IDegensHouse.BetStatus.Settled));
            assertEq(keccak256(abi.encode(b.payout, b.entries)), handler.settledFingerprint(id));
            assertLe(b.payout, b.reserved);
        }
    }

    function invariant_refundsOnlyFrom72Hours() public view {
        assertFalse(handler.refundBefore72h());
    }

    function invariant_theGuardianCanOnlyPause() public view {
        assertFalse(handler.guardianDidMore());
    }

    function invariant_everyTableReturnsAtMost99Percent() public view {
        assertFalse(handler.tableAbove99());
    }

    /// A deterministic 1,500-step walk over the same handler, to show it reaches every money path the invariants
    /// guard (the fuzzed runs are shorter and random).
    function test_theHandlerReachesEveryMoneyPath() public {
        for (uint256 i = 0; i < 1_500; i++) {
            uint256 r = uint256(keccak256(abi.encode(i)));
            uint256 pick = r % 10;
            if (pick < 3) handler.bet(r >> 8, r >> 16, r >> 24, r >> 32, uint8(r >> 40), (r >> 48) % 3 == 0, r >> 56);
            else if (pick < 5) handler.settle(r >> 8, r >> 16);
            else if (pick == 5) handler.claim(r >> 8, (r >> 16) % 2 == 0);
            else if (pick == 6) handler.refund(r >> 8, uint32(r >> 16), (r >> 48) % 2 == 0);
            else if (pick == 7) handler.refuse(r >> 8, (r >> 16) % 3 == 0);
            else if (pick == 8) handler.warp(uint32(r >> 8) % 600);
            else handler.topUp(r >> 8, (r >> 16) % 2 == 0);
        }
        console2.log("placed", handler.placed(), "settled", handler.settledBets());
        console2.log("refunded", handler.refunded(), "claimed", handler.claimed());
        assertGt(handler.placed(), 100);
        assertGt(handler.settledBets(), 50);
        assertGt(handler.refunded(), 5);
        assertGt(handler.claimed(), 0);
        invariant_heldCoversReservedAndClaimable();
        invariant_theCountIsTheRealBalanceLessUnsyncedTopUps();
        invariant_reservedAndOpenBetsAreTheOpenBetsSums();
        invariant_totalClaimableIsTheSumOfCredits();
        invariant_noBetIsSettledTwice();
    }

    /// One line per run (-vv), to see that the runs reach the money paths.
    function afterInvariant() public view {
        console2.log("placed", handler.placed(), "settled", handler.settledBets());
        console2.log("refunded", handler.refunded(), "claimed", handler.claimed());
    }
}

contract HouseInvariantsLax is HouseInvariants {
    function _litho() internal pure override returns (bool) {
        return false;
    }
}

contract HouseInvariantsLitho is HouseInvariants {
    function _litho() internal pure override returns (bool) {
        return true;
    }
}
