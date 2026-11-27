// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {HouseFixture} from "../utils/HouseFixture.sol";

/// SPEC 3.7 "Table parity": all 5,091 tables, normal and winnings-only, against vectors from check_tables.py
/// (tools/gen_vectors.py). The free-bet columns are checked by the promo's parity test.
contract TablesParityTest is HouseFixture {
    function _litho() internal pure override returns (bool) {
        return false;
    }

    function _u32(bytes memory b, uint256 off) internal pure returns (uint256 v) {
        assembly {
            v := shr(224, mload(add(add(b, 32), off)))
        }
    }

    function _checkGame(uint8 game, string memory key, uint256 expectTables) internal view {
        bytes memory b = vm.parseJsonBytes(vm.readFile("test/vectors/tables.json"), string.concat(".", key, ".packed"));
        uint256 off;
        uint256 n;
        while (off < b.length) {
            uint32 choice = uint32(_u32(b, off));
            uint256 entries = uint8(b[off + 4]);
            off += 5;
            (uint256[] memory w, uint256[] memory m) = house.outcomeTable(game, choice, false);
            (uint256[] memory w2, uint256[] memory mwo) = house.outcomeTable(game, choice, true);
            assertEq(w.length, entries, "entry count");
            uint256 sumW;
            uint256 sumWM;
            for (uint256 k = 0; k < entries; k++) {
                assertEq(w[k], _u32(b, off), "weight");
                assertEq(w2[k], w[k], "winnings-only keeps the weights");
                assertEq(m[k], _u32(b, off + 4), "multiplier");
                assertEq(mwo[k], _u32(b, off + 8), "winnings-only multiplier");
                sumW += w[k];
                sumWM += w[k] * m[k];
                off += 12;
            }
            assertLe(100 * sumWM, 99 * sumW * 10_000, "return <= 99%");
            off += 5; // free-bet allowed + value: PromoParity.t.sol
            n++;
        }
        assertEq(n, expectTables, "table count");
    }

    function test_flipTablesMatchCheckTables() public view {
        _checkGame(FLIP, "flip", 2);
    }

    function test_diceTablesMatchCheckTables() public view {
        _checkGame(DICE, "dice", 181);
    }

    function test_rouletteTablesMatchCheckTables() public view {
        _checkGame(ROULETTE, "roulette", 4);
    }

    function test_plinkoTableMatchesCheckTables() public view {
        _checkGame(PLINKO, "plinko", 1);
    }

    function test_slotsTablesMatchCheckTables() public view {
        _checkGame(SLOTS, "slots", 3);
    }

    function test_crashTablesMatchCheckTables() public view {
        _checkGame(CRASH, "crash", 4900);
    }
}
