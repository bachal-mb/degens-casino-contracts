// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// SPEC 3.7 "Table parity", the draw and maxStake: bets settled with live drand rounds must get the entries and
/// payouts tools/gen_vectors.py computed (check_tables.py's tables, an independent keccak), and maxStake must equal
/// a binary search. The house here has wide test-only bounds so every vector bet fits and the daily cap never trips.
contract DrawsParityTest is HouseFixture {
    uint256[4] internal evmnetKey;

    function _litho() internal pure override returns (bool) {
        return true;
    }

    function _wideBounds() internal pure returns (uint256[8] memory) {
        return [uint256(10), 100, 1, 1e26, 1, 1e18, 1, 1e30];
    }

    function _wideHouse(uint256 held) internal returns (DegensHouse h) {
        h = _deploy(evmnetKey, _wideBounds(), [uint256(100), 1e26, 1, 1e30]);
        house = h;
        _fundHouse(held);
    }

    function setUp() public override {
        super.setUp();
        string memory beacon = vm.readFile("test/vectors/drand_evmnet.json");
        bytes32[] memory pk = vm.parseJsonBytes32Array(beacon, ".publicKeySwapped");
        for (uint256 i = 0; i < 4; i++) {
            evmnetKey[i] = uint256(pk[i]);
        }
        vm.deal(alice, 1e30);
    }

    function _signatureOf(string memory beacon, uint64 round) internal pure returns (uint256[2] memory s) {
        for (uint256 i = 0;; i++) {
            string memory at = string.concat(".rounds[", vm.toString(i), "]");
            if (vm.parseJsonUint(beacon, string.concat(at, ".round")) == round) {
                s[0] = uint256(vm.parseJsonBytes32(beacon, string.concat(at, ".sig0")));
                s[1] = uint256(vm.parseJsonBytes32(beacon, string.concat(at, ".sig1")));
                return s;
            }
        }
    }

    function test_liveRoundBetsGetTheEntriesAndPayoutsOfTheVectors() public {
        _wideHouse(1e29);
        string memory drawsJson = vm.readFile("test/vectors/draws.json");
        string memory beacon = vm.readFile("test/vectors/drand_evmnet.json");
        uint256 checked;
        for (uint256 i = 0; vm.keyExistsJson(drawsJson, string.concat(".rounds[", vm.toString(i), "]")); i++) {
            checked += _checkRound(drawsJson, beacon, string.concat(".rounds[", vm.toString(i), "]"));
        }
        assertEq(checked, 144);
    }

    function _checkRound(string memory drawsJson, string memory beacon, string memory at) internal returns (uint256 n) {
        uint64 round = uint64(vm.parseJsonUint(drawsJson, string.concat(at, ".round")));
        vm.warp(_roundTime(round - 10));
        while (vm.keyExistsJson(drawsJson, string.concat(at, ".bets[", vm.toString(n), "]"))) n++;
        uint256[] memory ids = new uint256[](n);
        for (uint256 j = 0; j < n; j++) {
            ids[j] = _placeVectorBet(drawsJson, string.concat(at, ".bets[", vm.toString(j), "]"));
        }
        vm.warp(_roundTime(round));
        house.settle(round, _signatureOf(beacon, round), ids);
        for (uint256 j = 0; j < n; j++) {
            string memory b = string.concat(at, ".bets[", vm.toString(j), "]");
            IDegensHouse.Bet memory got = house.getBet(ids[j]);
            assertEq(got.entries, vm.parseJsonBytes(drawsJson, string.concat(b, ".entries")), "entries");
            assertEq(got.payout, vm.parseJsonUint(drawsJson, string.concat(b, ".payout")), "payout");
        }
    }

    function _placeVectorBet(string memory drawsJson, string memory b) internal returns (uint256 id) {
        id = _betFor(
            alice,
            uint8(vm.parseJsonUint(drawsJson, string.concat(b, ".game"))),
            uint32(vm.parseJsonUint(drawsJson, string.concat(b, ".choice"))),
            vm.parseJsonUint(drawsJson, string.concat(b, ".stake")),
            uint8(vm.parseJsonUint(drawsJson, string.concat(b, ".rounds"))),
            alice,
            vm.parseJsonBool(drawsJson, string.concat(b, ".winningsOnly"))
        );
        assertEq(id, vm.parseJsonUint(drawsJson, string.concat(b, ".betId")), "bet ids line up");
    }

    struct MaxStakeCase {
        uint8 game;
        uint32 choice;
        uint8 rounds;
        bool winningsOnly;
        uint256 maxPayoutNow;
        uint256 expected;
    }

    function test_maxStakeMatchesABinarySearch() public {
        string memory drawsJson = vm.readFile("test/vectors/draws.json");
        MaxStakeCase[] memory cases = abi.decode(vm.parseJsonBytes(drawsJson, ".maxStake"), (MaxStakeCase[]));
        uint256[5] memory mpns = [uint256(10 ether), 200 ether, 1000 ether, 123_456_789_012_345_678_901, 7];
        for (uint256 k = 0; k < mpns.length; k++) {
            _wideHouse(mpns[k] * 100); // 1% of the bankroll is exactly the max payout now
            (,,,, uint256 now_,) = house.bankroll();
            assertEq(now_, mpns[k]);
            for (uint256 c = 0; c < cases.length; c++) {
                MaxStakeCase memory x = cases[c];
                if (x.maxPayoutNow != mpns[k]) continue;
                assertEq(house.maxStake(x.game, x.choice, x.rounds, x.winningsOnly), x.expected, "maxStake");
            }
        }
        assertGt(cases.length, 500);
    }
}
