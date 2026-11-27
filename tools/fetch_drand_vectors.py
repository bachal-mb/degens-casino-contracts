"""Fetch live drand evmnet rounds for the house's beacon tests (SPEC 3.7: at least 20 live rounds, including
22,674,875 and 22,678,160).

    python -I fetch_drand_vectors.py   ->  ../test/vectors/drand_evmnet.json

Each round is fetched from two independent relays (api.drand.sh and drand.cloudflare.com) and must match.
The chain info must match the evmnet constants the house is built with.
"""
import json
import pathlib
import urllib.request

CHAIN_HASH = "04f1e9062b8a81f848fded9c12306733282b2727ecced50032187751166ec8c3"
GENESIS, PERIOD = 1727521075, 3
RELAY_A = "https://api.drand.sh/v2/beacons/evmnet"
RELAY_B = f"https://drand.cloudflare.com/{CHAIN_HASH}"
# The two devnet rounds from ticket 08, the first rounds a bet can target (a target is always >= 11), a spread
# across the chain, and a run of consecutive rounds.
ROUNDS = [22_674_875, 22_678_160, 11, 12, 13, 1_000_000, 2_500_000, 5_000_000, 7_777_777, 10_000_000, 12_345_678,
          15_000_000, 17_500_000, 20_000_000, 21_000_000, 22_000_000, 22_500_000,
          22_700_000, 22_700_001, 22_700_002, 22_700_003, 22_700_004, 22_700_005, 22_700_006]
OUT = pathlib.Path(__file__).resolve().parent.parent / "test" / "vectors" / "drand_evmnet.json"


def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "degens-contract-tests"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r)


def main():
    info = get(f"{RELAY_A}/info")
    assert info["chain_hash"] == CHAIN_HASH and info["genesis_time"] == GENESIS and info["period"] == PERIOD, info
    assert info["scheme"] == "bls-bn254-unchained-on-g1", info["scheme"]
    pk = bytes.fromhex(info["public_key"])
    served = [int.from_bytes(pk[i:i + 32], "big") for i in range(0, 128, 32)]
    rounds = []
    for n in ROUNDS:
        a, b = get(f"{RELAY_A}/rounds/{n}"), get(f"{RELAY_B}/public/{n}")
        assert a["round"] == b["round"] == n and a["signature"] == b["signature"], (n, a, b)
        sig = bytes.fromhex(a["signature"])
        rounds.append({"round": n, "sig0": "0x" + sig[:32].hex(), "sig1": "0x" + sig[32:].hex()})
    out = {
        "source": "drand evmnet, fetched from api.drand.sh and drand.cloudflare.com (both must agree)",
        "chainHash": "0x" + CHAIN_HASH,
        "genesis": GENESIS,
        "period": PERIOD,
        # As served: (x_im, x_re, y_im, y_re). The house takes each pair swapped (ticket 08, rule 2).
        "publicKeyAsServed": ["0x%064x" % w for w in served],
        "publicKeySwapped": ["0x%064x" % w for w in (served[1], served[0], served[3], served[2])],
        "rounds": rounds,
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(out, indent=2) + "\n", newline="\n")
    print(f"{len(rounds)} rounds -> {OUT}")


if __name__ == "__main__":
    main()
