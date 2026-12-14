// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexToken } from "../utils/IndexWorld.sol";
import { IIndexPools, IndexPoolsWorld } from "../utils/IndexPoolsWorld.sol";
import { PoolsHook } from "../utils/IndexPoolsHookMocks.sol";

/// @notice Audit of hooks, the lock, nested pools and hostile tokens at e2c7333. Each test
/// proves an attack fails.
contract AuditHooksTest is IndexPoolsWorld {
    /// The singleton overrides Solady's modifiers with an always-transient lock, so the guard
    /// holds on Robinhood Chain (4663) too, including the venue entry points added since the
    /// last review. A reentrant token is pulled mid-swap and tries each one.
    function testAttackFails_LockHoldsOnChain4663ForVenueEntryPoints() public {
        vm.chainId(4663);
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(1000, 1000), FEE);
        address[] memory feeList = new address[](1);
        feeList[0] = list[0];
        bytes[] memory calls = new bytes[](6);
        calls[0] = abi.encodeCall(IIndexPools.registerVenue, (address(this), address(1)));
        calls[1] = abi.encodeCall(IIndexPools.collectFor, (id, address(this), feeList));
        calls[2] = abi.encodeCall(IIndexPools.toProtocol, (id, address(this), feeList));
        calls[3] = abi.encodeCall(IIndexPools.collect, (id, feeList));
        calls[4] = abi.encodeCall(IIndexPools.totalSupply, (id));
        calls[5] = abi.encodeCall(IIndexPools.quoteSwap, (id, list[0], list[1], 1e18, true));
        for (uint256 i; i < calls.length; i++) {
            IndexToken(list[0]).setReenter(address(pools), calls[i]);
            _swapSingle(id, list[0], list[1], 1e18, true);
            assertEq(IndexToken(list[0]).reenterTarget(), address(0), "reentry ran");
            assertFalse(IndexToken(list[0]).reenterOk(), "reentry must fail");
            assertEq(
                bytes4(IndexToken(list[0]).reenterResult()),
                ReentrancyGuardTransient.Reentrancy.selector,
                "lock"
            );
        }
    }

    /// An inner pool whose hook reverts every call cannot block or be reached by trades of an
    /// outer pool that holds its share: share moves call no hook of the inner pool.
    function testAttackFails_HostileInnerHookNotReachedByOuterTrades() public {
        PoolsHook hook = new PoolsHook(pools);
        address[] memory innerList = _tokens(_pair(18, 18));
        uint256 idB = _create(innerList, _equal(2), FEE, address(hook), 0);
        _start(idB, _units(1000, 1000), 1e24);
        hook.setMode(PoolsHook.Mode.Revert);
        address shareB = pools.pool(idB).share;
        address other = address(new IndexToken(18));
        address[] memory outer = new address[](2);
        outer[0] = shareB < other ? shareB : other;
        outer[1] = shareB < other ? other : shareB;
        uint256 idA = pools.create("A", "A", outer, _equal(2), FEE, address(0));
        IndexToken(other).mint(address(this), 1e40);
        IndexToken(other).approve(address(pools), type(uint256).max);
        _share(idB).approve(address(pools), type(uint256).max);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        pools.start(idA, amounts, 1e24, FAR);
        IndexPools.Step[] memory steps = _singleStep(idA, other, shareB, 1e18, true);
        (, uint256[] memory outs) = pools.swap(steps, address(this), FAR);
        assertGt(outs[0], 0, "outer traded");
        steps = _singleStep(idB, innerList[0], innerList[1], 1e18, true);
        vm.expectRevert();
        pools.swap(steps, address(this), FAR);
    }
}
