"""Parity vectors from check_tables.py (SPEC 3.7, "Table parity"), written for Foundry to read.

    python -I gen_vectors.py   ->  ../test/vectors/tables.json, ../test/vectors/draws.json

check_tables.py is a copy of interfaces/check_tables.py (the build's reference). Nothing here imports the contracts:
every expected value comes from check_tables.py's own tables, its integer value-cap rule, a binary search for
maxStake, and an independent keccak (eth_hash) for the draw.

tables.json, per game: every table packed (see tables() for the layout): choice, weights, mults, multsWO,
free-bet allowed, free-bet value in bp.

draws.json: bets settled with live drand rounds (drand_evmnet.json), with the entries and payout each must get.
maxstake: (game, choice, rounds, winningsOnly, maxPayoutNow) -> the largest stake that fits.
"""
import json
import pathlib
import random
import sys

from eth_abi import encode
from eth_hash.auto import keccak

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check_tables as ct  # noqa: E402
VECTORS = HERE.parent / "test" / "vectors"
GAME_KEYS = {0: "flip", 1: "dice", 2: "roulette", 3: "plinko", 4: "slots", 5: "crash"}
ONE = 10**18


def value_bps(t):
    """Winnings-only value per unit staked, in basis points, rounded down."""
    return sum(w * m for w, m in ct.winnings_only(t)) // ct.total(t)


def tables():
    """Packed, big-endian, per table: choice u32 | n u8 | n x (weight u32, mult u32, multWO u32) | allowed u8 |
    valueBps u32. Every weight and multiplier fits in 32 bits (the largest is 1,728,000)."""
    out = {}
    for g, key in GAME_KEYS.items():
        blob = bytearray()
        for c in ct.choices(g):
            t = ct.table(g, c)
            blob += c.to_bytes(4, "big") + len(t).to_bytes(1, "big")
            for (w, m), (_, mwo) in zip(t, ct.winnings_only(t)):
                blob += w.to_bytes(4, "big") + m.to_bytes(4, "big") + mwo.to_bytes(4, "big")
            blob += bytes([ct.value_ok(t)]) + value_bps(t).to_bytes(4, "big")
        out[key] = {"tables": len(list(ct.choices(g))), "packed": "0x" + blob.hex()}
    return out


def top(g, c, wo):
    t = ct.table(g, c)
    return max(m for _, m in (ct.winnings_only(t) if wo else t))


def max_stake(g, c, rounds, wo, mpn):
    """Largest s with rounds * floor(s * top / 10,000) <= mpn, by binary search (not the contract's closed form)."""
    tp = top(g, c, wo)
    lo, hi = 0, 10**40
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if rounds * (mid * tp // ct.M) <= mpn:
            lo = mid
        else:
            hi = mid - 1
    return lo


def draw(sig0, sig1, bet_id, i, W):
    word = keccak(encode(["uint256", "uint256", "uint256", "uint256"], [sig0, sig1, bet_id, i]))
    return int.from_bytes(word, "big") % W


def draws(rng):
    """Bets to place, in order, before settling each live round. Bet ids count up from 1 across the whole file."""
    beacon = json.loads((VECTORS / "drand_evmnet.json").read_text())
    plan = [(0, 0), (0, 1), (1, 500), (1, 2900), (1, 9500), (2, 0), (2, 3), (3, 0), (4, 1), (4, 2), (4, 3),
            (5, 101), (5, 341), (5, 5000)]
    bet_id, rounds_out = 0, []
    for rd in beacon["rounds"]:
        s0, s1 = int(rd["sig0"], 16), int(rd["sig1"], 16)
        bets = []
        for g, c in rng.sample(plan, 6):
            bet_id += 1
            n_rounds = rng.choice([1, 2, 5, 20])
            wo = rng.random() < 0.3
            stake = ONE * rng.choice([1, 2, 3])
            t = ct.winnings_only(ct.table(g, c)) if wo else ct.table(g, c)
            W = ct.total(t)
            entries, payout = [], 0
            for i in range(n_rounds):
                k, _ = ct.entry_of(t, draw(s0, s1, bet_id, i, W))
                entries.append(k)
                payout += stake * t[k][1] // ct.M
            bets.append({"betId": bet_id, "game": g, "choice": c, "rounds": n_rounds, "winningsOnly": wo,
                         "stake": str(stake), "entries": "0x" + bytes(entries).hex(), "payout": str(payout)})
        rounds_out.append({"round": rd["round"], "bets": bets})
    return rounds_out


def max_stakes(rng):
    cases = []
    mpns = [10 * ONE, 200 * ONE, 1000 * ONE, 123_456_789_012_345_678_901, 7]
    for g in GAME_KEYS:
        cs = list(ct.choices(g))
        for c in sorted(set([cs[0], cs[-1]] + rng.sample(cs, min(3, len(cs))))):
            for rounds in (1, 7, 20):
                for wo in (False, True):
                    for mpn in mpns:
                        cases.append([g, c, rounds, wo, mpn, max_stake(g, c, rounds, wo, mpn)])
    return "0x" + encode(["(uint8,uint32,uint8,bool,uint256,uint256)[]"], [[tuple(x) for x in cases]]).hex()


def main():
    rng = random.Random(9005)
    (VECTORS / "tables.json").write_text(json.dumps(tables(), indent=1) + "\n", newline="\n")
    out = {"rounds": draws(rng), "maxStake": max_stakes(rng)}
    (VECTORS / "draws.json").write_text(json.dumps(out, indent=1) + "\n", newline="\n")
    n = sum(len(list(ct.choices(g))) for g in GAME_KEYS)
    print(f"{n} tables -> tables.json; {sum(len(r['bets']) for r in out['rounds'])} live-round bets -> draws.json")


if __name__ == "__main__":
    main()
