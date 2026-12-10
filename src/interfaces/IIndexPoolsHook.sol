// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice What `IndexPools` calls around every swap that a pool's hook did not make itself.
/// @dev Plain calls, no gas handling:
/// - Any revert from a hook, including running out of gas, reverts the swap. A pool keeps
///   its hook for life, so a hook that always reverts stops that pool's swaps for good.
/// - The pools contract gives a hook no gas guarantee. A hook must not catch its own
///   out-of-gas (or any failure of work it needs) and return cleanly with that work
///   skipped; it must revert.
/// - A caller that wraps `swap` in try/catch should cap the gas it forwards: a failing hook
///   can burn all of it and return large revert data.
/// - `pool(id)` does not report whether a hook is approved; use `isHookApproved(hook)`.
interface IIndexPoolsHook {
    /// Conventional error a hook may revert with to refuse a swap. Any revert from a hook
    /// bubbles up and reverts the swap.
    error Blocked();

    /// Called by the singleton before a swap is priced. `sender` is the swap's caller.
    function beforeSwap(uint256 id, address sender, address tokenIn, address tokenOut) external;

    /// Called by the singleton after a swap is settled.
    function afterSwap(
        uint256 id,
        address sender,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) external;
}
