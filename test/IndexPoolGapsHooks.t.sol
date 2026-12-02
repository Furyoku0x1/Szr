// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexWorld, MockIndexHook } from "./utils/IndexWorld.sol";

/// An approved hook that refuses with some other four-byte error.
contract OtherErrorHook {
    error Other();

    function beforeSwap(address, address, address) external pure {
        revert Other();
    }

    function afterSwap(address, address, address, uint256, uint256) external { }
}

/// @notice Hook rules that no earlier test held to (mutation pass,
/// `docs/specs/index-test-gaps.md`).
contract IndexPoolGapsHooksTest is IndexWorld {
    uint32 internal constant GAS = 1_000_000;
    /// What the first check asks, from the spec's figures: both hook calls at `GAS × 64 /
    /// 63 + 10,000` each, and 1,400,000 for the swap.
    uint256 internal constant FIRST_CHECK = 2 * (uint256(GAS) * 64 / 63 + 10_000) + 1_400_000;

    function _hooked(MockIndexHook.Mode mode)
        internal
        returns (IndexPool pool, MockIndexHook hook)
    {
        hook = new MockIndexHook();
        pool = _create(_tokens(_same(18, 2)), _equal(2), FEE, address(hook), GAS);
        uint256[] memory units = new uint256[](2);
        units[0] = 1e6;
        units[1] = 1e6;
        _start(pool, units, 1e24);
        _fundAll(address(this), pool, 1e40);
        _fundAll(address(hook), pool, 1e40);
        hook.setPool(pool);
        hook.setMode(mode);
    }

    function _probe(IndexPool pool, bytes memory data, uint256 gas)
        internal
        returns (bool ok, bytes memory reason)
    {
        uint256 snapshot = vm.snapshotState();
        (ok, reason) = address(pool).call{ gas: gas }(data);
        vm.revertToState(snapshot);
    }

    /// The least gas a swap may be sent, found by search.
    function _least(IndexPool pool, bytes memory data) internal returns (uint256 high) {
        uint256 low = 100_000;
        high = 30_000_000;
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            (bool ok,) = _probe(pool, data, middle);
            if (ok) high = middle;
            else low = middle;
        }
    }

    /// With an idle hook and a cheap swap the first check decides, so the least gas is what
    /// it asks plus only the few thousand spent before it. A swap that could run on less is
    /// refused rather than let through.
    function testFirstCheckSetsTheLeastGas() public {
        (IndexPool pool,) = _hooked(MockIndexHook.Mode.Idle);
        address[] memory list = pool.tokens();
        bytes memory data = abi.encodeCall(
            IndexPool.swap, (list[0], list[1], 1e18, true, 0, address(this), FAR)
        );
        uint256 high = _least(pool, data);
        assertGe(high, FIRST_CHECK, "at least what the first check asks");
        assertLe(high, FIRST_CHECK + 10_000, "the first check decides");
        (bool ok, bytes memory reason) = _probe(pool, data, high - 1);
        assertFalse(ok);
        assertEq(bytes4(reason), IndexPool.InsufficientGas.selector);
    }

    /// The hook is told who called, not who is paid.
    function testHookIsToldTheCallerNotTheRecipient() public {
        (IndexPool pool, MockIndexHook hook) = _hooked(MockIndexHook.Mode.Record);
        address[] memory list = pool.tokens();
        address payee = makeAddr("payee");
        pool.swap(list[0], list[1], 1e18, true, 0, payee, FAR);
        (, address before,,,,,) = hook.calls(0);
        (, address later,,,,,) = hook.calls(1);
        assertEq(before, address(this), "beforeSwap");
        assertEq(later, address(this), "afterSwap");
    }

    /// Only the four bytes of `Blocked()` block: any other four-byte error is ignored.
    function testOtherFourByteErrorDoesNotBlock() public {
        address hook = address(new OtherErrorHook());
        IndexPool pool = _create(_tokens(_same(18, 2)), _equal(2), FEE, hook, GAS);
        assertTrue(pool.hookApproved());
        uint256[] memory units = new uint256[](2);
        units[0] = 1e6;
        units[1] = 1e6;
        _start(pool, units, 1e24);
        _fundAll(address(this), pool, 1e40);
        address[] memory list = pool.tokens();
        (, uint256 got) = _swap(pool, list[0], list[1], 1e18, true);
        assertGt(got, 0);
    }
}
