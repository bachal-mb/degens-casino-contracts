// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console2} from "forge-std/console2.sol";
import {PromoFixture} from "../utils/PromoFixture.sol";
import {PromoHandler} from "./PromoHandler.sol";

/// SPEC 3.7 invariants for the promo: held >= outstanding credit, plus its count never above the real balance, the
/// buckets equal to a ghost of every player's credit, one grant per address, one restore per bet; and the LAX
/// house's own invariant while free bets run through it.
contract PromoInvariants is PromoFixture {
    PromoHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new PromoHandler(house, promo, gw, owner, guardian, signerKey);
        targetContract(address(handler));
    }

    function invariant_heldCoversOutstandingCredit() public view {
        (uint256 held, uint256 outstanding,) = promo.pool();
        assertGe(held, outstanding);
    }

    function invariant_theCountNeverExceedsTheRealBalance() public view {
        (uint256 held,,) = promo.pool();
        assertLe(held, gw.balanceOf(address(promo)));
    }

    function invariant_outstandingCreditIsEveryPlayersUnexpiredDayCredit() public view {
        uint256 today = block.timestamp / 1 days;
        uint256 sum;
        for (uint256 i = 0; i < handler.playerCount(); i++) {
            address p = handler.players(i);
            if (handler.ghostExpiry(p) / 1 days >= today) sum += handler.ghostCredit(p);
            (uint256 credit, uint256 expiresAt,) = promo.creditOf(p);
            assertEq(expiresAt, handler.ghostExpiry(p));
            assertEq(credit, block.timestamp < expiresAt ? handler.ghostCredit(p) : 0);
        }
        (, uint256 outstanding,) = promo.pool();
        assertEq(outstanding, sum);
    }

    function invariant_oneGrantPerAddressAndOneRestorePerBet() public view {
        assertFalse(handler.grantedTwice());
        assertFalse(handler.restoredTwice());
    }

    function invariant_theHouseStillCoversWhatItOwes() public view {
        (uint256 held, uint256 reserved, uint256 owed,,,) = house.bankroll();
        assertGe(held, reserved + owed);
    }

    function test_theHandlerReachesEveryPromoPath() public {
        for (uint256 i = 0; i < 1_000; i++) {
            uint256 r = uint256(keccak256(abi.encode("promo", i)));
            uint256 pick = r % 10;
            if (pick < 2) handler.claimAndBet(r >> 8, r >> 16, r >> 24, uint8(r >> 32), r >> 40);
            else if (pick < 4) handler.placeFreeBet(r >> 8, r >> 16, r >> 24, uint8(r >> 32));
            else if (pick == 4) handler.settle(r >> 8);
            else if (pick == 5) handler.refundFreeBet(r >> 8, (r >> 16) % 2 == 0);
            else if (pick == 6) handler.freezePromo((r >> 8) % 4 == 0);
            else if (pick == 7) handler.warp(uint32(r >> 8));
            else if (pick == 8) handler.topUp(r >> 8, (r >> 16) % 2 == 0);
            else handler.ownerWithdraw(r >> 8, (r >> 16) % 2 == 0);
        }
        console2.log("grants", handler.grants(), "free bets", handler.placed());
        console2.log("restored", handler.restored());
        assertGt(handler.grants(), 5);
        assertGt(handler.placed(), 20);
        // >= 3: grants of 5-20 LAX (SPEC 10.27) take a different path than fixed 5 LAX grants did (4 restores then, 3 now).
        // This walk proves each path is reachable; the invariant runs exercise refunds in depth.
        assertGe(handler.restored(), 3);
        invariant_heldCoversOutstandingCredit();
        invariant_theCountNeverExceedsTheRealBalance();
        invariant_outstandingCreditIsEveryPlayersUnexpiredDayCredit();
        invariant_oneGrantPerAddressAndOneRestorePerBet();
        invariant_theHouseStillCoversWhatItOwes();
    }
}
