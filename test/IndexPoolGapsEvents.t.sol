// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @notice The pool's and the factory's events, and the protocol payment of nothing
/// (mutation pass, `docs/specs/index-test-gaps.md`).
contract IndexPoolGapsEventsTest is IndexWorld {
    function testSwapEmits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        (uint256 paid, uint256 got) = pool.quoteSwap(list[0], list[1], 1e21, true);
        vm.expectEmit(address(pool));
        emit IndexPool.Swapped(address(this), list[0], list[1], paid, got, FEE);
        _swap(pool, list[0], list[1], 1e21, true);
    }

    function testDonateEmits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        vm.expectEmit(address(pool));
        emit IndexPool.Donated(address(this), list[1], 1e21, 3e20);
        pool.donate(list[1], 1e21);
    }

    function testPayProtocolEmits() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        pool.donate(list[0], 1e21);
        vm.expectEmit(address(pool));
        emit IndexPool.ProtocolPaid(list[0], 3e20);
        pool.payProtocol(list[0]);
    }

    /// Nothing owed calls no token and says nothing, so a paused token is no obstacle.
    function testPayingNothingCallsNoToken() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        IndexToken(list[0]).setPaused(true);
        vm.recordLogs();
        assertEq(pool.payProtocol(list[0]), 0);
        assertEq(vm.getRecordedLogs().length, 0, "no event");
    }

    function testFactoryEmits() public {
        address[] memory list = _tokens(_same(18, 2));
        address hook = makeAddr("hook");
        vm.expectEmit(address(factory));
        emit IndexPoolFactory.HookApproved(hook, 5000);
        factory.setHookApproved(hook, 5000);
        vm.expectEmit(address(factory));
        emit IndexPoolFactory.OpenHooksSet(true);
        factory.setOpenHooks(true);
        vm.expectEmit(false, true, true, true, address(factory));
        emit IndexPoolFactory.PoolCreated(address(0), address(this), hook, true);
        factory.create("I", "I", list, _equal(2), FEE, hook, 0);
    }

    function testFactoryRefusesZeroAddresses() public {
        vm.expectRevert(IndexPoolFactory.ZeroAddress.selector);
        new IndexPoolFactory(ISzrLiquidity(address(0)), protocol);
        vm.expectRevert(IndexPoolFactory.ZeroAddress.selector);
        new IndexPoolFactory(ISzrLiquidity(address(liquidity)), address(0));
        vm.expectRevert(IndexPoolFactory.ZeroAddress.selector);
        factory.setHookApproved(address(0), 5000);
    }

    function testDonateRefusesZero() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        vm.expectRevert(IndexPool.ZeroAmount.selector);
        pool.donate(list[0], 0);
    }
}
