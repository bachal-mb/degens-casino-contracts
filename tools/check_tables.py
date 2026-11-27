"""Exhaustive check of the six launch-game tables fixed in ticket 12 (round 1, Q2), with Slots lines (ticket 17).

Run with plain Python 3 (no dependencies):  python -I check_tables.py
Multipliers are in 1/10,000 (19800 = 1.98x). A table is a list of (weight, multiplier).
"""
from math import comb

M = 10_000  # multiplier unit
VALUE_CAP_NUM, VALUE_CAP_DEN = 7, 10  # free-bet value cap 0.7
PLINKO = [80000, 35000, 16500, 11500, 9200, 4600, 9200, 11500, 16500, 35000, 80000]
GAMES = {0: "flip", 1: "dice", 2: "roulette", 3: "plinko", 4: "slots", 5: "crash"}


def choices(game):
    return {0: range(0, 2), 1: range(500, 9501, 50), 2: range(0, 4),
            3: range(0, 1), 4: range(1, 4), 5: range(101, 5001)}[game]


def table(game, choice):
    if game == 0:  # entry 0 = heads, entry 1 = tails; the chosen side pays
        return [(1, 19800 if choice == 0 else 0), (1, 19800 if choice == 1 else 0)]
    if game == 1:  # roll r in [0, 10000); win if r < chance
        return [(choice, 99_000_000 // choice), (10_000 - choice, 0)]
    if game == 2:  # 18 pockets of the chosen set, then the other 19
        return [(18, 20000), (19, 0)]
    if game == 3:
        return [(comb(10, k), PLINKO[k]) for k in range(11)]
    if game == 4:  # choice = lines L (1-3); one entry per ordered tuple of line classes
        return slots_table(choice)
    if game == 5:  # win if r < floor(99e6 / target)
        w = 99_000_000 // choice
        return [(w, choice * 100), (1_000_000 - w, 0)]
    raise ValueError(game)


SLOT_CLASSES = [(6, 260000), (90, 6000), (120, 0)]  # one line: triple, exactly one pair, no pair


def slot_class_tuples(lines):  # every ordered tuple of line classes, lexicographic (line 1 first)
    tuples = [()]
    for _ in range(lines):
        tuples = [t + (c,) for t in tuples for c in range(3)]
    return tuples


def slots_table(lines):
    """W = 216^L. Weight = product of the class counts; multiplier = floor(mean of the line multipliers)."""
    out = []
    for t in slot_class_tuples(lines):
        w = 1
        for c in t:
            w *= SLOT_CLASSES[c][0]
        out.append((w, sum(SLOT_CLASSES[c][1] for c in t) // lines))
    return out


def winnings_only(t):
    return [(w, max(m - M, 0)) for w, m in t]


def total(t):
    return sum(w for w, _ in t)


def rtp_ok(t):  # sum(w*m) <= 0.99 * W * M, in integers
    return 100 * sum(w * m for w, m in t) <= 99 * total(t) * M


def value_ok(t):  # winnings-only value <= 0.7
    return VALUE_CAP_DEN * sum(w * m for w, m in winnings_only(t)) <= VALUE_CAP_NUM * total(t) * M


def crash_point_x100(r):  # the decoder: shown crash point in 1/100
    return min(5000, max(100, 99_000_000 // (r + 1)))


# ---- Reference decoders: draw value r -> what the page shows (README.md, "Decoders") ----
REDS = {1, 3, 5, 7, 9, 12, 14, 16, 18, 19, 21, 23, 25, 27, 30, 32, 34, 36}
ROULETTE_SETS = {0: sorted(REDS), 1: sorted(set(range(1, 37)) - REDS),
                 2: list(range(1, 37, 2)), 3: list(range(2, 37, 2))}  # red, black, odd, even


def roulette_pocket(choice, r):
    chosen = ROULETTE_SETS[choice]
    rest = sorted(set(range(37)) - set(chosen))
    return chosen[r] if r < 18 else rest[r - 18]


def entry_of(t, r):
    acc = 0
    for k, (w, _) in enumerate(t):
        if r < acc + w:
            return k, r - acc
        acc += w
    raise ValueError(r)


def plinko_path(r):  # 10 steps, 0 = left, 1 = right; the j-th path with k rights, lexicographic
    k, j = entry_of(table(3, 0), r)
    path, rights_left = [], k
    for step in range(10):
        remaining = 9 - step
        with_left = comb(remaining, rights_left)  # paths that go left here
        if j < with_left:
            path.append(0)
        else:
            j -= with_left
            path.append(1)
            rights_left -= 1
    return k, path


OUTCOMES = [(a, b, c) for a in range(6) for b in range(6) for c in range(6)]
CLASS_LISTS = [[o for o in OUTCOMES if len(set(o)) == n] for n in (1, 2, 3)]  # triple, one pair, no pair


def slots_reels(lines, r):
    """Symbols 0-5 in the demo's SLOT_SYMBOLS order. The entry gives each line's class; j = r - entry start
    is split in mixed radix, line 1 most significant, and each digit picks that line's reels within its
    class, lexicographically."""
    t = slots_table(lines)
    k, j = entry_of(t, r)
    classes = slot_class_tuples(lines)[k]
    rows = []
    for i, c in enumerate(classes):
        below = 1
        for c2 in classes[i + 1:]:
            below *= SLOT_CLASSES[c2][0]
        rows.append(CLASS_LISTS[c][j // below])
        j %= below
    return classes, rows


def main():
    n = 0
    for g, name in GAMES.items():
        allowed = []
        for c in choices(g):
            t = table(g, c)
            assert rtp_ok(t), (name, c)
            assert rtp_ok(winnings_only(t)), (name, c)
            if value_ok(t):
                allowed.append(c)
            n += 1
        rtp = [sum(w * m for w, m in table(g, c)) / (total(table(g, c)) * M) for c in choices(g)]
        print(f"{name:9} choices {len(choices(g)):5}  RTP {min(rtp):.5f}-{max(rtp):.5f}  "
              f"free-bet allowed {len(allowed)}: {allowed[0] if allowed else '-'}..{allowed[-1] if allowed else '-'}")
    print(f"{n} tables, all <= 99% (and their winnings-only tables).")

    # Thresholds stated in ticket 11: Dice from 29.0%, Crash up to 3.41x.
    assert value_ok(table(1, 2900)) and not value_ok(table(1, 2850))
    assert value_ok(table(5, 341)) and not value_ok(table(5, 342))

    # Crash decoder agrees with the table for every target and the r values at each boundary.
    for target in choices(5):
        w = 99_000_000 // target
        for r in (0, w - 1, w, w + 1, 999_999):
            if 0 <= r < 1_000_000:
                assert (r < w) == (crash_point_x100(r) >= target), (target, r)
    print("Crash decoder consistent with the table at every boundary.")

    # Roulette: each choice's set has 18 pockets; the decoder is a bijection onto 0-36 and agrees with the table.
    for c in choices(2):
        pockets = [roulette_pocket(c, r) for r in range(37)]
        assert sorted(pockets) == list(range(37)), c
        assert all((r < 18) == (pockets[r] in ROULETTE_SETS[c]) for r in range(37))
    # Plinko: the 1,024 draw values map to the 1,024 distinct paths, and each path's rights = its bin.
    paths = [plinko_path(r) for r in range(1024)]
    assert len({tuple(p) for _, p in paths}) == 1024 and all(sum(p) == k for k, p in paths)
    # Slots, 1 and 2 lines: every draw value maps to a distinct grid of reels, each line in the class its entry pays.
    for lines in (1, 2):
        grids = [slots_reels(lines, r) for r in range(216 ** lines)]
        assert len({tuple(rows) for _, rows in grids}) == 216 ** lines
        assert all(len(set(row)) == c + 1 for classes, rows in grids for c, row in zip(classes, rows))
    # 3 lines (216^3 = 10,077,696 values): every entry's first and last draw value, plus a spread in between.
    t3, start = slots_table(3), 0
    for w, _ in t3:
        for r in (start, start + w // 2, start + w - 1):
            classes, rows = slots_reels(3, r)
            assert all(len(set(row)) == c + 1 for c, row in zip(classes, rows))
        start += w
    assert start == 216 ** 3
    print("Roulette, Plinko and Slots decoders are bijections that agree with their tables "
          "(Slots 3 lines checked at every entry boundary).")
    print("Slots free-bet value by lines: " + ", ".join(
        f"{L}: {sum(w * m for w, m in winnings_only(slots_table(L))) / (216 ** L * M):.4f}" for L in (1, 2, 3)))
    print("Thresholds hold: Dice >= 29.0%, Crash <= 3.41x.")


if __name__ == "__main__":
    main()
