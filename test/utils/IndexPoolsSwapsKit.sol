// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexToken } from "./IndexWorld.sol";
import { IndexPoolsWorld } from "./IndexPoolsWorld.sol";

/// @notice Order in which the tokens moved, shared by every `KitToken` pointed at it.
contract KitLog {
    struct Entry {
        address token;
        address from;
        address to;
    }

    Entry[] internal entries;

    function push(address token, address from, address to) external {
        entries.push(Entry(token, from, to));
    }

    function count() external view returns (uint256) {
        return entries.length;
    }

    function at(uint256 index) external view returns (Entry memory) {
        return entries[index];
    }
}

/// @notice A token that records each transfer in a `KitLog` and lets its issuer burn from any
/// holder, as a blocklisting or clawback token would.
contract KitToken is ERC20 {
    uint8 internal immutable places;
    KitLog internal immutable log;

    constructor(uint8 places_, KitLog log_) {
        places = places_;
        log = log_;
    }

    function name() public pure override returns (string memory) {
        return "Kit token";
    }

    function symbol() public pure override returns (string memory) {
        return "KIT";
    }

    function decimals() public view override returns (uint8) {
        return places;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burnFrom(address who, uint256 amount) external {
        _burn(who, amount);
    }

    function _beforeTokenTransfer(address from, address to, uint256) internal override {
        if (from == address(0)) return;
        if (to == address(0)) return;
        if (address(log) == address(0)) return;
        log.push(address(this), from, to);
    }
}

/// @notice Helpers shared by the swap, safety and outflow suites of `IndexPools`.
abstract contract IndexPoolsSwapsKit is IndexPoolsWorld {
    address internal bob = makeAddr("bob");
    address internal alice = makeAddr("alice");

    /// `count` equal weights that sum to exactly 1e18, the last taking the remainder.
    function _even(uint256 count) internal pure returns (uint256[] memory list) {
        list = _equal(count);
        list[count - 1] += 1e18 - (1e18 / count) * count;
    }

    function _flat(uint256 count, uint256 units) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 index; index < count; index++) {
            list[index] = units;
        }
    }

    /// A started pool over `list` with `units` whole tokens of each and equal weights.
    function _evenPool(address[] memory list, uint256 units) internal returns (uint256) {
        return _poolWithTokens(list, _even(list.length), _flat(list.length, units), FEE);
    }

    /// A started pool of two tokens at raw amounts, for balances no whole-token figure fits.
    function _rawPool(address[] memory list, uint256[] memory raw, uint256 shares)
        internal
        returns (uint256 id)
    {
        id = _create(list, _even(list.length), FEE, address(0), 0);
        _fund(address(this), list, raw);
        pools.start(id, raw, shares, FAR);
        _fundAll(address(this), list, 1e40);
    }

    function _kits(uint8[] memory places, KitLog log) internal returns (address[] memory list) {
        list = new address[](places.length);
        for (uint256 index; index < places.length; index++) {
            list[index] = address(new KitToken(places[index], log));
        }
        _sort(list);
    }

    function _sort(address[] memory list) internal pure {
        for (uint256 index = 1; index < list.length; index++) {
            address moving = list[index];
            uint256 at = index;
            while (at > 0) {
                if (list[at - 1] < moving) break;
                list[at] = list[at - 1];
                at--;
            }
            list[at] = moving;
        }
    }

    function _mint(address token, address who, uint256 amount) internal {
        KitToken(token).mint(who, amount);
        vm.prank(who);
        KitToken(token).approve(address(pools), type(uint256).max);
    }

    function _pairOf(address first, address second) internal pure returns (address[] memory) {
        address[] memory list = new address[](2);
        list[0] = first;
        list[1] = second;
        return list;
    }

    function _step(uint256 id, address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        internal
        pure
        returns (IndexPools.Step memory)
    {
        return IndexPools.Step(id, tokenIn, tokenOut, amount, exactIn, exactIn ? 0 : FAR);
    }

    function _one(IndexPools.Step memory step)
        internal
        pure
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](1);
        steps[0] = step;
    }

    function _two(IndexPools.Step memory first, IndexPools.Step memory second)
        internal
        pure
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](2);
        steps[0] = first;
        steps[1] = second;
    }

    function _run(IndexPools.Step[] memory steps, address recipient)
        internal
        returns (uint256[] memory ins, uint256[] memory outs)
    {
        return pools.swap(steps, recipient, FAR);
    }

    function _stored(uint256 id, address token) internal view returns (uint256) {
        address[] memory list = pools.tokens(id);
        for (uint256 index; index < list.length; index++) {
            if (list[index] == token) return pools.balances(id)[index];
        }
        revert("token");
    }

    function _inPool(uint256 id, address token) internal view returns (bool) {
        address[] memory list = pools.tokens(id);
        for (uint256 index; index < list.length; index++) {
            if (list[index] == token) return true;
        }
        return false;
    }

    /// Invariant 1 for `token`: what every pool records, the protocol's cut and the listed
    /// holders' deferred exits are all inside the contract's balance.
    function _assertSolvent(address token, address[] memory holders) internal view {
        uint256 recorded = pools.owed(token);
        for (uint256 id = 1; id <= pools.poolCount(); id++) {
            if (!_inPool(id, token)) continue;
            recorded += _stored(id, token) + pools.unreleased(id, token);
        }
        for (uint256 at; at < holders.length; at++) {
            recorded += pools.deferred(holders[at], token);
        }
        assertGe(_balanceOf(token, address(pools)), recorded, "solvent");
    }

    /// Every pool's balances, flattened, to compare before and after a call elsewhere.
    function _allStored(address token) internal view returns (uint256[] memory result) {
        uint256 count = pools.poolCount();
        result = new uint256[](count + 1);
        for (uint256 id = 1; id <= count; id++) {
            if (_inPool(id, token)) result[id] = _stored(id, token);
        }
    }

    function _quote(uint256 id, address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        internal
        view
        returns (uint256 amountIn, uint256 amountOut)
    {
        return pools.quoteSwap(id, tokenIn, tokenOut, amount, exactIn);
    }

    function _selector(bytes memory reason) internal pure returns (bytes4 found) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            found := mload(add(reason, 0x20))
        }
    }
}
