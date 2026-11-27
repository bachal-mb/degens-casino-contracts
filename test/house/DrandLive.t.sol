// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {IDrandBeacon} from "../../src/vendor/anyrand/contracts/interfaces/IDrandBeacon.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// SPEC 3.7 "drand": live evmnet rounds (tools/fetch_drand_vectors.py, two relays agreeing) settle real bets in a
/// house deployed with the evmnet key, word pairs swapped (ticket 08, rule 2). The unmodified anyrand DrandBeacon is
/// the reference verifier. Negative controls: the next round's signature, a flipped bit, a valid curve point that
/// isn't the signature, and a starved pairing precompile.
contract DrandLiveTest is HouseFixture {
    uint256 internal constant P = 21888242871839275222246405745257275088696311157297823662689037894645226208583;

    string internal beaconJson;
    uint256[4] internal evmnetKey;
    uint64[] internal rounds;
    IDrandBeacon internal reference_;

    function _litho() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        beaconJson = vm.readFile("test/vectors/drand_evmnet.json");
        bytes32[] memory pk = vm.parseJsonBytes32Array(beaconJson, ".publicKeySwapped");
        for (uint256 i = 0; i < 4; i++) {
            evmnetKey[i] = uint256(pk[i]);
        }
        for (uint256 i = 0; vm.keyExistsJson(beaconJson, string.concat(".rounds[", vm.toString(i), "]")); i++) {
            rounds.push(uint64(vm.parseJsonUint(beaconJson, string.concat(".rounds[", vm.toString(i), "].round"))));
        }
        house = _deploy(evmnetKey, _bounds(), _launch());
        _fundHouse(_bankroll());
        reference_ = IDrandBeacon(
            vm.deployCode(
                "src/vendor/anyrand/contracts/beacon/DrandBeacon.sol:DrandBeacon",
                abi.encode(evmnetKey, uint256(1727521075), uint256(3))
            )
        );
    }

    function _sig(uint256 i) internal view returns (uint256[2] memory s) {
        string memory at = string.concat(".rounds[", vm.toString(i), "]");
        s[0] = uint256(vm.parseJsonBytes32(beaconJson, string.concat(at, ".sig0")));
        s[1] = uint256(vm.parseJsonBytes32(beaconJson, string.concat(at, ".sig1")));
    }

    /// A bet whose target is `round`: placed in the 3 s window 10 rounds earlier.
    function _betOn(uint64 round) internal returns (uint256 id) {
        vm.warp(_roundTime(round - 10));
        id = _bet(alice, FLIP, 0, _minStake(), 1);
        assertEq(house.getBet(id).targetRound, round);
        vm.warp(_roundTime(round));
    }

    function _houseAccepts(uint64 round, uint256[2] memory sig, uint256 id) internal returns (bool ok, bytes4 err) {
        uint256 snap = vm.snapshotState();
        bytes memory ret;
        (ok, ret) = address(house).call(abi.encodeCall(IDegensHouse.settle, (round, sig, _ids(id))));
        if (!ok && ret.length >= 4) err = bytes4(ret);
        vm.revertToState(snap);
    }

    function _referenceAccepts(uint64 round, uint256[2] memory sig) internal view returns (bool ok) {
        (ok,) = address(reference_).staticcall(abi.encodeCall(IDrandBeacon.verifyBeaconRound, (round, sig)));
    }

    function test_atLeastTwentyLiveRoundsIncludingTheDevnetPair() public view {
        assertGe(rounds.length, 20);
        bool a;
        bool b;
        for (uint256 i = 0; i < rounds.length; i++) {
            a = a || rounds[i] == 22_674_875;
            b = b || rounds[i] == 22_678_160;
        }
        assertTrue(a && b);
    }

    function test_theAsServedKeyOrderIsRejected() public {
        uint256[4] memory served = [evmnetKey[1], evmnetKey[0], evmnetKey[3], evmnetKey[2]];
        vm.expectRevert();
        _deploy(served, _bounds(), _launch());
    }

    function test_everyLiveRoundSettlesABet() public {
        for (uint256 i = 0; i < rounds.length; i++) {
            uint256 id = _betOn(rounds[i]);
            uint256[2] memory sig = _sig(i);
            assertTrue(_referenceAccepts(rounds[i], sig), "anyrand accepts the live round");
            house.settle(rounds[i], sig, _ids(id));
            assertEq(uint8(house.getBet(id).status), uint8(IDegensHouse.BetStatus.Settled));
        }
    }

    function test_negativeControlsAreInvalidBeaconsForBothVerifiers() public {
        for (uint256 i = 0; i < rounds.length; i++) {
            uint64 round = rounds[i];
            uint256 id = _betOn(round);
            uint256[2] memory good = _sig(i);
            uint256[2][4] memory bad;
            bad[0] = _sig((i + 1) % rounds.length); // another round's signature
            if (round == 22_700_000) bad[0] = _sig(i + 1); // ... including the very next round
            bad[1] = [good[0] ^ 1, good[1]]; // a flipped bit
            bad[2] = [good[0], good[1] ^ (1 << 200)];
            bad[3] = [good[0], P - good[1]]; // the negated point: on the curve, but not the signature
            for (uint256 k = 0; k < 4; k++) {
                (bool ok, bytes4 err) = _houseAccepts(round, bad[k], id);
                assertFalse(ok, "the house rejects it");
                assertEq(err, IDegensHouse.InvalidBeacon.selector, "as InvalidBeacon");
                assertFalse(_referenceAccepts(round, bad[k]), "anyrand rejects it too");
            }
            (bool okGood,) = _houseAccepts(round, good, id);
            assertTrue(okGood);
        }
    }

    function test_theNextRoundsSignatureIsRejected() public {
        // 22,700,000 and 22,700,001 are consecutive in the vectors.
        uint256 i;
        while (rounds[i] != 22_700_000) i++;
        assertEq(rounds[i + 1], 22_700_001);
        uint256 id = _betOn(rounds[i]);
        (bool ok, bytes4 err) = _houseAccepts(rounds[i], _sig(i + 1), id);
        assertFalse(ok);
        assertEq(err, IDegensHouse.InvalidBeacon.selector);
    }

    /// Ticket 08, rule 3: starved of gas, the pairing precompile fails, and that must revert the settle, never
    /// read as an invalid signature. Every gas limit gives success or a non-InvalidBeacon revert.
    function test_aStarvedPrecompileNeverReadsAsAnInvalidSignature() public {
        uint64 round = rounds[0];
        uint256 id = _betOn(round);
        uint256[2] memory sig = _sig(0);
        bytes memory data = abi.encodeCall(IDegensHouse.settle, (round, sig, _ids(id)));
        uint256 starved;
        uint256 succeeded;
        for (uint256 g = 60_000; g <= 700_000; g += 2_000) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes memory ret) = address(house).call{gas: g}(data);
            vm.revertToState(snap);
            if (ok) {
                succeeded++;
                continue;
            }
            if (ret.length >= 4) assertTrue(bytes4(ret) != IDegensHouse.InvalidBeacon.selector, "starved != invalid");
            if (ret.length == 36 && bytes4(ret) == bytes4(keccak256("Panic(uint256)"))) {
                uint256 code;
                assembly {
                    code := mload(add(ret, 36))
                }
                if (code == 1) starved++; // assert(callSuccess) tripped
            }
        }
        assertGt(starved, 0, "the starved-pairing path was reached");
        assertGt(succeeded, 0, "enough gas settles");
    }
}
