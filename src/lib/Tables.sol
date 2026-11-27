// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IDegensHouse} from "../interfaces/IDegensHouse.sol";

/// @notice The six launch games' outcome tables, built from (game, choice). README.md "Tables" is normative and
///         tools/check_tables.py is the reference; nobody supplies a table. Multipliers are in 1/10,000.
library Tables {
    uint256 internal constant ONE_X = 10_000;

    uint8 internal constant FLIP = 0;
    uint8 internal constant DICE = 1;
    uint8 internal constant ROULETTE = 2;
    uint8 internal constant PLINKO = 3;
    uint8 internal constant SLOTS = 4;
    uint8 internal constant CRASH = 5;

    /// Reverts UnknownGame or BadChoice unless (game, choice) names a launch table.
    function validate(uint8 game, uint32 choice) internal pure {
        if (game > CRASH) revert IDegensHouse.UnknownGame(game);
        bool ok;
        if (game == FLIP) ok = choice < 2;
        else if (game == DICE) ok = choice >= 500 && choice <= 9500 && choice % 50 == 0;
        else if (game == ROULETTE) ok = choice < 4;
        else if (game == PLINKO) ok = choice == 0;
        else if (game == SLOTS) ok = choice >= 1 && choice <= 3;
        else ok = choice >= 101 && choice <= 5000;
        if (!ok) revert IDegensHouse.BadChoice(game, choice);
    }

    /// The table for (game, choice); with `winningsOnly` every multiplier m becomes max(m - 1x, 0).
    function build(uint8 game, uint32 choice, bool winningsOnly)
        internal
        pure
        returns (uint256[] memory w, uint256[] memory m)
    {
        validate(game, choice);
        if (game == FLIP) {
            (w, m) = _two(1, choice == 0 ? 19800 : 0, 1, choice == 1 ? 19800 : 0);
        } else if (game == DICE) {
            (w, m) = _two(choice, 99_000_000 / choice, 10_000 - choice, 0);
        } else if (game == ROULETTE) {
            (w, m) = _two(18, 20000, 19, 0);
        } else if (game == PLINKO) {
            (w, m) = _plinko();
        } else if (game == SLOTS) {
            (w, m) = _slots(choice);
        } else {
            uint256 cut = 99_000_000 / choice;
            (w, m) = _two(cut, uint256(choice) * 100, 1_000_000 - cut, 0);
        }
        if (winningsOnly) {
            for (uint256 k = 0; k < m.length; k++) {
                m[k] = m[k] > ONE_X ? m[k] - ONE_X : 0;
            }
        }
    }

    function _two(uint256 w0, uint256 m0, uint256 w1, uint256 m1)
        private
        pure
        returns (uint256[] memory w, uint256[] memory m)
    {
        w = new uint256[](2);
        m = new uint256[](2);
        (w[0], m[0], w[1], m[1]) = (w0, m0, w1, m1);
    }

    /// Bins 0-5 of the symmetric Plinko paytable, 32 bits each, bin 0 first: 8x, 3.5x, 1.65x, 1.15x, 0.92x, 0.46x.
    uint256 private constant PLINKO_MULTS = 0x00013880_000088b8_00004074_00002cec_000023f0_000011f8;

    /// Bin k of 10 rows: weight C(10, k), built by the binomial recurrence; multiplier from PLINKO_MULTS.
    function _plinko() private pure returns (uint256[] memory w, uint256[] memory m) {
        w = new uint256[](11);
        m = new uint256[](11);
        uint256 c = 1;
        for (uint256 k = 0; k < 11; k++) {
            w[k] = c;
            c = c * (10 - k) / (k + 1);
            uint256 bin = k < 6 ? k : 10 - k;
            m[k] = (PLINKO_MULTS >> (32 * (5 - bin))) & 0xffffffff;
        }
    }

    /// One entry per ordered tuple of line classes, line 1 most significant: triple (6, 26x), one pair (90, 0.6x),
    /// no pair (120, 0). Weight = product of the lines' counts; multiplier = floor(mean of the lines' multipliers).
    /// One line's classes, 32 bits each, class 0 first. Counts: triple 6, one pair 90, no pair 120.
    uint256 private constant SLOT_COUNTS = 0x00000006_0000005a_00000078;
    /// Multipliers: triple 26x, one pair 0.6x, no pair 0.
    uint256 private constant SLOT_MULTS = 0x0003f7a0_00001770_00000000;

    function _slots(uint32 lines) private pure returns (uint256[] memory w, uint256[] memory m) {
        uint256 n = 3 ** lines;
        w = new uint256[](n);
        m = new uint256[](n);
        for (uint256 k = 0; k < n; k++) {
            uint256 weight = 1;
            uint256 sum;
            uint256 rest = k;
            for (uint256 line = 0; line < lines; line++) {
                uint256 shift = 32 * (2 - rest % 3); // the last line is the least significant digit
                rest /= 3;
                weight *= (SLOT_COUNTS >> shift) & 0xffffffff;
                sum += (SLOT_MULTS >> shift) & 0xffffffff;
            }
            (w[k], m[k]) = (weight, sum / lines);
        }
    }
}
