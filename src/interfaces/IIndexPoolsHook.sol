// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice What `IndexPools` calls around every swap that a pool's hook did not make itself.
interface IIndexPoolsHook {
    /// The one failure an approved hook may use to refuse a swap, from `beforeSwap` only.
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
