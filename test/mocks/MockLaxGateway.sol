// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Test stand-in for the LithoVM gateway at 0x…f000 with native LAX v13 behind it (the only mock in the suite).
///         It follows 01_PROTOCOL_REFERENCE.md and ticket 08:
///         - `call(address,bytes32,bytes)` with 32-byte native selectors and strict LVAL decoding; malformed input,
///           an unknown target or selector burns all gas, like the real gateway;
///         - every call writes storage, so a STATICCALL (a Solidity `view`) fails, as on chain;
///         - LAX refusals (paused, a frozen sender or recipient, short balance or allowance) revert with no data;
///         - `msg.sender` inside LAX is the immediate caller of the gateway;
///         - switches for the tests: pause, freeze, answer `false`, burn (a LAX-admin burn), and optional gas
///           burning at ticket 08's measured gateway costs.
///         Deployed with vm.etch at 0x…f000; call `init(lax)` once afterwards.
contract MockLaxGateway {
    bytes32 internal constant TRANSFER = keccak256("transfer(address,u256)");
    bytes32 internal constant TRANSFER_FROM = keccak256("transfer_from(address,address,u256)");
    bytes32 internal constant APPROVE = keccak256("approve(address,u256)");
    bytes32 internal constant BALANCE_OF = keccak256("balance_of(address)");
    bytes32 internal constant ALLOWANCE = keccak256("allowance(address,address)");

    // Ticket 08, "Gas": the gateway part of each step on the devnet.
    uint256 internal constant GAS_TRANSFER_FROM = 206_099;
    uint256 internal constant GAS_TRANSFER_EXISTING = 189_664;
    uint256 internal constant GAS_TRANSFER_NEW_HOLDER = 308_082;
    uint256 internal constant GAS_APPROVE = 340_178;
    uint256 internal constant GAS_BALANCE_OF = 166_283;
    uint256 internal constant GAS_REFUSED = 162_903;

    address public lax;
    uint256 public calls;
    uint256 internal entryGas;
    bool public paused;
    bool public answerFalse;
    bool public realisticGas;
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public everHeld;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public frozen;

    // ---------------------------------------------------------------- test controls

    function init(address lax_) external {
        require(lax == address(0), "already initialised");
        lax = lax_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        everHeld[to] = true;
    }

    /// A LAX-admin burn: the balance drops without the holder's consent.
    function adminBurn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function setFrozen(address account, bool f) external {
        frozen[account] = f;
    }

    function setAnswerFalse(bool f) external {
        answerFalse = f;
    }

    function setRealisticGas(bool on) external {
        realisticGas = on;
    }

    // ---------------------------------------------------------------- the gateway

    /// With realistic gas on, each call costs exactly ticket 08's measured gateway part, counted from entry (the
    /// mock's own storage writes included), so whole-transaction figures line up with the devnet.
    function call(address target, bytes32 selector, bytes calldata args) external returns (bytes memory) {
        entryGas = gasleft();
        calls += 1; // makes STATICCALL fail
        if (target != lax || lax == address(0)) _burnAll();
        if (selector == TRANSFER) {
            (address to, uint256 amount) = _addrU256(args);
            return _move(msg.sender, msg.sender, to, amount, false);
        }
        if (selector == TRANSFER_FROM) {
            (address from, address to, uint256 amount) = _addrAddrU256(args);
            return _move(msg.sender, from, to, amount, true);
        }
        if (selector == APPROVE) {
            (address spender, uint256 amount) = _addrU256(args);
            if (paused || frozen[msg.sender]) _refuse();
            allowance[msg.sender][spender] = amount;
            _gas(GAS_APPROVE);
            return _lval(3, answerFalse ? 0 : 1);
        }
        if (selector == BALANCE_OF) {
            address account = _addr(args);
            _gas(GAS_BALANCE_OF);
            return _lval(2, balanceOf[account]);
        }
        if (selector == ALLOWANCE) {
            (address owner_, address spender) = _addrAddr(args);
            return _lval(2, allowance[owner_][spender]);
        }
        _burnAll();
    }

    function _move(address spender, address from, address to, uint256 amount, bool useAllowance)
        internal
        returns (bytes memory)
    {
        bool refused = paused || frozen[from] || frozen[to] || balanceOf[from] < amount
            || (useAllowance && allowance[from][spender] < amount);
        if (refused) {
            _gas(GAS_REFUSED);
            _refuse();
        }
        uint256 cost = useAllowance ? GAS_TRANSFER_FROM : (everHeld[to] ? GAS_TRANSFER_EXISTING : GAS_TRANSFER_NEW_HOLDER);
        if (answerFalse) {
            _gas(cost);
            return _lval(3, 0);
        }
        if (useAllowance) allowance[from][spender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        everHeld[to] = true;
        _gas(cost);
        return _lval(3, 1);
    }

    // ---------------------------------------------------------------- strict LVAL v1

    function _header(bytes calldata a, uint16 count) internal pure {
        if (a.length != 7 + 33 * uint256(count)) _burnAll();
        if (bytes5(a[0:5]) != bytes5(0x4c56414c01)) _burnAll();
        if (uint16(bytes2(a[5:7])) != count) _burnAll();
    }

    function _word(bytes calldata a, uint256 i, uint8 tag) internal pure returns (uint256 w) {
        uint256 at = 7 + 33 * i;
        if (uint8(a[at]) != tag) _burnAll();
        w = uint256(bytes32(a[at + 1:at + 33]));
        if (tag == 4 && w >> 160 != 0) _burnAll();
    }

    function _addr(bytes calldata a) internal pure returns (address) {
        _header(a, 1);
        return address(uint160(_word(a, 0, 4)));
    }

    function _addrU256(bytes calldata a) internal pure returns (address, uint256) {
        _header(a, 2);
        return (address(uint160(_word(a, 0, 4))), _word(a, 1, 2));
    }

    function _addrAddr(bytes calldata a) internal pure returns (address, address) {
        _header(a, 2);
        return (address(uint160(_word(a, 0, 4))), address(uint160(_word(a, 1, 4))));
    }

    function _addrAddrU256(bytes calldata a) internal pure returns (address, address, uint256) {
        _header(a, 3);
        return (address(uint160(_word(a, 0, 4))), address(uint160(_word(a, 1, 4))), _word(a, 2, 2));
    }

    function _lval(uint8 tag, uint256 w) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes5(0x4c56414c01), uint16(1), tag, w);
    }

    function _refuse() internal pure {
        assembly {
            revert(0, 0)
        }
    }

    function _burnAll() internal pure {
        assembly {
            invalid()
        }
    }

    function _gas(uint256 amount) internal view {
        if (!realisticGas) return;
        uint256 start = entryGas;
        while (start - gasleft() < amount) {}
    }
}
