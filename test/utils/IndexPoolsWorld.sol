// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IndexMath } from "../../src/index/IndexMath.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexManager, IndexToken } from "./IndexWorld.sol";

/// @notice Full combined ABI exposed at the `IndexPools` address (main + `IndexPoolsAux`).
interface IIndexPools {
    function MIN_TOKENS() external view returns (uint256);
    function MAX_TOKENS() external view returns (uint256);
    function MIN_WEIGHT() external view returns (uint256);
    function MIN_SWAP_FEE() external view returns (uint256);
    function MAX_SWAP_FEE() external view returns (uint256);
    function MAX_IN_RATIO() external view returns (uint256);
    function MAX_OUT_RATIO() external view returns (uint256);
    function MIN_TRADE() external view returns (uint256);
    function MIN_BALANCE() external view returns (uint256);
    function DEAD_SHARES() external view returns (uint256);
    function PROTOCOL_CUT_BPS() external view returns (uint256);
    function DONATION_CUT_BPS() external view returns (uint256);
    function DONATION_RELEASE() external view returns (uint256);
    function MAX_HOOK_GAS() external view returns (uint256);
    function MIN_START_SHARES() external view returns (uint256);
    function MIN_START_INDEX() external view returns (uint256);
    function OUTFLOW_WINDOW() external view returns (uint256);
    function OUTFLOW_FLOOR() external view returns (uint256);
    function HOOK_CALL_GAS() external view returns (uint256);
    function CALLS_GAS() external view returns (uint256);
    function MAX_STEPS() external view returns (uint256);
    function CHAIN() external view returns (uint256);
    function DEAD() external view returns (address);

    function aux() external view returns (address);
    function liquidity() external view returns (ISzrLiquidity);
    function protocol() external view returns (address);
    function shareImplementation() external view returns (address);
    function poolCount() external view returns (uint256);
    function openHooks() external view returns (bool);
    function approvedHookGas(address hook) external view returns (uint32);
    function owed(address token) external view returns (uint256);
    function deferred(address holder, address token) external view returns (uint256);
    function idOf(address share) external view returns (uint256);

    function setHookApproved(address hook, uint32 gas) external;
    function setOpenHooks(bool open) external;
    function create(
        string calldata name,
        string calldata symbol,
        address[] calldata tokens_,
        uint256[] calldata weights_,
        uint256 swapFee,
        address hook,
        uint32 hookGas
    ) external returns (uint256 id);
    function start(uint256 id, uint256[] calldata amounts, uint256 shares, uint256 deadline)
        external;
    function join(uint256 id, uint256 shares, uint256[] calldata maxIn, uint256 deadline)
        external;
    function exit(
        uint256 id,
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external;
    function claim(address token) external returns (uint256 amount);
    function claim(address token, address recipient) external returns (uint256 amount);
    function swap(IndexPools.Step[] calldata steps, address recipient, uint256 deadline)
        external
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut);
    function payProtocol(address token) external returns (uint256 paid);
    function donate(uint256 id, address token, uint256 amount) external;
    function collect(uint256 id, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
    function shareMoved(
        address from,
        uint256 fromBalance,
        address to,
        uint256 toBalance,
        uint256 amount
    ) external;

    function pool(uint256 id) external view returns (IndexPoolsState.PoolInfo memory info);
    function totalSupply(uint256 id) external view returns (uint256);
    function tokens(uint256 id) external view returns (address[] memory list);
    function weights(uint256 id) external view returns (uint256[] memory list);
    function balances(uint256 id) external view returns (uint256[] memory result);
    function unreleased(uint256 id, address token) external view returns (uint256);
    function quoteSwap(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) external view returns (uint256 amountIn, uint256 amountOut);
    function previewJoin(uint256 id, uint256 shares)
        external
        view
        returns (uint256[] memory amounts);
    function previewExit(uint256 id, uint256 shares)
        external
        view
        returns (uint256[] memory amounts);
    function feesPerShare(uint256 id, address token) external view returns (uint256);
    function earned(uint256 id, address holder) external view returns (uint256[] memory amounts);

    function isCustodian(address who) external view returns (bool);
    function collectorOf(address custodian)
        external
        view
        returns (address collector, address pending, uint256 activeAt);
    function proposeCollector(address custodian, address collector) external;
    function activateCollector(address custodian) external;
    function cancelCollector(address custodian) external;
    function revokeCollector(address custodian) external;
    function collectFor(uint256 id, address custodian, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
    function giveBack(uint256 id, address custodian, address[] calldata tokenList) external;
}

/// @notice Test harness deploying `IndexPools` with a mock manager, sorted tokens and started
/// pools. Reuses `IndexToken` and `IndexManager` from `IndexWorld.sol`.
contract IndexPoolsWorld is Test {
    IndexManager internal liquidity;
    IndexPoolsAux internal poolsAux;
    IIndexPools internal pools;
    address internal protocol = makeAddr("protocol");
    uint256 internal constant FEE = 3e15;
    uint256 internal constant FAR = type(uint256).max;

    function setUp() public virtual {
        liquidity = new IndexManager();
        liquidity.setManager(address(this));
        _deployPools(new address[](0), new address[](0));
    }

    /// Deploys a fresh singleton with the given custodians and initial collectors (zero for
    /// none), replacing `pools` and `poolsAux`.
    function _deployPools(address[] memory custodians, address[] memory collectors) internal {
        // Deploy Aux from a separate address so `address(this)`'s CREATE nonce stays unchanged
        // for tests whose sorted token pairs depend on deterministic deployment addresses.
        vm.prank(makeAddr("auxDeployer"));
        poolsAux = new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, custodians);
        pools = IIndexPools(
            address(
                new IndexPools(
                    ISzrLiquidity(address(liquidity)),
                    protocol,
                    poolsAux,
                    custodians,
                    collectors
                )
            )
        );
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

    /// Computes the pool's invariant per share (WAD), matching `IndexPools._growthIndex`.
    function _growthIndex(uint256 id) internal view returns (uint256 value) {
        address[] memory list = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        uint256[] memory w = pools.weights(id);
        uint256 supply = pools.totalSupply(id);
        value = 1e18;
        for (uint256 index; index < list.length; index++) {
            uint256 scale = 10 ** (18 - ERC20(list[index]).decimals());
            value = FixedPointMathLib.mulWad(
                value, IndexMath.powDown(bals[index] * scale, w[index])
            );
        }
        return FixedPointMathLib.divWad(value, supply);
    }
}
