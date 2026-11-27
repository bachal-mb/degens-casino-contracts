// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {PromoFixture} from "../utils/PromoFixture.sol";

/// SPEC 3.7 "Table parity", the value cap: freeBetValue for all 5,091 tables against check_tables.py's integer rule
/// (tools/gen_vectors.py, the last two fields of each packed table).
contract PromoParityTest is PromoFixture {
    function _u32(bytes memory b, uint256 off) internal pure returns (uint256 v) {
        assembly {
            v := shr(224, mload(add(add(b, 32), off)))
        }
    }

    function _checkGame(uint8 game, string memory key) internal view returns (uint256 allowed) {
        bytes memory b = vm.parseJsonBytes(vm.readFile("test/vectors/tables.json"), string.concat(".", key, ".packed"));
        uint256 off;
        while (off < b.length) {
            uint32 choice = uint32(_u32(b, off));
            off += 5 + 12 * uint256(uint8(b[off + 4]));
            bool expectAllowed = b[off] != 0;
            uint256 expectBps = _u32(b, off + 1);
            off += 5;
            (uint256 bps, bool ok) = promo.freeBetValue(game, choice);
            assertEq(bps, expectBps, "value in bp");
            assertEq(ok, expectAllowed, "within the 0.7 cap");
            if (ok) allowed++;
        }
    }

    function test_freeBetValuesMatchCheckTables() public view {
        assertEq(_checkGame(FLIP, "flip"), 2);
        assertEq(_checkGame(DICE, "dice"), 133); // 2,900-9,500 bp in steps of 50
        assertEq(_checkGame(ROULETTE, "roulette"), 4);
        assertEq(_checkGame(PLINKO, "plinko"), 1);
        assertEq(_checkGame(SLOTS, "slots"), 3);
        assertEq(_checkGame(CRASH, "crash"), 241); // 1.01x-3.41x
    }
}
