// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {HouseFixture} from "../utils/HouseFixture.sol";

/// README "Tables": each game's table from (game, choice), with literal values worked from the README.
/// Every one of the 5,091 tables is also checked against check_tables.py in TablesParity.t.sol.
contract TablesTest is HouseFixture {
    function _litho() internal pure override returns (bool) {
        return false;
    }

    function _assertTable(uint8 game, uint32 choice, bool wo, uint256[] memory ew, uint256[] memory em) internal view {
        (uint256[] memory w, uint256[] memory m) = house.outcomeTable(game, choice, wo);
        assertEq(w, ew, "weights");
        assertEq(m, em, "multipliers");
    }

    function _a(uint256 x, uint256 y) internal pure returns (uint256[] memory a) {
        a = new uint256[](2);
        (a[0], a[1]) = (x, y);
    }

    function test_coinFlipPaysTheChosenSide() public view {
        _assertTable(FLIP, 0, false, _a(1, 1), _a(19800, 0));
        _assertTable(FLIP, 1, false, _a(1, 1), _a(0, 19800));
    }

    function test_diceWinChanceIsTheFirstEntry() public view {
        _assertTable(DICE, 4950, false, _a(4950, 5050), _a(20000, 0));
        _assertTable(DICE, 500, false, _a(500, 9500), _a(198000, 0));
        _assertTable(DICE, 9500, false, _a(9500, 500), _a(10421, 0)); // 99,000,000 / 9,500 = 10,421.05
    }

    function test_rouletteEvenMoney() public view {
        for (uint32 c = 0; c < 4; c++) {
            _assertTable(ROULETTE, c, false, _a(18, 19), _a(20000, 0));
        }
    }

    function test_plinkoBinomialBins() public view {
        uint256[] memory w = new uint256[](11);
        uint256[] memory m = new uint256[](11);
        uint256[11] memory cw = [uint256(1), 10, 45, 120, 210, 252, 210, 120, 45, 10, 1];
        uint256[11] memory cm = [uint256(80000), 35000, 16500, 11500, 9200, 4600, 9200, 11500, 16500, 35000, 80000];
        for (uint256 k = 0; k < 11; k++) {
            (w[k], m[k]) = (cw[k], cm[k]);
        }
        _assertTable(PLINKO, 0, false, w, m);
    }

    function test_slotsOneLine() public view {
        uint256[] memory w = new uint256[](3);
        uint256[] memory m = new uint256[](3);
        (w[0], w[1], w[2]) = (6, 90, 120);
        (m[0], m[1], m[2]) = (260000, 6000, 0);
        _assertTable(SLOTS, 1, false, w, m);
    }

    function test_slotsTwoLinesAreOrderedTuplesWithTheMeanMultiplier() public view {
        // (triple,triple) (triple,pair) (triple,none) (pair,triple) ... line 1 first.
        uint256[9] memory cw = [uint256(36), 540, 720, 540, 8100, 10800, 720, 10800, 14400];
        uint256[9] memory cm = [uint256(260000), 133000, 130000, 133000, 6000, 3000, 130000, 3000, 0];
        uint256[] memory w = new uint256[](9);
        uint256[] memory m = new uint256[](9);
        for (uint256 k = 0; k < 9; k++) {
            (w[k], m[k]) = (cw[k], cm[k]);
        }
        _assertTable(SLOTS, 2, false, w, m);
    }

    function test_slotsThreeLinesHas27EntriesOver216Cubed() public view {
        (uint256[] memory w, uint256[] memory m) = house.outcomeTable(SLOTS, 3, false);
        assertEq(w.length, 27);
        uint256 total;
        for (uint256 k = 0; k < 27; k++) {
            total += w[k];
        }
        assertEq(total, 10_077_696);
        assertEq(w[0], 216); // 6 x 6 x 6
        assertEq(m[0], 260000);
        assertEq(w[13], 729_000); // (pair, pair, pair): 90^3
        assertEq(m[13], 6000);
        assertEq(m[1], 175333); // (triple, triple, pair): (260000 + 260000 + 6000) / 3, rounded down
        assertEq(w[26], 1_728_000); // (none, none, none): 120^3
        assertEq(m[26], 0);
    }

    function test_crashTargetWinsBelowTheCutoff() public view {
        _assertTable(CRASH, 200, false, _a(495000, 505000), _a(20000, 0));
        _assertTable(CRASH, 341, false, _a(290322, 709678), _a(34100, 0));
        _assertTable(CRASH, 5000, false, _a(19800, 980200), _a(500000, 0));
    }

    function test_winningsOnlyLowersEachMultiplierByOneX() public view {
        _assertTable(FLIP, 0, true, _a(1, 1), _a(9800, 0));
        _assertTable(DICE, 9500, true, _a(9500, 500), _a(421, 0));
        (, uint256[] memory m) = house.outcomeTable(PLINKO, 0, true);
        assertEq(m[0], 70000);
        assertEq(m[4], 0); // 0.92x becomes 0, never negative
        assertEq(m[5], 0);
    }

    function test_unknownGameReverts() public {
        vm.expectRevert(abi.encodeWithSelector(IDegensHouse.UnknownGame.selector, uint8(6)));
        house.outcomeTable(6, 0, false);
    }

    function test_choicesOutsideEachGameRevert() public {
        uint8[11] memory g = [FLIP, DICE, DICE, DICE, ROULETTE, PLINKO, SLOTS, SLOTS, CRASH, CRASH, DICE];
        uint32[11] memory c = [uint32(2), 499, 9501, 525, 4, 1, 0, 4, 100, 5001, 0];
        for (uint256 i = 0; i < g.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(IDegensHouse.BadChoice.selector, g[i], c[i]));
            house.outcomeTable(g[i], c[i], false);
        }
    }
}
