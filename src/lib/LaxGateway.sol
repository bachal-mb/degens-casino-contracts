// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Native LAX v13 through the LithoVM gateway (Lithic integration docs, 01_PROTOCOL_REFERENCE.md):
///         `call(address contract, bytes32 selector, bytes args)` at 0x…f000, with full 32-byte native selectors and
///         LVAL v1 arguments, returning ABI `bytes` that hold one LVAL value.
/// @dev Every function returns `ok = false` instead of reverting when LAX refuses (a revert with no data, ticket 08
///      rule 4), answers `false`, or answers anything but one well-formed value. Callers decide what a refusal means.
///      The gateway rejects STATICCALL, so none of this can run inside a `view`.
library LaxGateway {
    address internal constant GATEWAY = 0x000000000000000000000000000000000000f000;
    bytes4 internal constant CALL_SELECTOR = 0xcf511cf7; // call(address,bytes32,bytes)

    bytes32 internal constant TRANSFER = keccak256("transfer(address,u256)");
    bytes32 internal constant TRANSFER_FROM = keccak256("transfer_from(address,address,u256)");
    bytes32 internal constant APPROVE = keccak256("approve(address,u256)");
    bytes32 internal constant BALANCE_OF = keccak256("balance_of(address)");

    bytes5 private constant LVAL_V1 = 0x4c56414c01; // "LVAL", version 1
    uint8 private constant TAG_U256 = 2;
    uint8 private constant TAG_BOOL = 3;
    uint8 private constant TAG_ADDRESS = 4;

    function transfer(address token, address to, uint256 amount) internal returns (bool) {
        bytes memory args = abi.encodePacked(LVAL_V1, uint16(2), TAG_ADDRESS, _word(to), TAG_U256, amount);
        return _isTrue(token, TRANSFER, args);
    }

    function transferFrom(address token, address from, address to, uint256 amount) internal returns (bool) {
        bytes memory args =
            abi.encodePacked(LVAL_V1, uint16(3), TAG_ADDRESS, _word(from), TAG_ADDRESS, _word(to), TAG_U256, amount);
        return _isTrue(token, TRANSFER_FROM, args);
    }

    function approve(address token, address spender, uint256 amount) internal returns (bool) {
        bytes memory args = abi.encodePacked(LVAL_V1, uint16(2), TAG_ADDRESS, _word(spender), TAG_U256, amount);
        return _isTrue(token, APPROVE, args);
    }

    function balanceOf(address token, address account) internal returns (bool ok, uint256 balance) {
        bytes memory args = abi.encodePacked(LVAL_V1, uint16(1), TAG_ADDRESS, _word(account));
        return _one(token, BALANCE_OF, args, TAG_U256);
    }

    function _isTrue(address token, bytes32 selector, bytes memory args) private returns (bool) {
        (bool ok, uint256 w) = _one(token, selector, args, TAG_BOOL);
        return ok && w == 1;
    }

    /// One gateway call whose answer must be exactly one LVAL value with `tag`.
    function _one(address token, bytes32 selector, bytes memory args, uint8 tag)
        private
        returns (bool ok, uint256 w)
    {
        bytes memory ret;
        (ok, ret) = GATEWAY.call(abi.encodeWithSelector(CALL_SELECTOR, token, selector, args));
        // ABI bytes: offset 0x20 | length 40 | 8-byte LVAL header + 32-byte word, padded to 64 bytes.
        if (!ok || ret.length != 128) return (false, 0);
        uint256 offset;
        uint256 length;
        bytes32 head;
        assembly {
            offset := mload(add(ret, 0x20))
            length := mload(add(ret, 0x40))
            head := mload(add(ret, 0x60))
            w := mload(add(ret, 0x68))
        }
        if (offset != 0x20 || length != 40 || bytes8(head) != bytes8(abi.encodePacked(LVAL_V1, uint16(1), tag))) {
            return (false, 0);
        }
    }

    function _word(address a) private pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}
