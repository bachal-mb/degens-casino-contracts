// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// Burns whatever gas it's given on receipt.
contract GasBurner {
    receive() external payable {
        while (true) {}
    }
}

/// Tries to bet again from inside a LITHO payment.
contract ReentrantPlayer {
    IDegensHouse internal immutable house;
    bool public reentered;
    bool public attempted;

    constructor(IDegensHouse h) {
        house = h;
    }

    function play(uint256 stake) external payable returns (uint256) {
        return house.bet{value: stake}(0, 0, stake, 1);
    }

    receive() external payable {
        if (msg.sender != address(house) || attempted) return;
        attempted = true;
        try house.bet{value: msg.value}(0, 0, msg.value, 1) {
            reentered = true;
        } catch {}
    }
}

/// LITHO house only (SPEC 3.3): stakes arrive as msg.value; no approve.
contract HouseLithoOnlyTest is HouseFixture {
    function _litho() internal pure override returns (bool) {
        return true;
    }

    function test_msgValueMustEqualStakeTimesRounds() public {
        uint256 stake = 0.2 ether;
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WrongValue.selector, 0.6 ether));
        house.bet{value: 0.6 ether - 1}(FLIP, 0, stake, 3);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WrongValue.selector, 0.6 ether));
        house.bet{value: 0.6 ether + 1}(FLIP, 0, stake, 3);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.WrongValue.selector, 0.6 ether));
        house.betFor{value: 0}(FLIP, 0, stake, 3, bob, false);
        house.bet{value: 0.6 ether}(FLIP, 0, stake, 3);
        vm.stopPrank();
        assertEq(address(house).balance, _bankroll() + 0.6 ether);
    }

    function test_aRecipientThatEatsThe50kGasCapIsCreditedNotPaid() public {
        uint256 id = _betWithOutcome(alice, FLIP, 0, _minStake(), 1, true);
        vm.etch(alice, type(GasBurner).runtimeCode);
        _settleBet(id); // the settle itself still succeeds
        assertEq(house.claimable(alice), _minStake() * 198 / 100);
    }

    function test_aPaymentCannotReenterTheHouse() public {
        ReentrantPlayer p = new ReentrantPlayer(house);
        vm.deal(address(p), 1 ether);
        _warpForOutcome(FLIP, 0, 1, false, true);
        uint256 id = p.play(_minStake());
        _refuse(address(p), false);
        // The settle push carries 50k gas, too little to bet; the claim forwards all gas, so the guard must hold.
        vm.etch(address(p), type(RefusingReceiverForTest).runtimeCode);
        _settleBet(id);
        vm.etch(address(p), address(new ReentrantPlayer(house)).code);
        house.claim(address(p));
        assertTrue(ReentrantPlayer(payable(address(p))).attempted(), "it tried");
        assertFalse(ReentrantPlayer(payable(address(p))).reentered(), "and the guard stopped it");
        assertEq(house.nextBetId(), id + 1, "no bet was placed from inside the claim");
    }
}

contract RefusingReceiverForTest {
    receive() external payable {
        revert();
    }
}
