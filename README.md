# Degens Casino contracts

The on-chain half of [Degens Casino](https://casino.degens.lt), for Lithosphere mainnet (chain 9005): the source of the house and promo contracts, published so players can check the code behind every bet.

- **Deployed addresses:** live on Lithosphere mainnet (chain 9005) since 2026-11-30, from this repository's code (commit `3a74d76`). See [Deployed on mainnet](#deployed-on-mainnet).
- **Verifying a deployment:** build with the settings below and compare the runtime bytecode. The files are kept byte for byte as compiled (`.gitattributes` turns line-ending conversion off), because the bytecode's metadata hashes the exact source.
- **Licence:** MIT ([`LICENSE`](LICENSE)). The vendored code keeps its own MIT licences ([`src/vendor/README.md`](src/vendor/README.md)).
- **About the references in comments:** "SPEC 3.7", "ticket 08" and milestones such as M1 point to the build's private design notes, which aren't published. The contracts, tests and this README stand on their own.

| Contract | What it is |
|---|---|
| `src/DegensHouse.sol` | The house: six games, drand evmnet settlement, reserved payouts, the daily loss cap, refunds after 72 h, a pause-only guardian. One codebase deployed twice: the **LAX house** (`asset` = LAX v13, moved through the LithoVM gateway at `0x…f000`) and the **LITHO house** (`asset` = `address(0)`, native LITHO as `msg.value`). |
| `src/DegensPromo.sol` | Free bets: holds the promo pool and players' credit, and bets through the LAX house with `betFor(..., payoutTo = player, winningsOnly = true)`. Vouchers and requests are EIP-712, domain `Degens Casino Free Bets`. A voucher names the grant, whole LAX from 5 to 20 checked on chain, and claims stop at `maxGrants` (1,000 at launch; the owner can raise it). |
| `src/interfaces/` | `IDegensHouse.sol` and `IDegensPromo.sol`: the fixed interfaces, copied byte for byte from the planning folder. Each contract implements its interface exactly; `tools/check_abi.py` checks that. |
| `src/lib/` | `Tables.sol` builds every game's table from (game, choice). `LaxGateway.sol` calls native LAX with the LVAL v1 codec. |
| `src/vendor/` | Unmodified MIT code: bls-bn254 (compiled into the house), anyrand's DrandBeacon (a test reference only) and solady SSTORE2. Sources, commits and licences are in [`src/vendor/README.md`](src/vendor/README.md). |

- **Compiler:** solc 0.8.24, `evm_version = shanghai`, legacy pipeline, optimizer at 200 runs.
- **Size:** the house is 24,242 of the 24,576 bytes allowed, and a test enforces the limit.
- **No proxy, no upgrade, no owner transfer.**

## Deployed on mainnet

Lithosphere mainnet, chain 9005, 2026-11-30, from one fresh deployer (`0xB42b37903326758fCE0657B7302C25c7B69226d2`, nonces 0, 1 and 2).

| Contract | Address | Creation |
|---|---|---|
| LAX house (`DegensHouse`, `asset` = LAX `0x29147bEbb1C49C3a54aA464137611FE708886df3`) | [`0x0039709fa9c333ea4058FDB7cACDc2939B353E2a`](https://lithoscan.ai/address/0x0039709fa9c333ea4058FDB7cACDc2939B353E2a) | block 15,683,396, [tx](https://lithoscan.ai/txs/0x10fb842fcda77c0e3d4592835cf8fac7e83c498b8edeab4ced300d88d9b9431d) |
| LITHO house (`DegensHouse`, `asset` = `address(0)`) | [`0xF7c06BB584A06b1589185dB33D4b423C7F8214EC`](https://lithoscan.ai/address/0xF7c06BB584A06b1589185dB33D4b423C7F8214EC) | block 15,683,401, [tx](https://lithoscan.ai/txs/0x3b3c1315b09d54d898be2a46972a9196014d8f41b53d5da91232034560a9dac9) |
| Free bets (`DegensPromo`, house = the LAX house) | [`0xF78aF4a53Db8c133359132ca89af9aEa00e03ECF`](https://lithoscan.ai/address/0xF78aF4a53Db8c133359132ca89af9aEa00e03ECF) | block 15,683,405, [tx](https://lithoscan.ai/txs/0x3acd08ed53a4888067363806d56505247e7b10750edc3e6ac585d8802e723300) |

- **Owner of all three:** the casino's LithoVault multisig, `0x6E919ba2ea21D85b22888058b991642e7072E753`. Every owner action (limits, funding, withdrawals, the guardian) is a vault proposal approved by its human signers.
- **Guardian:** `0x0e07F450E52E27fAaFB61389647F03C7B496C070`. It can only pause new bets and claims; unpausing needs the vault.
- **Checked after the deploy:** each contract's runtime code equals this build outside its immutables, and equals a creation `eth_call` of the build with the constructor arguments. Every constructor value reads back: owner, guardian, asset, the limit bounds and launch limits, the drand evmnet key, and for the promo its signer, house, daily grant cap (100), `maxGrants` (1,000), the 5–20 LAX grant range and its LAX allowance to the house.

## Build and test

Foundry runs in WSL. `forge-std` is a git submodule (`git submodule update --init` after cloning).

```bash
forge build
forge test                                  # 218 tests: unit, parity, live drand, fuzz, invariant, gas
forge test --match-path 'test/gas/*' -vv    # the gas table in GAS.md
python -I tools/check_abi.py                # after forge build: ABI = interface, solc 0.8.24, shanghai
```

### Regenerating the vectors

Each script runs with plain Python 3, from `tools/`:
- `python -I fetch_drand_vectors.py` refetches the live drand rounds from two relays that must agree.
- `python -I gen_vectors.py` rebuilds the table, draw and maxStake vectors from `check_tables.py`. It needs `eth-abi` and `eth-hash`, which `web3` brings.
- `test_bls_key.py` prints the test-only BLS key. It needs `py_ecc`.

## What the tests cover (SPEC 3.7)

The only mock is the gateway. Everything else runs the real contracts through their public ABI.

| Seam | Files | What it proves |
|---|---|---|
| The house ABI, for both asset modes | `test/house/HouseBehaviour.t.sol` (each test runs once per mode), plus `HouseLax.t.sol` and `HouseLitho.t.sol` for mode-only rules | every function, event and error: bets and stakes, settling, payouts and deferrals, the 350k floor, the daily cap across midnight, claims, refunds, owner calls, the 48 h withdrawal, the guardian, `betsOf` paging, reentrancy, a LAX-admin burn |
| The promo ABI | `test/promo/Promo.t.sol` | vouchers, grants of 5–20 LAX (the range, the signature covering the amount, the pool holding all of it), the 1,000-grant cap, grants and their limits, requests (deadline, nonce, low-s ECDSA, the game by name, 1–5 whole LAX, the 0.7 cap, credit), house errors passing through unchanged, refunds that restore credit (including after a refund at the house or a deferral), signer rotation, withdrawals of unallocated LAX only, the guardian. Signatures are made over `vm.eip712HashTypedData` of the JSON a wallet signs. |
| The gateway | `test/mocks/MockLaxGateway.sol` | strict LVAL v1; no-data reverts when LAX refuses (paused, frozen, short); STATICCALL fails; optional gas at ticket 08's measured figures |
| drand evmnet | `test/house/DrandLive.t.sol` | 24 live rounds (22,674,875 and 22,678,160 among them) each settle a real bet in a house deployed with the swapped evmnet key. The next round's signature, a flipped bit and the negated point are `InvalidBeacon` for the house and for anyrand's DrandBeacon alike. A starved pairing trips the assert (Panic 1), and no gas limit ever makes it read as `InvalidBeacon`. |
| Parity with `check_tables.py` | `test/house/TablesParity.t.sol`, `DrawsParity.t.sol`, `test/promo/PromoParity.t.sol` | all 5,091 tables, normal and winnings-only; 144 bets on live rounds get the entries and payouts Python computed with its own keccak; about 900 maxStake cases match a binary search; every free-bet value and cap |
| Fuzz | `test/fuzz/` | the bet acceptance rule against maxStake; settlement against the table; the limit bounds; the clock; the refund boundary; daily nets across midnight; credit buckets across expiry days |
| Invariants | `test/invariant/` | house: held ≥ reserved + totalClaimable; held = real balance − unsynced top-ups; reserved, openBets and claimable equal their sums; no bet settled twice; refunds only from 72 h; a refused claim keeps its credit; the guardian only pauses; every table ≤ 99%. Promo: held ≥ outstanding credit; held ≤ real balance; buckets equal a ghost of every player's credit; one grant per address; one restore per bet. |
| Gas | `test/gas/Gas.t.sol`, [`GAS.md`](GAS.md) | the table, compared with ticket 08 |

Tests use a test-only BLS key, so fuzz and invariant runs can sign any round. Signing uses the `ecMul` precompile; the public key comes from `tools/test_bls_key.py`.

## Not proven here (M3, the devnet run)

- **Real gateway and LAX bytecode:** the revert shape. The M2 devnet run (SPEC 10.15) already showed the promo's constructor approve of `type(uint256).max` works on LAX v13 (the allowance reads back 2^256 − 1) and measured real gas (GAS.md).
- **The block gas limit** against a 20-bet settle: answered in M2. There is no block gas limit, but the chain allows 7 gateway calls per transaction, so a LAX settle pays at most 7 winners (GAS.md). Whoever settles 8 or more winners in one call with a large gas limit can turn the 8th winner's push into a claimable credit; it is never lost, and the relayer claims it.
- **Owner calls through a LithoVault.**
