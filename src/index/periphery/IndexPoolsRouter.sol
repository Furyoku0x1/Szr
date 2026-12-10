// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexPools } from "../pools/IndexPools.sol";

interface IPoolsRouterWeth {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @notice Thin stateless router over the `IndexPools` singleton adding native ETH wrapping
/// and unwrapping, route-level `maxIn` / `minOut` checks with refunds, and multi-step quoting.
/// @dev Spec: `docs/specs/index-pools-router.md`. Holds no tokens, ETH, storage, or standing
/// approvals between calls, and has no owner.
contract IndexPoolsRouter is ReentrancyGuardTransient {
    using SafeTransferLib for address;

    struct Snapshot {
        address resolvedIn;
        uint256 inBefore;
        uint256 outBefore;
        address[] otherTokens;
        uint256[] otherBefore;
        uint256 otherCount;
    }

    IndexPools public immutable pools;
    address public immutable weth;

    error ZeroAddress();
    error InvalidToken();
    error InvalidRecipient();
    error ZeroAmount();
    error InvalidValue();
    error UnexpectedValue();
    error TransferMismatch();
    error ShareInput();
    error Slippage();
    error NotWeth();
    error InvalidPath();
    error RepeatedPool();

    event Swapped(
        address indexed sender,
        address recipient,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );

    constructor(IndexPools pools_, address weth_) {
        if (address(pools_) == address(0)) revert ZeroAddress();
        if (weth_ == address(0)) revert ZeroAddress();
        pools = pools_;
        weth = weth_;
    }

    /// @notice Accepts ETH only from `weth` during unwrapping so plain transfers cannot lock.
    receive() external payable {
        if (msg.sender != weth) revert NotWeth();
    }

    /// @notice Executes `steps` on `pools` using up to `maxIn` of `tokenIn` (or `address(0)`
    /// for native ETH), delivering at least `minOut` of `tokenOut` (or `address(0)` for native
    /// ETH) to `recipient` and refunding unused input to `msg.sender`.
    function swap(
        IndexPools.Step[] calldata steps,
        address tokenIn,
        uint256 maxIn,
        address tokenOut,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountIn, uint256 amountOut) {
        Snapshot memory snap = _prepare(steps, tokenIn, maxIn, tokenOut, recipient);
        _execute(
            steps,
            snap.resolvedIn,
            maxIn,
            tokenOut == address(0) ? address(this) : recipient,
            deadline
        );
        uint256 leftover;
        (amountIn, leftover) = _accountIn(snap.resolvedIn, snap.inBefore, maxIn);
        amountOut = _settleOut(tokenOut, minOut, recipient, snap);
        if (leftover > 0) _refund(tokenIn, leftover);
        emit Swapped(msg.sender, recipient, tokenIn, tokenOut, amountIn, amountOut);
    }

    /// @notice Quotes `steps` sequentially through `pools.quoteSwap`, resolving `CHAIN` from
    /// each preceding step's output. Refuses empty, oversized, or repeated-pool routes.
    function quote(IndexPools.Step[] calldata steps)
        external
        view
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut)
    {
        uint256 stepCount = steps.length;
        if (stepCount == 0) revert InvalidPath();
        if (stepCount > pools.MAX_STEPS()) revert InvalidPath();
        uint256 chain = pools.CHAIN();
        amountsIn = new uint256[](stepCount);
        amountsOut = new uint256[](stepCount);
        for (uint256 i; i < stepCount; i++) {
            IndexPools.Step calldata step = steps[i];
            for (uint256 prev; prev < i; prev++) {
                if (steps[prev].id == step.id) revert RepeatedPool();
            }
            uint256 amount = step.amount;
            if (amount == chain) {
                if (i == 0) revert InvalidPath();
                if (!step.exactIn) revert InvalidPath();
                if (step.tokenIn != steps[i - 1].tokenOut) revert InvalidPath();
                amount = amountsOut[i - 1];
            }
            (amountsIn[i], amountsOut[i]) =
                pools.quoteSwap(step.id, step.tokenIn, step.tokenOut, amount, step.exactIn);
        }
    }

    /// Always use transient storage so the router writes no persistent slots on any chain.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }

    function _prepare(
        IndexPools.Step[] calldata steps,
        address tokenIn,
        uint256 maxIn,
        address tokenOut,
        address recipient
    ) internal returns (Snapshot memory snap) {
        address resolvedIn = _validate(tokenIn, maxIn, tokenOut, recipient);
        snap.resolvedIn = resolvedIn;
        snap.inBefore = resolvedIn.balanceOf(address(this));
        if (tokenIn == address(0)) {
            IPoolsRouterWeth(weth).deposit{ value: maxIn }();
        } else {
            resolvedIn.safeTransferFrom(msg.sender, address(this), maxIn);
            if (resolvedIn.balanceOf(address(this)) != snap.inBefore + maxIn) {
                revert TransferMismatch();
            }
        }
        if (tokenOut == address(0)) {
            snap.outBefore = weth.balanceOf(address(this));
            _snapshotOthers(steps, resolvedIn, snap);
        } else {
            snap.outBefore = tokenOut.balanceOf(recipient);
        }
    }

    function _validate(address tokenIn, uint256 maxIn, address tokenOut, address recipient)
        internal
        view
        returns (address resolvedIn)
    {
        if (recipient == address(0)) revert InvalidRecipient();
        if (recipient == address(this)) revert InvalidRecipient();
        if (recipient == weth) revert InvalidRecipient();
        if (recipient == address(pools)) revert InvalidRecipient();
        resolvedIn = _resolve(tokenIn);
        if (resolvedIn == _resolve(tokenOut)) revert InvalidToken();
        if (maxIn == 0) revert ZeroAmount();
        if (tokenIn == address(0)) {
            if (msg.value != maxIn) revert InvalidValue();
        } else {
            if (msg.value != 0) revert UnexpectedValue();
        }
        if (pools.idOf(resolvedIn) != 0) revert ShareInput();
    }

    function _execute(
        IndexPools.Step[] calldata steps,
        address resolvedIn,
        uint256 maxIn,
        address dest,
        uint256 deadline
    ) internal {
        resolvedIn.safeApproveWithRetry(address(pools), maxIn);
        pools.swap(steps, dest, deadline);
        resolvedIn.safeApprove(address(pools), 0);
    }

    function _snapshotOthers(
        IndexPools.Step[] calldata steps,
        address resolvedIn,
        Snapshot memory snap
    ) internal view {
        uint256 stepCount = steps.length;
        address[] memory list = new address[](stepCount * 2);
        uint256[] memory balances = new uint256[](stepCount * 2);
        uint256 count;
        for (uint256 i; i < stepCount; i++) {
            count = _recordOther(list, balances, count, steps[i].tokenIn, resolvedIn);
            count = _recordOther(list, balances, count, steps[i].tokenOut, resolvedIn);
        }
        snap.otherTokens = list;
        snap.otherBefore = balances;
        snap.otherCount = count;
    }

    function _recordOther(
        address[] memory list,
        uint256[] memory balances,
        uint256 count,
        address token,
        address resolvedIn
    ) internal view returns (uint256) {
        if (token == resolvedIn) return count;
        if (token == weth) return count;
        for (uint256 k; k < count; k++) {
            if (list[k] == token) return count;
        }
        list[count] = token;
        balances[count] = token.balanceOf(address(this));
        return count + 1;
    }

    function _accountIn(address resolvedIn, uint256 inBefore, uint256 maxIn)
        internal
        view
        returns (uint256 amountIn, uint256 leftover)
    {
        uint256 inAfter = resolvedIn.balanceOf(address(this));
        leftover = inAfter - inBefore;
        if (leftover < maxIn) amountIn = maxIn - leftover;
    }

    function _settleOut(
        address tokenOut,
        uint256 minOut,
        address recipient,
        Snapshot memory snap
    ) internal returns (uint256 amountOut) {
        if (tokenOut == address(0)) {
            uint256 wethAfter = weth.balanceOf(address(this));
            if (wethAfter < snap.outBefore) revert Slippage();
            amountOut = wethAfter - snap.outBefore;
            if (amountOut < minOut) revert Slippage();
            _forwardOthers(snap, recipient);
            if (amountOut > 0) _unwrapTo(recipient, amountOut);
            return amountOut;
        }
        uint256 outAfter = tokenOut.balanceOf(recipient);
        if (outAfter < snap.outBefore) revert Slippage();
        amountOut = outAfter - snap.outBefore;
        if (amountOut < minOut) revert Slippage();
    }

    function _forwardOthers(Snapshot memory snap, address recipient) internal {
        for (uint256 i; i < snap.otherCount; i++) {
            address token = snap.otherTokens[i];
            uint256 afterBal = token.balanceOf(address(this));
            if (afterBal > snap.otherBefore[i]) {
                token.safeTransfer(recipient, afterBal - snap.otherBefore[i]);
            }
        }
    }

    function _refund(address tokenIn, uint256 amount) internal {
        if (tokenIn == address(0)) {
            _unwrapTo(msg.sender, amount);
            return;
        }
        tokenIn.safeTransfer(msg.sender, amount);
    }

    function _unwrapTo(address to, uint256 amount) internal {
        IPoolsRouterWeth(weth).withdraw(amount);
        SafeTransferLib.safeTransferETH(to, amount);
    }

    function _resolve(address token) internal view returns (address) {
        return token == address(0) ? weth : token;
    }
}
