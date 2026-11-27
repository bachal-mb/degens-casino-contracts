"""The build invents no interface of its own (SPEC, "How to read it"): after `forge build`, check that each contract's
compiled ABI is exactly its interface's, plus only the constructor, receive() and the errors of the vendored BLS
library; that solc 0.8.24 compiled them for shanghai; and that no selector or event topic matches an ERC-20 / ERC-1155
transfer or approval (README, "Who reads which events").

    python -I check_abi.py   (from contracts/tools, after forge build)
"""
import json
import pathlib
import sys

OUT = pathlib.Path(__file__).resolve().parent.parent / "out"
PAIRS = [("DegensHouse", "IDegensHouse"), ("DegensPromo", "IDegensPromo")]
BLS_ERRORS = {"BNAddFailed", "InvalidFieldElement", "MapToPointFailed", "InvalidDSTLength", "ModExpFailed"}
FORBIDDEN_SELECTORS = {
    "0x095ea7b3": "approve(address,uint256)", "0xa9059cbb": "transfer(address,uint256)",
    "0x23b872dd": "transferFrom(address,address,uint256)", "0xa22cb465": "setApprovalForAll(address,bool)",
    "0xd505accf": "permit(...)",
}
FORBIDDEN_TOPICS = {
    "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef": "Transfer(address,address,uint256)",
    "0x8c5be1e5ebec7d5bd14f71427d1e84f3dd0314c0f7b2291e5b200ac8c7c3b925": "Approval(address,address,uint256)",
    "0xc3d58168c5ae7397731d063d5bbf3d657854427343f4c083240f7aacaa2d0f62": "TransferSingle(...)",
}


def artifact(name):
    return json.loads((OUT / f"{name}.sol" / f"{name}.json").read_text(encoding="utf-8"))


def canon(entry):
    """A comparable form: kind, name, input types, outputs and mutability for functions, indexed flags for events."""
    def types(xs):
        return tuple((x["type"], x.get("indexed", False), canon_components(x)) for x in xs)

    def canon_components(x):
        return types(x["components"]) if "components" in x else ()

    return (entry["type"], entry.get("name", ""), types(entry.get("inputs", [])), types(entry.get("outputs", [])),
            entry.get("stateMutability", ""), entry.get("anonymous", False))


def main():
    ok = True
    for impl, iface in PAIRS:
        a, i = artifact(impl), artifact(iface)
        got = {canon(e) for e in a["abi"]}
        want = {canon(e) for e in i["abi"]}
        extra = {e for e in got - want
                 if not (e[0] in ("constructor", "receive") or (e[0] == "error" and e[1] in BLS_ERRORS))}
        missing = want - got
        meta = json.loads(a["rawMetadata"])
        version, evm = meta["compiler"]["version"], meta["settings"]["evmVersion"]
        print(f"{impl}: {len(want)} interface entries, solc {version}, evm {evm}")
        for e in sorted(missing):
            print("  MISSING (or different):", e[:2], e[4])
        for e in sorted(extra):
            print("  EXTRA:", e[:2], e[4])
        if missing or extra or not version.startswith("0.8.24+") or evm != "shanghai":
            ok = False
        sels = {"0x" + v: k for k, v in a["methodIdentifiers"].items()}
        for sel in sels.keys() & FORBIDDEN_SELECTORS.keys():
            print("  SELECTOR CLASH:", sels[sel], "=", FORBIDDEN_SELECTORS[sel])
            ok = False
        for e in a["abi"]:
            if e["type"] == "event":
                from_sig = event_topic(e)
                if from_sig in FORBIDDEN_TOPICS:
                    print("  EVENT CLASH:", e["name"], "=", FORBIDDEN_TOPICS[from_sig])
                    ok = False
    print("OK" if ok else "FAILED")
    sys.exit(0 if ok else 1)


def event_topic(e):
    from eth_hash.auto import keccak
    sig = f"{e['name']}({','.join(x['type'] for x in e['inputs'])})"
    return "0x" + keccak(sig.encode()).hex()


if __name__ == "__main__":
    main()
