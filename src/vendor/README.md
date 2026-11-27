# Vendored sources

Each file is copied unmodified from the upstream commit below. `foundry.toml` remaps the upstream import paths, so the import lines stay as published.

| Folder | Upstream | Commit | License |
|---|---|---|---|
| `bls-bn254/` | [kevincharm/bls-bn254](https://github.com/kevincharm/bls-bn254) v2.0.0 (`contracts/BLS.sol`, `contracts/ModExp.sol`) | `9f70fb4` | MIT (`bls-bn254/LICENSE`) |
| `anyrand/contracts/` | [frogworksio/anyrand](https://github.com/frogworksio/anyrand) (`contracts/beacon/DrandBeacon.sol`, `contracts/interfaces/IDrandBeacon.sol`), by Kevin Charm | `4b17b49c4cad61b9cf5236e8d4a872dd1e84da30` | MIT, from each file's SPDX header. The repository has no LICENSE file, and its `package.json` says `UNLICENSED`. |
| `solady/` | [Vectorized/solady](https://github.com/Vectorized/solady) v0.0.245 (`src/utils/SSTORE2.sol`), which DrandBeacon imports | `e0ef35a` | MIT |

## How each is used

- **bls-bn254** is compiled into the house. It provides hash-to-curve and the pairing check for drand evmnet.
- **anyrand DrandBeacon** is not part of the house. `DegensHouse._verifyBeacon` repeats its `verifyBeaconRound` steps: the same DST, the same message (keccak of the round as 8 big-endian bytes), `isValidSignature`, then `verifySingle` with `assert(callSuccess)`. It reverts `InvalidBeacon(round)` where DrandBeacon reverts its own error. The tests deploy the unmodified DrandBeacon as the reference and check that both accept and reject the same signatures.
- **DrandBeacon pins `pragma solidity 0.8.28`.** That's why `foundry.toml` auto-detects solc per file: the house and the promo pin 0.8.24, and the tests deploy DrandBeacon from its own artifact with `vm.deployCode`.
