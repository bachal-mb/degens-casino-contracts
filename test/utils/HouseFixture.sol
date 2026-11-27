// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IDegensHouse} from "../../src/interfaces/IDegensHouse.sol";
import {DegensHouse} from "../../src/DegensHouse.sol";
import {MockLaxGateway} from "../mocks/MockLaxGateway.sol";
import {TestBeacon} from "./TestBeacon.sol";

/// @notice A recipient that refuses native LITHO, etched onto a player's address to make the LITHO house's push fail.
contract RefusingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

/// @notice Shared setup for both house deployments. A test contract picks the mode by overriding `_litho()`.
///         Numbers are the pilot's (SPEC section 1): bounds = the pilot ceiling, limits = launch limits.
abstract contract HouseFixture is Test {
    address internal constant GATEWAY = 0x000000000000000000000000000000000000f000;
    address internal constant LAX_V13 = 0x29147bEbb1C49C3a54aA464137611FE708886df3;
    bytes32 internal constant APPROVE = keccak256("approve(address,u256)");
    uint256 internal constant DRAND_GENESIS = 1727521075;
    uint256 internal constant T0 = 1_795_000_000; // 2026-11-18 07:06:40 UTC

    uint8 internal constant FLIP = 0;
    uint8 internal constant DICE = 1;
    uint8 internal constant ROULETTE = 2;
    uint8 internal constant PLINKO = 3;
    uint8 internal constant SLOTS = 4;
    uint8 internal constant CRASH = 5;

    DegensHouse internal house;
    MockLaxGateway internal gw;
    address internal owner = makeAddr("owner");
    address internal guardian = makeAddr("guardian");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal settler = makeAddr("settler");

    function _litho() internal pure virtual returns (bool);

    function setUp() public virtual {
        vm.warp(T0);
        if (!_litho()) _installGateway();
        house = _deploy(TestBeacon.publicKey(), _bounds(), _launch());
        _fundHouse(_bankroll());
        _give(alice, 100_000 * _unit());
        _give(bob, 100_000 * _unit());
        _approve(alice, type(uint256).max);
        _approve(bob, type(uint256).max);
    }

    // ------------------------------------------------------------ pilot numbers per mode

    /// One whole token in base units, scaled so LITHO numbers are a tenth of LAX's (ticket 17, item 2).
    function _unit() internal pure returns (uint256) {
        return 1 ether;
    }

    function _bounds() internal pure returns (uint256[8] memory b) {
        if (_litho()) {
            b = [uint256(10), 100, 1 ether, 100 ether, 0.01 ether, 0.1 ether, 10 ether, 1_000 ether];
        } else {
            b = [uint256(10), 100, 10 ether, 1_000 ether, 0.1 ether, 1 ether, 100 ether, 10_000 ether];
        }
    }

    function _launch() internal pure returns (uint256[4] memory l) {
        l = _litho() ? [uint256(100), 20 ether, 0.1 ether, 200 ether] : [uint256(100), 200 ether, 1 ether, 2_000 ether];
    }

    function _bankroll() internal pure returns (uint256) {
        return _litho() ? 2_000 ether : 20_000 ether;
    }

    function _minStake() internal pure returns (uint256) {
        return _launch()[2];
    }

    function _maxPayout() internal pure returns (uint256) {
        return _launch()[1];
    }

    // ------------------------------------------------------------ deploy and money

    function _installGateway() internal {
        vm.etch(GATEWAY, type(MockLaxGateway).runtimeCode);
        gw = MockLaxGateway(GATEWAY);
        gw.init(LAX_V13);
    }

    function _deploy(uint256[4] memory pk, uint256[8] memory bounds, uint256[4] memory limits)
        internal
        returns (DegensHouse)
    {
        return new DegensHouse(owner, guardian, _litho() ? address(0) : LAX_V13, pk, bounds, limits);
    }

    /// A direct top-up followed by sync(), the way the vault funds a house (M6).
    function _fundHouse(uint256 amount) internal {
        if (_litho()) {
            vm.deal(address(house), address(house).balance + amount);
        } else {
            gw.mint(address(house), amount);
        }
        house.sync();
    }

    function _give(address who, uint256 amount) internal {
        if (_litho()) vm.deal(who, who.balance + amount);
        else gw.mint(who, amount);
    }

    /// The player's session budget (LAX); nothing to do for LITHO.
    function _approve(address who, uint256 amount) internal {
        if (_litho()) return;
        vm.prank(who);
        gw.call(LAX_V13, APPROVE, _lvalAddrU256(address(house), amount));
    }

    function _balance(address who) internal view returns (uint256) {
        return _litho() ? who.balance : gw.balanceOf(who);
    }

    /// Makes pushes to `who` fail: a LAX freeze, or a LITHO recipient that reverts.
    function _refuse(address who, bool on) internal {
        if (_litho()) vm.etch(who, on ? type(RefusingReceiver).runtimeCode : bytes(""));
        else gw.setFrozen(who, on);
    }

    function _lvalAddrU256(address a, uint256 v) internal pure returns (bytes memory) {
        return abi.encodePacked(bytes5(0x4c56414c01), uint16(2), uint8(4), bytes32(uint256(uint160(a))), uint8(2), v);
    }

    // ------------------------------------------------------------ betting

    function _bet(address who, uint8 game, uint32 choice, uint256 stake, uint8 rounds) internal returns (uint256) {
        return _betFor(who, game, choice, stake, rounds, who, false);
    }

    function _betFor(address who, uint8 game, uint32 choice, uint256 stake, uint8 rounds, address to, bool wo)
        internal
        returns (uint256 id)
    {
        uint256 value = _litho() ? stake * rounds : 0;
        vm.prank(who);
        if (to == who && !wo) id = house.bet{value: value}(game, choice, stake, rounds);
        else id = house.betFor{value: value}(game, choice, stake, rounds, to, wo);
    }

    /// Calldata-free way to expect a bet revert from `who`.
    function _expectBetRevert(address who, uint8 game, uint32 choice, uint256 stake, uint8 rounds, bytes memory err)
        internal
    {
        uint256 value = _litho() ? stake * rounds : 0;
        vm.deal(who, who.balance + value);
        vm.prank(who);
        vm.expectRevert(err);
        house.bet{value: value}(game, choice, stake, rounds);
    }

    // ------------------------------------------------------------ drand

    function _roundAt(uint256 t) internal pure returns (uint64) {
        return uint64((t - DRAND_GENESIS) / 3 + 1);
    }

    function _roundTime(uint64 r) internal pure returns (uint256) {
        return DRAND_GENESIS + (uint256(r) - 1) * 3;
    }

    function _sign(uint64 round) internal view returns (uint256[2] memory) {
        return TestBeacon.sign(round);
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](2);
        (ids[0], ids[1]) = (a, b);
    }

    /// Settles `ids` (all on `round`) from the settler, warping to the round's time if needed.
    function _settle(uint64 round, uint256[] memory ids) internal {
        if (block.timestamp < _roundTime(round)) vm.warp(_roundTime(round));
        uint256[2] memory sig = _sign(round);
        vm.prank(settler);
        house.settle(round, sig, ids);
    }

    function _settleBet(uint256 id) internal {
        _settle(house.getBet(id).targetRound, _ids(id));
    }

    // ------------------------------------------------------------ outcome steering
    // README, "The draw": r_i = uint256(keccak256(abi.encode(s0, s1, betId, i))) % W. The tables come from the
    // house's outcomeTable view, which TablesParity.t.sol checks against check_tables.py.

    function _entryOf(uint256[] memory w, uint256 r) internal pure returns (uint256 k) {
        uint256 acc;
        for (k = 0; k < w.length; k++) {
            acc += w[k];
            if (r < acc) return k;
        }
        revert("r out of range");
    }

    /// The total multiplier (sum over rounds, 1/10,000) the bet `betId` would get if its target round were `round`.
    function _outcome(uint64 round, uint256 betId, uint8 game, uint32 choice, uint8 rounds, bool wo)
        internal
        view
        returns (uint256 total, bytes memory entries)
    {
        (uint256[] memory w, uint256[] memory m) = house.outcomeTable(game, choice, wo);
        uint256 W;
        for (uint256 k = 0; k < w.length; k++) {
            W += w[k];
        }
        uint256[2] memory sig = _sign(round);
        entries = new bytes(rounds);
        for (uint256 i = 0; i < rounds; i++) {
            uint256 r = uint256(keccak256(abi.encode(sig[0], sig[1], betId, i))) % W;
            uint256 k = _entryOf(w, r);
            entries[i] = bytes1(uint8(k));
            total += m[k];
        }
    }

    /// Warps forward, 3 s at a time, until the next bet's target round gives a win (total > 0) or a loss (total == 0).
    function _warpForOutcome(uint8 game, uint32 choice, uint8 rounds, bool wo, bool win) internal {
        uint256 betId = house.nextBetId();
        for (uint256 tries = 0; tries < 200; tries++) {
            (uint256 total,) = _outcome(_roundAt(block.timestamp) + 10, betId, game, choice, rounds, wo);
            if ((total > 0) == win) return;
            vm.warp(block.timestamp + 3);
        }
        revert("no such outcome in 200 rounds");
    }

    /// Places a bet that will win (or lose) and returns its id.
    function _betWithOutcome(address who, uint8 game, uint32 choice, uint256 stake, uint8 rounds, bool win)
        internal
        returns (uint256)
    {
        _warpForOutcome(game, choice, rounds, false, win);
        return _bet(who, game, choice, stake, rounds);
    }
}
