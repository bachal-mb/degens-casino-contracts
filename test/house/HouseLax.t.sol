// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// LAX house only (SPEC 3.2): stakes through the gateway's transfer_from, no LITHO accepted.
contract HouseLaxOnlyTest is HouseFixture {
    function _litho() internal pure override returns (bool) {
        return false;
    }

    function _expectPullFailed(address who) internal {
        vm.prank(who);
        vm.expectRevert(IDegensHouse.StakePullFailed.selector);
        house.bet(FLIP, 0, 1 ether, 1);
    }

    function test_aBetWithLithoAttachedReverts() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(IDegensHouse.UnexpectedValue.selector);
        house.bet{value: 1}(FLIP, 0, 1 ether, 1);
    }

    function test_theLaxHouseRefusesPlainLitho() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(house).call{value: 1}("");
        assertFalse(ok);
        assertEq(bytes4(ret), IDegensHouse.UnexpectedValue.selector);
    }

    function test_theStakeIsPulledFromTheCallerAgainstItsSessionBudget() public {
        _approve(alice, 5 ether); // a session budget of 5 LAX
        _bet(alice, FLIP, 0, 2 ether, 2);
        assertEq(gw.allowance(alice, address(house)), 1 ether, "budget spent by stake x rounds");
        vm.prank(alice);
        vm.expectRevert(IDegensHouse.StakePullFailed.selector);
        house.bet(FLIP, 0, 1 ether, 2); // 2 LAX against the 1 LAX left
    }

    function test_aBetBeyondTheBalanceFailsThePull() public {
        address poor = makeAddr("poor");
        gw.mint(poor, 1 ether - 1);
        _approve(poor, type(uint256).max);
        _expectPullFailed(poor);
    }

    function test_whileLaxIsPausedTheStakeCannotBePulled() public {
        gw.setPaused(true);
        _expectPullFailed(alice);
    }

    function test_aFrozenWalletCannotBet() public {
        gw.setFrozen(alice, true);
        _expectPullFailed(alice);
    }

    function test_aFrozenHouseCannotTakeStakes() public {
        gw.setFrozen(address(house), true);
        _expectPullFailed(alice);
    }

    function test_aPullAnsweredFalseCountsAsRefused() public {
        gw.setAnswerFalse(true);
        _expectPullFailed(alice);
    }

    function test_aRefusedPullLeavesNoBetBehind() public {
        gw.setPaused(true);
        _expectPullFailed(alice);
        assertEq(house.nextBetId(), 1);
        (uint256 held, uint256 reserved,,,, uint256 open) = house.bankroll();
        assertEq(held, _bankroll());
        assertEq(reserved, 0);
        assertEq(open, 0);
    }

    function test_aLaxAdminBurnShowsOnlyAfterSyncAndClosesBetsWhenNothingIsUnreserved() public {
        uint256 open = _bet(alice, CRASH, 5000, 1 ether, 1); // reserves 50 LAX
        gw.adminBurn(address(house), 19_960 ether); // leaves 41 LAX: less than is reserved
        (uint256 held,,,,,) = house.bankroll();
        assertEq(held, 20_001 ether, "the count doesn't see the burn yet");
        house.sync();
        (uint256 heldNow, uint256 reserved,, uint256 unreserved, uint256 maxNow,) = house.bankroll();
        assertEq(heldNow, 41 ether);
        assertEq(reserved, 50 ether);
        assertEq(unreserved, 0);
        assertEq(maxNow, 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.StakeAboveMax.selector, 0));
        house.bet(FLIP, 0, 1 ether, 1);
        _settleBet(open); // settling never stops; a payout the house can't cover is deferred, not lost
        assertEq(uint8(house.getBet(open).status), uint8(IDegensHouse.BetStatus.Settled));
    }

    function test_syncRevertsWhenTheBalanceCannotBeRead() public {
        vm.etch(GATEWAY, ""); // before the gateway existed, a call to 0x…f000 did nothing and returned 0x
        vm.expectRevert(IDegensHouse.BalanceReadFailed.selector);
        house.sync();
    }
}
