// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensPromo} from "../../src/interfaces/IDegensPromo.sol";
import {DegensPromo} from "../../src/DegensPromo.sol";
import {HouseFixture} from "./HouseFixture.sol";

/// The promo on top of a real LAX house and the mock gateway (SPEC 3.4). Chain id 9005, as on mainnet.
/// Signatures are made over digests from vm.eip712HashTypedData, which hashes the same JSON a wallet's
/// eth_signTypedData_v4 receives, so the contract's EIP-712 code is checked against an independent implementation.
abstract contract PromoFixture is HouseFixture {
    DegensPromo internal promo;
    uint256 internal signerKey = uint256(keccak256("voucher signer"));
    address internal voucherSigner;
    uint256 internal aliceKey = uint256(keccak256(abi.encodePacked("alice")));
    uint256 internal bobKey = uint256(keccak256(abi.encodePacked("bob")));
    uint256 internal constant POOL = 500 ether;

    function _litho() internal pure override returns (bool) {
        return false;
    }

    function setUp() public virtual override {
        vm.chainId(9005);
        super.setUp();
        assertEq(vm.addr(aliceKey), alice);
        assertEq(vm.addr(bobKey), bob);
        voucherSigner = vm.addr(signerKey);
        promo = new DegensPromo(owner, address(house), voucherSigner, guardian, 100);
        gw.mint(address(promo), POOL);
        promo.sync();
    }

    // ------------------------------------------------------------ EIP-712, as a wallet sees it

    function _domainJson() internal view returns (string memory) {
        return string.concat(
            '"domain":{"name":"Degens Casino Free Bets","version":"1","chainId":',
            vm.toString(block.chainid),
            ',"verifyingContract":"',
            vm.toString(address(promo)),
            '"}'
        );
    }

    string internal constant DOMAIN_TYPE =
        '"EIP712Domain":[{"name":"name","type":"string"},{"name":"version","type":"string"},{"name":"chainId","type":"uint256"},{"name":"verifyingContract","type":"address"}]';

    function _freeBetDigest(IDegensPromo.FreeBet memory r) internal view returns (bytes32) {
        string memory json = string.concat(
            '{"types":{',
            DOMAIN_TYPE,
            ',"FreeBet":[{"name":"player","type":"address"},{"name":"game","type":"string"},{"name":"choice","type":"uint32"},{"name":"stakeLAX","type":"uint256"},{"name":"rounds","type":"uint8"},{"name":"nonce","type":"uint256"},{"name":"deadline","type":"uint256"}]},',
            '"primaryType":"FreeBet",',
            _domainJson(),
            ',"message":{"player":"',
            vm.toString(r.player),
            string.concat(
                '","game":"',
                r.game,
                '","choice":',
                vm.toString(uint256(r.choice)),
                ',"stakeLAX":',
                vm.toString(r.stakeLAX),
                ',"rounds":',
                vm.toString(uint256(r.rounds)),
                ',"nonce":',
                vm.toString(r.nonce),
                ',"deadline":',
                vm.toString(r.deadline),
                "}}"
            )
        );
        return vm.eip712HashTypedData(json);
    }

    function _voucherDigest(IDegensPromo.Voucher memory v) internal view returns (bytes32) {
        string memory json = string.concat(
            '{"types":{',
            DOMAIN_TYPE,
            ',"Voucher":[{"name":"player","type":"address"},{"name":"expiresAt","type":"uint256"}]},',
            '"primaryType":"Voucher",',
            _domainJson(),
            ',"message":{"player":"',
            vm.toString(v.player),
            '","expiresAt":',
            vm.toString(v.expiresAt),
            "}}"
        );
        return vm.eip712HashTypedData(json);
    }

    function _sig(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    // ------------------------------------------------------------ requests

    uint256 internal nonceSeq = 1;

    function _request(address player, string memory game, uint32 choice, uint256 stakeLAX, uint8 rounds)
        internal
        returns (IDegensPromo.FreeBet memory r)
    {
        r = IDegensPromo.FreeBet(player, game, choice, stakeLAX, rounds, nonceSeq++, block.timestamp + 10 minutes);
    }

    function _voucher(address player) internal view returns (IDegensPromo.Voucher memory) {
        return IDegensPromo.Voucher(player, block.timestamp + 24 hours);
    }

    function _keyOf(address player) internal view returns (uint256) {
        if (player == alice) return aliceKey;
        if (player == bob) return bobKey;
        revert("no key");
    }

    /// The first free bet: a voucher from the endpoint's key plus the player's signed request, sent by the relayer.
    function _claimAndBet(IDegensPromo.FreeBet memory r) internal returns (uint256) {
        IDegensPromo.Voucher memory v = _voucher(r.player);
        bytes memory vs = _sig(signerKey, _voucherDigest(v));
        bytes memory rs = _sig(_keyOf(r.player), _freeBetDigest(r));
        vm.prank(settler);
        return promo.claimAndBet(v, vs, r, rs);
    }

    function _placeFreeBet(IDegensPromo.FreeBet memory r) internal returns (uint256) {
        bytes memory rs = _sig(_keyOf(r.player), _freeBetDigest(r));
        vm.prank(settler);
        return promo.placeFreeBet(r, rs);
    }
}
