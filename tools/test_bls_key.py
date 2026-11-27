"""The test-only BLS key that lets Foundry tests sign any drand round themselves.

drand's secret key is unknown, so fuzz and invariant tests settle bets against a house deployed with this key
instead. Signing is sk x hashToPoint(message), done in Solidity with the ecMul precompile (0x07). The public key
sk x G2 has no precompile, so this script computes it once:  pip install py_ecc; python -I test_bls_key.py

Word order: bls-bn254 takes (x_re, x_im, y_re, y_im). py_ecc's FQ2 coeffs are (re, im).
"""
from py_ecc.bn128 import G2, curve_order, multiply

SECRET = int.from_bytes(b"degens casino test drand key", "big") % curve_order


def main():
    x, y = multiply(G2, SECRET)
    words = [x.coeffs[0], x.coeffs[1], y.coeffs[0], y.coeffs[1]]
    print(f"uint256 internal constant TEST_SK = {hex(SECRET)};")
    for i, w in enumerate(words):
        print(f"uint256 internal constant TEST_PK{i} = {hex(int(w))};")


if __name__ == "__main__":
    main()
