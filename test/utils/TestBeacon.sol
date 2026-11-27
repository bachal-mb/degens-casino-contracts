// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {BLS} from "../../src/vendor/bls-bn254/BLS.sol";

/// @notice A drand-style beacon with a known secret, so tests can sign any round (SPEC 3.7, seam 4).
///         Same scheme as drand evmnet (bls-bn254-unchained-on-g1): message = keccak256(round as 8 big-endian
///         bytes), hashed to G1 with the evmnet DST; signature = sk x H(m) through the ecMul precompile (0x07).
///         The G2 public key sk x G2 comes from tools/test_bls_key.py, in bls-bn254's word order.
library TestBeacon {
    bytes internal constant DST = bytes("BLS_SIG_BN254G1_XMD:KECCAK-256_SVDW_RO_NUL_");

    uint256 internal constant SK = 0x646567656e7320636173696e6f2074657374206472616e64206b6579;

    function publicKey() internal pure returns (uint256[4] memory) {
        return [
            0x864805cd92d678afc4df71ec317ca85eadc8bb4e0e8de9d860149dd0932796a,
            0x1902cf068bed611acba3935febafd52d1d744c1f6dc1f7431780eebf4b06462f,
            0x7c39f8591f40fa442f244d6333e46b5ee2b8031c676c8a6be4fd4d7211f348,
            0x10761328c1f4858adfeb6db6ca3afc261f16105ea6e7971cf96d1538a20174da
        ];
    }

    function sign(uint64 round) internal view returns (uint256[2] memory sig) {
        bytes memory hashedRound = new bytes(32);
        assembly {
            mstore(0x00, round)
            mstore(add(0x20, hashedRound), keccak256(0x18, 0x08))
        }
        uint256[2] memory h = BLS.hashToPoint(DST, hashedRound);
        uint256[3] memory input = [h[0], h[1], SK];
        bool ok;
        assembly {
            ok := staticcall(gas(), 0x07, input, 0x60, sig, 0x40)
        }
        require(ok, "ecMul failed");
    }
}
