// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensPromo} from "../../src/interfaces/IDegensPromo.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensPromo} from "../../src/DegensPromo.sol";
import {PromoFixture} from "../utils/PromoFixture.sol";

/// The promo contract (SPEC 3.4, README "Promo").
contract PromoTest is PromoFixture {
    // ================================================================ deployment

    function test_deployFixesOwnerHouseSignerGuardianAndCap() public view {
        assertEq(promo.owner(), owner);
        assertEq(promo.house(), address(house));
        assertEq(promo.LAX(), LAX_V13);
        assertEq(promo.signer(), voucherSigner);
        assertEq(promo.guardian(), guardian);
        assertFalse(promo.claimsPaused());
        (uint256 used, uint256 cap, uint256 resetsAt) = promo.grantsToday();
        assertEq(used, 0);
        assertEq(cap, 100);
        assertEq(resetsAt, (block.timestamp / 1 days + 1) * 1 days);
    }

    function test_constantsMatchTheSpec() public view {
        (uint256 minGrant, uint256 maxGrant) = promo.grantRange();
        assertEq(minGrant, 5 ether);
        assertEq(maxGrant, 20 ether);
        assertEq(promo.CREDIT_LIFETIME(), 7 days);
        assertEq(promo.VALUE_CAP_BPS(), 7_000);
        assertEq(promo.WITHDRAWAL_DELAY(), 48 hours);
    }

    function test_theConstructorApprovesTheHouseThroughTheGateway() public view {
        assertEq(gw.allowance(address(promo), address(house)), type(uint256).max);
    }

    function test_deployRejectsAGrantCapOutsideOneToAThousand() public {
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.CapOutOfRange.selector, 0));
        new DegensPromo(owner, address(house), voucherSigner, guardian, 0, MAX_GRANTS);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.CapOutOfRange.selector, 1001));
        new DegensPromo(owner, address(house), voucherSigner, guardian, 1001, MAX_GRANTS);
    }

    function test_deployRejectsAMaxGrantsOutsideOneToTenThousand() public {
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.MaxGrantsOutOfRange.selector, 0));
        new DegensPromo(owner, address(house), voucherSigner, guardian, 100, 0);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.MaxGrantsOutOfRange.selector, 10_001));
        new DegensPromo(owner, address(house), voucherSigner, guardian, 100, 10_001);
    }

    function test_deploySetsTheMaxGrantsAndNoneAreMadeYet() public view {
        (uint256 total, uint256 max) = promo.grants();
        assertEq(total, 0);
        assertEq(max, MAX_GRANTS);
    }

    function test_deployRejectsALithoHouse() public {
        address lithoHouse = address(
            new MockHouseAsset(address(0))
        );
        vm.expectRevert();
        new DegensPromo(owner, lithoHouse, voucherSigner, guardian, 100, MAX_GRANTS);
    }

    function test_eip712DomainIsDegensCasinoFreeBetsOnThisChain() public view {
        (bytes1 fields, string memory name, string memory version, uint256 chainId, address verifying, bytes32 salt, uint256[] memory ext) =
            promo.eip712Domain();
        assertEq(fields, hex"0f");
        assertEq(name, "Degens Casino Free Bets");
        assertEq(version, "1");
        assertEq(chainId, 9005);
        assertEq(verifying, address(promo));
        assertEq(salt, bytes32(0));
        assertEq(ext.length, 0);
    }

    function test_theTypeHashesAreTheReadmes() public pure {
        assertEq(
            keccak256(
                "FreeBet(address player,string game,uint32 choice,uint256 stakeLAX,uint8 rounds,uint256 nonce,uint256 deadline)"
            ),
            0xe1f0722a07c1d4da9adb7340bb2f87d7c4d82935515d16965332a4b3879532c1
        );
        assertEq(
            keccak256("Voucher(address player,uint256 amount,uint256 expiresAt)"),
            0x097a14877566c81340e4838e2990044ddcafebb365f207ec7fa741e55f0229ba
        );
    }

    // ================================================================ the pool

    function test_syncAdoptsThePoolAndNothingIsAllocatedYet() public view {
        (uint256 held, uint256 outstanding, uint256 unallocated) = promo.pool();
        assertEq(held, POOL);
        assertEq(outstanding, 0);
        assertEq(unallocated, POOL);
    }

    function test_aTopUpCountsAfterSync() public {
        gw.mint(address(promo), 50 ether);
        vm.expectEmit(address(promo));
        emit IDegensPromo.PoolSynced(POOL, POOL + 50 ether);
        promo.sync();
        (uint256 held,,) = promo.pool();
        assertEq(held, POOL + 50 ether);
    }

    function test_syncRevertsWhenTheBalanceCannotBeRead() public {
        vm.etch(GATEWAY, "");
        vm.expectRevert(IDegensPromo.BalanceReadFailed.selector);
        promo.sync();
    }

    // ================================================================ claiming: the first free bet

    function test_theFirstFreeBetGrantsFiveLaxForSevenDaysAndPlacesIt() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 5000, 2, 1);
        uint256 expiresAt = block.timestamp + 7 days;
        vm.expectEmit(address(promo));
        emit IDegensPromo.GrantClaimed(alice, 5 ether, expiresAt);
        vm.expectEmit(address(promo));
        emit IDegensPromo.FreeBetPlaced(1, alice, r.nonce, 2 ether);
        uint256 id = _claimAndBet(r);

        assertEq(id, 1);
        (uint256 credit, uint256 exp, bool granted) = promo.creditOf(alice);
        assertEq(credit, 3 ether);
        assertEq(exp, expiresAt);
        assertTrue(granted);
        IDegensHouse.Bet memory b = house.getBet(id);
        assertEq(b.payer, address(promo));
        assertEq(b.payoutTo, alice);
        assertTrue(b.winningsOnly);
        assertEq(b.game, DICE);
        assertEq(b.choice, 5000);
        assertEq(b.stake, 2 ether);
        (uint256 held, uint256 outstanding, uint256 unallocated) = promo.pool();
        assertEq(held, POOL - 2 ether);
        assertEq(outstanding, 3 ether);
        assertEq(unallocated, POOL - 5 ether);
        (uint256 used,,) = promo.grantsToday();
        assertEq(used, 1);
        assertTrue(promo.nonceUsed(alice, r.nonce));
    }

    function _claimWith(IDegensPromo.Voucher memory v, uint256 vKey, IDegensPromo.FreeBet memory r, bytes memory err)
        internal
    {
        bytes memory vs = _sig(vKey, _voucherDigest(v));
        bytes memory rs = _sig(_keyOf(r.player), _freeBetDigest(r));
        vm.expectRevert(err);
        promo.claimAndBet(v, vs, r, rs);
    }

    function test_aVoucherMustComeFromTheSignerNameThePlayerAndBeUnexpired() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        _claimWith(_voucher(alice), bobKey, r, abi.encodeWithSelector(IDegensPromo.BadVoucher.selector));
        _claimWith(_voucher(bob), signerKey, r, abi.encodeWithSelector(IDegensPromo.BadVoucher.selector));
        IDegensPromo.Voucher memory old = IDegensPromo.Voucher(alice, 5 ether, block.timestamp);
        _claimWith(old, signerKey, r, abi.encodeWithSelector(IDegensPromo.VoucherExpired.selector, block.timestamp));
    }

    function test_aBadlyShapedVoucherSignatureIsABadVoucher() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        IDegensPromo.Voucher memory v = _voucher(alice);
        bytes memory rs = _sig(aliceKey, _freeBetDigest(r));
        vm.expectRevert(IDegensPromo.BadVoucher.selector);
        promo.claimAndBet(v, hex"1234", r, rs);
    }

    function test_oneGrantPerAddressEver() public {
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1));
        IDegensPromo.FreeBet memory again = _request(alice, "Coin Flip", 0, 1, 1);
        _claimWith(_voucher(alice), signerKey, again, abi.encodeWithSelector(IDegensPromo.AlreadyGranted.selector, alice));
    }

    function test_pausedClaimsStopNewGrants() public {
        vm.prank(owner);
        promo.setClaimsPaused(true);
        _claimWith(
            _voucher(alice), signerKey, _request(alice, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.ClaimsArePaused.selector)
        );
    }

    function test_aGrantNeedsFiveUnallocatedLax() public {
        promo = new DegensPromo(owner, address(house), voucherSigner, guardian, 100, MAX_GRANTS);
        gw.mint(address(promo), 9 ether);
        promo.sync();
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1)); // 5 of 9 allocated
        _claimWith(
            _voucher(bob), signerKey, _request(bob, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.PromoRunOut.selector, 4 ether)
        );
    }

    function test_theDailyGrantCapResetsAtMidnight() public {
        promo = new DegensPromo(owner, address(house), voucherSigner, guardian, 1, MAX_GRANTS);
        gw.mint(address(promo), POOL);
        promo.sync();
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1));
        uint256 midnight = (block.timestamp / 1 days + 1) * 1 days;
        _claimWith(
            _voucher(bob), signerKey, _request(bob, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.DailyGrantCapReached.selector, midnight)
        );
        vm.warp(midnight);
        _claimAndBet(_request(bob, "Coin Flip", 0, 1, 1));
        (uint256 used,,) = promo.grantsToday();
        assertEq(used, 1);
    }

    // ================================================================ random grants (5-20 LAX) and the max grants

    function test_theVoucherNamesTheGrantFromFiveToTwentyLax() public {
        uint256 expiresAt = block.timestamp + 7 days;
        vm.expectEmit(address(promo));
        emit IDegensPromo.GrantClaimed(alice, 20 ether, expiresAt);
        _claimAndBet(_request(alice, "Dice", 5000, 5, 1), 20 ether);
        (uint256 credit,,) = promo.creditOf(alice);
        assertEq(credit, 15 ether);
        (, uint256 outstanding, uint256 unallocated) = promo.pool();
        assertEq(outstanding, 15 ether);
        assertEq(unallocated, POOL - 20 ether);
        _claimAndBet(_request(bob, "Dice", 5000, 1, 1), 13 ether);
        (credit,,) = promo.creditOf(bob);
        assertEq(credit, 12 ether);
    }

    function test_aGrantOutsideFiveToTwentyWholeLaxIsRefused() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        _claimWith(_voucher(alice, 4 ether), signerKey, r, abi.encodeWithSelector(IDegensPromo.GrantOutOfRange.selector, 4 ether));
        _claimWith(_voucher(alice, 21 ether), signerKey, r, abi.encodeWithSelector(IDegensPromo.GrantOutOfRange.selector, 21 ether));
        _claimWith(_voucher(alice, 5.5 ether), signerKey, r, abi.encodeWithSelector(IDegensPromo.GrantOutOfRange.selector, 5.5 ether));
        _claimWith(_voucher(alice, 0), signerKey, r, abi.encodeWithSelector(IDegensPromo.GrantOutOfRange.selector, 0));
    }

    function test_theSignatureCoversTheAmount() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        IDegensPromo.Voucher memory v = _voucher(alice, 5 ether);
        bytes memory vs = _sig(signerKey, _voucherDigest(v));
        bytes memory rs = _sig(aliceKey, _freeBetDigest(r));
        v.amount = 20 ether; // the player raises the amount after signing
        vm.expectRevert(IDegensPromo.BadVoucher.selector);
        promo.claimAndBet(v, vs, r, rs);
    }

    function test_aGrantNeedsItsWholeAmountUnallocated() public {
        promo = new DegensPromo(owner, address(house), voucherSigner, guardian, 100, MAX_GRANTS);
        gw.mint(address(promo), 30 ether);
        promo.sync();
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1), 20 ether); // 20 of 30 allocated
        _claimWith(
            _voucher(bob, 11 ether), signerKey, _request(bob, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.PromoRunOut.selector, 10 ether)
        );
        _claimAndBet(_request(bob, "Coin Flip", 0, 1, 1), 10 ether); // exactly what's left
    }

    function test_claimsStopAtTheMaxGrants() public {
        promo = new DegensPromo(owner, address(house), voucherSigner, guardian, 100, 1);
        gw.mint(address(promo), POOL);
        promo.sync();
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1), 7 ether);
        (uint256 total, uint256 max) = promo.grants();
        assertEq(total, 1);
        assertEq(max, 1);
        _claimWith(
            _voucher(bob), signerKey, _request(bob, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.GrantsExhausted.selector, 1)
        );
        vm.prank(owner);
        promo.setMaxGrants(2);
        _claimAndBet(_request(bob, "Coin Flip", 0, 1, 1));
        (total,) = promo.grants();
        assertEq(total, 2);
    }

    function test_onlyTheOwnerSetsTheMaxGrantsWithinItsBounds() public {
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.setMaxGrants(500);
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1));
        _claimAndBet(_request(bob, "Coin Flip", 0, 1, 1));
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.MaxGrantsOutOfRange.selector, 1));
        promo.setMaxGrants(1); // below the 2 already made
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.MaxGrantsOutOfRange.selector, 10_001));
        promo.setMaxGrants(10_001);
        vm.expectEmit(address(promo));
        emit IDegensPromo.MaxGrantsSet(2);
        promo.setMaxGrants(2);
        vm.stopPrank();
        (, uint256 max) = promo.grants();
        assertEq(max, 2);
    }

    // ================================================================ later free bets

    function _expectPlaceRevert(IDegensPromo.FreeBet memory r, bytes memory sig, bytes memory err) internal {
        vm.expectRevert(err);
        promo.placeFreeBet(r, sig);
    }

    function _signed(IDegensPromo.FreeBet memory r) internal view returns (bytes memory) {
        return _sig(_keyOf(r.player), _freeBetDigest(r));
    }

    function test_laterFreeBetsSpendTheRestOfTheCredit() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 2, 1));
        uint256 id = _placeFreeBet(_request(alice, "Royal Slots", 3, 1, 3)); // 1 LAX x 3 rounds
        assertEq(house.getBet(id).rounds, 3);
        assertEq(house.getBet(id).payoutTo, alice);
        (uint256 credit,,) = promo.creditOf(alice);
        assertEq(credit, 0);
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.CreditTooLow.selector, 0));
    }

    function test_anyoneMaySendThePlayersSignedRequest() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Plinko", 0, 1, 1);
        bytes memory sig = _signed(r);
        vm.prank(alice); // "Send it yourself"
        promo.placeFreeBet(r, sig);
    }

    function test_aRequestPastItsDeadlineOrReplayedIsRefused() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 5000, 1, 1);
        bytes memory sig = _signed(r);
        vm.warp(r.deadline + 1);
        _expectPlaceRevert(r, sig, abi.encodeWithSelector(IDegensPromo.RequestExpired.selector, r.deadline));
        vm.warp(r.deadline); // the deadline itself is still good
        promo.placeFreeBet(r, sig);
        _expectPlaceRevert(r, sig, abi.encodeWithSelector(IDegensPromo.NonceUsed.selector, r.nonce));
    }

    function test_onlyThePlayersOwnUnalteredSignatureCounts() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 5000, 1, 1);
        _expectPlaceRevert(r, _sig(bobKey, _freeBetDigest(r)), abi.encodeWithSelector(IDegensPromo.BadRequestSignature.selector));
        bytes memory sig = _signed(r);
        r.stakeLAX = 2; // changed after signing
        _expectPlaceRevert(r, sig, abi.encodeWithSelector(IDegensPromo.BadRequestSignature.selector));
        r.stakeLAX = 1;
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(aliceKey, _freeBetDigest(r));
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory malleated = abi.encodePacked(rr, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        _expectPlaceRevert(r, malleated, abi.encodeWithSelector(IDegensPromo.BadRequestSignature.selector));
        _expectPlaceRevert(r, hex"00", abi.encodeWithSelector(IDegensPromo.BadRequestSignature.selector));
        promo.placeFreeBet(r, abi.encodePacked(rr, s, v - 27)); // v as 0/1 is accepted
    }

    function test_theGameIsNamedAndTheStakeIsOneToFiveWholeLax() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Mines", 0, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.UnknownGameName.selector, "Mines"));
        r = _request(alice, "Coin Flip", 0, 0, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.FreeStakeOutOfRange.selector, 0));
        r = _request(alice, "Coin Flip", 0, 6, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.FreeStakeOutOfRange.selector, 6));
    }

    function test_theValueCapAllowsDiceFrom29PercentAndCrashTo341() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Dice", 2850, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.OverValueCap.selector, 7049));
        r = _request(alice, "Crash", 342, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.OverValueCap.selector, 7005));
        _placeFreeBet(_request(alice, "Dice", 2900, 1, 1));
        _placeFreeBet(_request(alice, "Crash", 341, 1, 1));
        (uint256 v, bool ok) = promo.freeBetValue(PLINKO, 0);
        assertEq(v, 1547);
        assertTrue(ok);
    }

    function test_aFreeBetNeedsAGrantAndUnexpiredCredit() public {
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.NoCredit.selector, alice));
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        (, uint256 expiresAt,) = promo.creditOf(alice);
        vm.warp(expiresAt);
        r = _request(alice, "Coin Flip", 0, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensPromo.CreditExpired.selector, expiresAt));
        (uint256 credit,, bool granted) = promo.creditOf(alice);
        assertEq(credit, 0, "expired credit reads as none");
        assertTrue(granted);
    }

    function test_houseErrorsBubbleUpUnchanged() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        IDegensPromo.FreeBet memory r = _request(alice, "Coin Flip", 0, 1, 0);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensHouse.BadRounds.selector, 0));
        r = _request(alice, "Dice", 4000, 1, 1);
        r.choice = 4001;
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensHouse.BadChoice.selector, DICE, uint32(4001)));
        vm.prank(owner);
        house.setNewBetsPaused(true);
        r = _request(alice, "Coin Flip", 0, 1, 1);
        _expectPlaceRevert(r, _signed(r), abi.encodeWithSelector(IDegensHouse.NewBetsArePaused.selector));
    }

    function test_pausedClaimsLeaveGrantedCreditUsable() public {
        _claimAndBet(_request(alice, "Coin Flip", 1, 1, 1));
        vm.prank(owner);
        promo.setClaimsPaused(true);
        _placeFreeBet(_request(alice, "Coin Flip", 0, 1, 1));
    }

    // ================================================================ refunds of free bets

    function _openFreeBet(uint256 stakeLAX) internal returns (uint256 id, uint256 refundableAt) {
        id = _claimAndBet(_request(alice, "Dice", 5000, stakeLAX, 1));
        refundableAt = _roundTime(house.getBet(id).targetRound) + 72 hours;
    }

    function test_aRefundedFreeBetGivesTheCreditBackOnce() public {
        (uint256 id, uint256 refundableAt) = _openFreeBet(2);
        vm.warp(refundableAt);
        vm.expectEmit(address(promo));
        emit IDegensPromo.CreditRestored(id, alice, 2 ether, false);
        vm.prank(settler);
        promo.refundFreeBet(id);

        assertEq(uint8(house.getBet(id).status), uint8(IDegensHouse.BetStatus.Refunded));
        (uint256 credit,,) = promo.creditOf(alice);
        assertEq(credit, 5 ether);
        assertTrue(promo.creditRestored(id));
        (uint256 held, uint256 outstanding,) = promo.pool();
        assertEq(held, POOL);
        assertEq(outstanding, 5 ether);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.AlreadyRestored.selector, id));
        promo.refundFreeBet(id);
    }

    function test_aFreeBetRefundWaitsForTheHouses72Hours() public {
        (uint256 id, uint256 refundableAt) = _openFreeBet(1);
        vm.warp(refundableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.NotRefundableYet.selector, id, refundableAt));
        promo.refundFreeBet(id);
    }

    function test_onlyUnsettledFreeBetsHaveAStakeToRestore() public {
        uint256 own = _bet(bob, FLIP, 0, 1 ether, 1);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.NotAFreeBet.selector, own));
        promo.refundFreeBet(own);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.NotAFreeBet.selector, 77));
        promo.refundFreeBet(77);
        (uint256 id, uint256 refundableAt) = _openFreeBet(1);
        _settleBet(id);
        vm.warp(refundableAt);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BetNotOpen.selector, id));
        promo.refundFreeBet(id);
    }

    function test_creditThatHasExpiredGoesBackToThePool() public {
        (uint256 id,) = _openFreeBet(2);
        (, uint256 expiresAt,) = promo.creditOf(alice);
        vm.warp(expiresAt);
        vm.expectEmit(address(promo));
        emit IDegensPromo.CreditRestored(id, alice, 2 ether, true);
        promo.refundFreeBet(id);
        (uint256 credit,,) = promo.creditOf(alice);
        assertEq(credit, 0);
        (uint256 held,, uint256 unallocated) = promo.pool();
        assertEq(held, POOL);
        // README: the pool over-counts by credit that expired earlier today, until 00:00 UTC.
        assertEq(unallocated, POOL - 3 ether, "the unspent 3 LAX still counted today");
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        (,, unallocated) = promo.pool();
        assertEq(unallocated, POOL, "the stake and the unspent 3 LAX are back in the pool");
    }

    function test_aBetRefundedAtTheHouseByAnyoneStillRestoresAndCountsRight() public {
        (uint256 id, uint256 refundableAt) = _openFreeBet(2);
        vm.warp(refundableAt);
        vm.prank(bob);
        house.refund(id); // the LAX lands in the promo uncounted
        promo.refundFreeBet(id);
        (uint256 held, uint256 outstanding,) = promo.pool();
        assertEq(held, POOL);
        assertEq(outstanding, 5 ether);
    }

    function test_aRefundTheGatewayDeferredIsCollectedFromTheHouse() public {
        (uint256 id, uint256 refundableAt) = _openFreeBet(2);
        gw.setFrozen(address(promo), true);
        vm.warp(refundableAt);
        house.refund(id); // refused: credited to the promo at the house
        assertEq(house.claimable(address(promo)), 2 ether);
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.ClaimSendFailed.selector, address(promo)));
        promo.refundFreeBet(id); // still frozen: nothing restored yet
        gw.setFrozen(address(promo), false);
        promo.refundFreeBet(id);
        assertEq(house.claimable(address(promo)), 0);
        (uint256 held,,) = promo.pool();
        assertEq(held, POOL);
        (uint256 credit,,) = promo.creditOf(alice);
        assertEq(credit, 5 ether);
    }

    // ================================================================ owner and guardian

    function test_ownerCallsRejectEveryoneElse() public {
        vm.startPrank(guardian);
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.setSigner(guardian);
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.setClaimsPaused(false); // the guardian can never unpause
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.setDailyGrantCap(5);
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.announceWithdrawal(guardian, 1);
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.executeWithdrawal();
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.cancelWithdrawal();
        vm.expectRevert(IDegensPromo.NotOwner.selector);
        promo.setGuardian(guardian);
        vm.stopPrank();
    }

    function test_aNewSignerVoidsTheOldSignersUnusedVouchers() public {
        uint256 nextKey = uint256(keccak256("next voucher signer"));
        vm.expectEmit(address(promo));
        emit IDegensPromo.SignerSet(vm.addr(nextKey));
        vm.prank(owner);
        promo.setSigner(vm.addr(nextKey));
        _claimWith(_voucher(alice), signerKey, _request(alice, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensPromo.BadVoucher.selector));
        signerKey = nextKey;
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1));
    }

    function test_theDailyGrantCapIsOneToAThousand() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.CapOutOfRange.selector, 0));
        promo.setDailyGrantCap(0);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.CapOutOfRange.selector, 1001));
        promo.setDailyGrantCap(1001);
        vm.expectEmit(address(promo));
        emit IDegensPromo.DailyGrantCapSet(1000);
        promo.setDailyGrantCap(1000);
        vm.stopPrank();
        (, uint256 cap,) = promo.grantsToday();
        assertEq(cap, 1000);
    }

    function test_aWithdrawalWaits48HoursAndTakesOnlyUnallocatedLax() public {
        _claimAndBet(_request(alice, "Coin Flip", 0, 1, 1)); // 4 LAX of credit outstanding, 1 LAX staked
        address vault = makeAddr("vault");
        (,, uint256 unallocated) = promo.pool();
        assertEq(unallocated, POOL - 5 ether);

        vm.startPrank(owner);
        vm.expectEmit(address(promo));
        emit IDegensPromo.WithdrawalAnnounced(vault, POOL - 4 ether, block.timestamp + 48 hours);
        promo.announceWithdrawal(vault, POOL - 4 ether); // more than is unallocated
        vm.expectRevert(IDegensPromo.WithdrawalPending.selector);
        promo.announceWithdrawal(vault, 1);
        (,, uint256 at) = promo.pendingWithdrawal();
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.WithdrawalNotReady.selector, at));
        promo.executeWithdrawal();
        vm.warp(at);
        vm.expectRevert(abi.encodeWithSelector(IDegensPromo.WithdrawalAboveUnallocated.selector, POOL - 5 ether));
        promo.executeWithdrawal(); // granted credit can never be taken back
        vm.expectEmit(address(promo));
        emit IDegensPromo.WithdrawalCancelled(vault, POOL - 4 ether);
        promo.cancelWithdrawal();
        vm.expectRevert(IDegensPromo.NoWithdrawalPending.selector);
        promo.cancelWithdrawal();

        promo.announceWithdrawal(vault, POOL - 5 ether);
        vm.warp(block.timestamp + 48 hours);
        vm.expectEmit(address(promo));
        emit IDegensPromo.WithdrawalExecuted(vault, POOL - 5 ether);
        promo.executeWithdrawal();
        vm.expectRevert(IDegensPromo.NoWithdrawalPending.selector);
        promo.executeWithdrawal();
        vm.stopPrank();

        assertEq(gw.balanceOf(vault), POOL - 5 ether);
        (uint256 held, uint256 outstanding, uint256 left) = promo.pool();
        assertEq(held, 4 ether);
        assertEq(outstanding, 4 ether);
        assertEq(left, 0);
    }

    function test_aWithdrawalLaxRefusesReverts() public {
        address vault = makeAddr("vault");
        vm.prank(owner);
        promo.announceWithdrawal(vault, 1 ether);
        gw.setFrozen(vault, true);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(owner);
        vm.expectRevert(IDegensPromo.WithdrawalSendFailed.selector);
        promo.executeWithdrawal();
    }

    function test_theGuardianCanOnlyPauseClaims() public {
        vm.prank(bob);
        vm.expectRevert(IDegensPromo.NotGuardian.selector);
        promo.guardianPause();
        vm.expectEmit(address(promo));
        emit IDegensPromo.ClaimsPauseSet(true);
        vm.prank(guardian);
        promo.guardianPause();
        assertTrue(promo.claimsPaused());
        (uint256 held,,) = promo.pool();
        assertEq(held, POOL, "no LAX moved");

        address next = makeAddr("next guardian");
        vm.expectEmit(address(promo));
        emit IDegensPromo.GuardianSet(next);
        vm.prank(owner);
        promo.setGuardian(next);
        vm.prank(guardian);
        vm.expectRevert(IDegensPromo.NotGuardian.selector);
        promo.guardianPause();
        vm.prank(owner);
        promo.setGuardian(address(0));
        vm.prank(address(0));
        vm.expectRevert(IDegensPromo.NotGuardian.selector);
        promo.guardianPause();
    }

    function test_theGrantAndTheFirstBetStandOrFallTogether() public {
        vm.prank(owner);
        house.setNewBetsPaused(true);
        _claimWith(
            _voucher(alice), signerKey, _request(alice, "Coin Flip", 0, 1, 1), abi.encodeWithSelector(IDegensHouse.NewBetsArePaused.selector)
        );
        (,, bool granted) = promo.creditOf(alice);
        assertFalse(granted, "nobody can start a player's expiry early");
    }
}

/// Only `asset()` matters to the promo's constructor.
contract MockHouseAsset {
    address public immutable asset;

    constructor(address a) {
        asset = a;
    }
}
