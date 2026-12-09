// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../../src/index/IndexPools.sol";
import { IndexShare } from "../../src/index/IndexShare.sol";
import { IndexManager, IndexToken } from "./IndexWorld.sol";

/// @notice Test harness deploying `IndexPools` with a mock manager, sorted tokens and started
/// pools. Reuses `IndexToken` and `IndexManager` from `IndexWorld.sol`.
contract IndexPoolsWorld is Test {
    IndexManager internal liquidity;
    IndexPools internal pools;
    address internal protocol = makeAddr("protocol");
    uint256 internal constant FEE = 3e15;
    uint256 internal constant FAR = type(uint256).max;

    function setUp() public virtual {
        liquidity = new IndexManager();
        liquidity.setManager(address(this));
        pools = new IndexPools(ISzrLiquidity(address(liquidity)), protocol);
    }

    /// Tokens with the given decimals, sorted by address as a pool requires.
    function _tokens(uint8[] memory places) internal returns (address[] memory list) {
        list = new address[](places.length);
        for (uint256 index; index < places.length; index++) {
            list[index] = address(new IndexToken(places[index]));
        }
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

    function _create(
        address[] memory list,
        uint256[] memory weights,
        uint256 fee,
        address hook,
        uint32 gas
    ) internal returns (uint256 id) {
        if (hook != address(0)) pools.setHookApproved(hook, gas);
        id = pools.create("Index", "IDX", list, weights, fee, hook, gas);
    }

    /// Starts pool `id` with `units` whole tokens of each, and `shares` shares.
    function _start(uint256 id, uint256[] memory units, uint256 shares) internal {
        address[] memory list = pools.tokens(id);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            amounts[index] = units[index] * 10 ** IndexToken(list[index]).decimals();
        }
        _fund(address(this), list, amounts);
        pools.start(id, amounts, shares, FAR);
    }

    function _fund(address who, address[] memory list, uint256[] memory amounts) internal {
        for (uint256 index; index < list.length; index++) {
            IndexToken(list[index]).mint(who, amounts[index]);
            vm.prank(who);
            IndexToken(list[index]).approve(address(pools), type(uint256).max);
        }
    }

    function _fundAll(address who, address[] memory list, uint256 amount) internal {
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 index; index < amounts.length; index++) {
            amounts[index] = amount;
        }
        _fund(who, list, amounts);
    }

    /// A started pool of `places.length` tokens with equal whole-token balances.
    function _pool(
        uint8[] memory places,
        uint256[] memory weights,
        uint256 units,
        address hook,
        uint32 gas
    ) internal returns (uint256 id) {
        address[] memory list = _tokens(places);
        id = _create(list, weights, FEE, hook, gas);
        uint256[] memory amounts = new uint256[](places.length);
        for (uint256 index; index < amounts.length; index++) {
            amounts[index] = units;
        }
        _start(id, amounts, 1e24);
        _fundAll(address(this), list, 1e40);
    }

    function _poolWithTokens(
        address[] memory list,
        uint256[] memory weights,
        uint256[] memory units,
        uint256 fee
    ) internal returns (uint256 id) {
        id = _create(list, weights, fee, address(0), 0);
        _start(id, units, 1e24);
        _fundAll(address(this), list, 1e40);
    }

    function _share(uint256 id) internal view returns (IndexShare) {
        return IndexShare(pools.pool(id).share);
    }

    function _pair(uint8 first, uint8 second) internal pure returns (uint8[] memory places) {
        places = new uint8[](2);
        places[0] = first;
        places[1] = second;
    }

    function _weights(uint256 first, uint256 second) internal pure returns (uint256[] memory) {
        uint256[] memory list = new uint256[](2);
        list[0] = first;
        list[1] = second;
        return list;
    }

    function _units(uint256 first, uint256 second) internal pure returns (uint256[] memory) {
        uint256[] memory list = new uint256[](2);
        list[0] = first;
        list[1] = second;
        return list;
    }

    function _equal(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 index; index < count; index++) {
            list[index] = 1e18 / count;
        }
    }

    function _same(uint8 place, uint256 count) internal pure returns (uint8[] memory list) {
        list = new uint8[](count);
        for (uint256 index; index < count; index++) {
            list[index] = place;
        }
    }

    function _none() internal pure returns (address[] memory) {
        return new address[](0);
    }

    function _zeros(uint256 count) internal pure returns (uint256[] memory) {
        return new uint256[](count);
    }

    function _maxes(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 index; index < count; index++) {
            list[index] = FAR;
        }
    }

    function _singleStep(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) internal pure returns (IndexPools.Step[] memory steps) {
        steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amount,
            exactIn: exactIn,
            limit: exactIn ? 0 : FAR
        });
    }

    function _swapSingle(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) internal returns (uint256 amountIn, uint256 amountOut) {
        IndexPools.Step[] memory steps = _singleStep(id, tokenIn, tokenOut, amount, exactIn);
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, address(this), FAR);
        return (ins[0], outs[0]);
    }

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return ERC20(token).balanceOf(who);
    }
}
