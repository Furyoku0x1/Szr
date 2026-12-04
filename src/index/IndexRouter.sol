// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexPool } from "./IndexPool.sol";
import { IndexPoolFactory } from "./IndexPoolFactory.sol";

interface IRouterWeth {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @notice Stateless router for single-hop and multi-hop swaps across pools created by
/// `IndexPoolFactory`, with optional native ETH wrapping and unwrapping.
/// @dev Spec: `docs/specs/index-router.md`. Holds no tokens or ETH between calls, has no
/// owner, and only interacts with pools verified by `factory.isPool`.
contract IndexRouter is ReentrancyGuard {
    using SafeTransferLib for address;

    struct Hop {
        address pool;
        address tokenOut;
    }

    struct Route {
        Hop[] hops;
        uint256 amount;
    }

    struct HopCall {
        address pool;
        address tokenIn;
        address tokenOut;
        uint256 amount;
        bool exactIn;
        uint256 limit;
        address dest;
        uint256 deadline;
    }

    uint256 public constant MAX_HOPS = 4;
    uint256 public constant MAX_ROUTES = 4;
    IndexPoolFactory public immutable factory;
    address public immutable weth;

    error ZeroAddress();
    error InvalidPath();
    error InvalidToken();
    error UnknownPool();
    error InvalidRecipient();
    error ZeroAmount();
    error Expired();
    error InvalidValue();
    error UnexpectedValue();
    error TransferMismatch();
    error Slippage();
    error NotWeth();

    event Swapped(
        address indexed sender,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        address recipient
    );

    constructor(IndexPoolFactory factory_, address weth_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        if (weth_ == address(0)) revert ZeroAddress();
        factory = factory_;
        weth = weth_;
    }

    /// @notice Accepts ETH only from `weth` during unwrapping so plain transfers cannot lock.
    receive() external payable {
        if (msg.sender != weth) revert NotWeth();
    }

    /// @notice Swaps an exact `amountIn` of `tokenIn` (or `address(0)` for ETH) across `hops`,
    /// delivering at least `minOut` of the final token (or ETH when `address(0)`) to `recipient`.
    function swapExactIn(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountOut) {
        _validateSwap(recipient, amountIn, deadline, hops);
        _checkValue(tokenIn, amountIn);
        _takeInput(tokenIn, amountIn);
        amountOut = _swapExactIn(tokenIn, hops, amountIn, minOut, recipient, deadline);
        if (amountOut < minOut) revert Slippage();
        address finalOut = hops[hops.length - 1].tokenOut;
        if (finalOut == address(0)) _unwrapTo(recipient, amountOut);
        emit Swapped(msg.sender, tokenIn, finalOut, amountIn, amountOut, recipient);
    }

    /// @notice Swaps up to `maxIn` of `tokenIn` (or `address(0)` for ETH) across `hops` to
    /// deliver exactly `amountOut` of the final token to `recipient`, refunding unused input
    /// (and any intermediate surplus) to `msg.sender`.
    function swapExactOut(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountIn) {
        _validateSwap(recipient, amountOut, deadline, hops);
        _checkValue(tokenIn, maxIn);
        _takeInput(tokenIn, maxIn);
        amountIn = _swapExactOutLeg(tokenIn, hops, amountOut, maxIn, recipient, deadline);
        address finalOut = hops[hops.length - 1].tokenOut;
        if (finalOut == address(0)) _unwrapTo(recipient, amountOut);
        if (maxIn > amountIn) _refund(tokenIn, maxIn - amountIn);
        emit Swapped(msg.sender, tokenIn, finalOut, amountIn, amountOut, recipient);
    }

    /// @notice Quotes the output of `swapExactIn` at current pool balances.
    function quoteExactIn(address tokenIn, Hop[] calldata hops, uint256 amountIn)
        external
        view
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        _validatePath(hops);
        return _quoteExactInHops(tokenIn, hops, amountIn);
    }

    /// @notice Quotes the input required by `swapExactOut` at current pool balances.
    function quoteExactOut(address tokenIn, Hop[] calldata hops, uint256 amountOut)
        external
        view
        returns (uint256 amountIn)
    {
        if (amountOut == 0) revert ZeroAmount();
        _validatePath(hops);
        return _quoteExactOutHops(tokenIn, hops, amountOut, 0)[0];
    }

    /// @notice Splits an exact-input swap across mutually pool-disjoint `routes`, delivering at
    /// least `minOut` total of the shared final output token (or ETH) to `recipient`.
    function swapSplitExactIn(
        address tokenIn,
        Route[] calldata routes,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountOut) {
        _validateCommon(recipient, deadline);
        (uint256 totalIn, address finalOut) = _validateSplit(routes);
        _checkValue(tokenIn, totalIn);
        _takeInput(tokenIn, totalIn);
        amountOut = _executeSplitExactIn(tokenIn, routes, recipient, deadline);
        if (amountOut < minOut) revert Slippage();
        if (finalOut == address(0)) _unwrapTo(recipient, amountOut);
        emit Swapped(msg.sender, tokenIn, finalOut, totalIn, amountOut, recipient);
    }

    /// @notice Splits an exact-output swap across mutually pool-disjoint `routes`, spending at
    /// most `maxIn` total of `tokenIn` (or ETH) and refunding unused input after final payout.
    function swapSplitExactOut(
        address tokenIn,
        Route[] calldata routes,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 amountIn) {
        _validateCommon(recipient, deadline);
        (uint256 totalOut, address finalOut) = _validateSplit(routes);
        _checkValue(tokenIn, maxIn);
        _takeInput(tokenIn, maxIn);
        uint256 remaining;
        (amountIn, remaining) =
            _executeSplitExactOut(tokenIn, routes, maxIn, recipient, deadline);
        if (finalOut == address(0)) _unwrapTo(recipient, totalOut);
        if (remaining > 0) _refund(tokenIn, remaining);
        emit Swapped(msg.sender, tokenIn, finalOut, amountIn, totalOut, recipient);
    }

    /// @notice Quotes the aggregate output of `swapSplitExactIn` at current pool balances.
    function quoteSplitExactIn(address tokenIn, Route[] calldata routes)
        external
        view
        returns (uint256 amountOut)
    {
        _validateSplit(routes);
        for (uint256 index; index < routes.length; index++) {
            amountOut += _quoteExactInHops(tokenIn, routes[index].hops, routes[index].amount);
        }
    }

    /// @notice Quotes the aggregate input required by `swapSplitExactOut` at current pool balances.
    function quoteSplitExactOut(address tokenIn, Route[] calldata routes)
        external
        view
        returns (uint256 amountIn)
    {
        _validateSplit(routes);
        for (uint256 index; index < routes.length; index++) {
            amountIn += _quoteExactOutHops(
                tokenIn, routes[index].hops, routes[index].amount, 0
            )[0];
        }
    }

    function _executeSplitExactIn(
        address tokenIn,
        Route[] calldata routes,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountOut) {
        for (uint256 index; index < routes.length; index++) {
            amountOut += _swapExactIn(
                tokenIn, routes[index].hops, routes[index].amount, 0, recipient, deadline
            );
        }
    }

    function _executeSplitExactOut(
        address tokenIn,
        Route[] calldata routes,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountIn, uint256 remaining) {
        remaining = maxIn;
        for (uint256 index; index < routes.length; index++) {
            if (remaining == 0) revert Slippage();
            uint256 legSpent = _swapExactOutLeg(
                tokenIn,
                routes[index].hops,
                routes[index].amount,
                remaining,
                recipient,
                deadline
            );
            amountIn += legSpent;
            remaining -= legSpent;
        }
    }

    function _swapExactOutLeg(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountIn) {
        if (hops.length == 1) {
            return _swapExactOutSingle(tokenIn, hops[0], amountOut, maxIn, recipient, deadline);
        }
        return _swapExactOutMulti(tokenIn, hops, amountOut, maxIn, recipient, deadline);
    }

    function _swapExactIn(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountOut) {
        address currentToken = _resolve(tokenIn);
        amountOut = amountIn;
        uint256 last = hops.length - 1;
        for (uint256 index; index <= last; index++) {
            address dest = _hopDest(index == last, hops[index].tokenOut, recipient);
            uint256 limit = index == last ? minOut : 0;
            (currentToken, amountOut) =
                _swapExactInStep(currentToken, hops[index], amountOut, limit, dest, deadline);
        }
    }

    function _swapExactInStep(
        address tokenIn,
        Hop calldata hop,
        uint256 amountIn,
        uint256 minOut,
        address dest,
        uint256 deadline
    ) internal returns (address nextToken, uint256 amountOut) {
        nextToken = _resolve(hop.tokenOut);
        HopCall memory hopCall;
        hopCall.pool = hop.pool;
        hopCall.tokenIn = tokenIn;
        hopCall.tokenOut = nextToken;
        hopCall.amount = amountIn;
        hopCall.exactIn = true;
        hopCall.limit = minOut;
        hopCall.dest = dest;
        hopCall.deadline = deadline;
        (, amountOut) = _swapHop(hopCall);
    }

    function _swapExactOutSingle(
        address tokenIn,
        Hop calldata hop,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountIn) {
        HopCall memory hopCall = HopCall({
            pool: hop.pool,
            tokenIn: _resolve(tokenIn),
            tokenOut: _resolve(hop.tokenOut),
            amount: amountOut,
            exactIn: false,
            limit: maxIn,
            dest: _hopDest(true, hop.tokenOut, recipient),
            deadline: deadline
        });
        (amountIn,) = _swapHop(hopCall);
    }

    function _swapExactOutMulti(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) internal returns (uint256 amountIn) {
        // Skip quoting hop 0 so a hooked first pool can improve its price in `beforeSwap`;
        // hop 0's `limit = maxIn` enforces the caller's cap directly on execution.
        uint256[] memory amounts = _quoteExactOutHops(tokenIn, hops, amountOut, 1);
        amountIn = _swapExactOutFirst(tokenIn, hops[0], amounts[1], maxIn, deadline);
        _swapExactOutRest(hops, amounts, recipient, deadline);
    }

    function _swapExactOutFirst(
        address tokenIn,
        Hop calldata hop,
        uint256 amountOut,
        uint256 maxIn,
        uint256 deadline
    ) internal returns (uint256 amountIn) {
        HopCall memory hopCall;
        hopCall.pool = hop.pool;
        hopCall.tokenIn = _resolve(tokenIn);
        hopCall.tokenOut = hop.tokenOut;
        hopCall.amount = amountOut;
        hopCall.exactIn = false;
        hopCall.limit = maxIn;
        hopCall.dest = address(this);
        hopCall.deadline = deadline;
        (amountIn,) = _swapHop(hopCall);
    }

    function _swapExactOutRest(
        Hop[] calldata hops,
        uint256[] memory amounts,
        address recipient,
        uint256 deadline
    ) internal {
        uint256 last = hops.length - 1;
        for (uint256 index = 1; index <= last; index++) {
            address dest = _hopDest(index == last, hops[index].tokenOut, recipient);
            _swapExactOutStep(
                hops[index - 1].tokenOut,
                hops[index],
                amounts[index + 1],
                amounts[index],
                dest,
                deadline
            );
        }
    }

    function _swapExactOutStep(
        address hopIn,
        Hop calldata hop,
        uint256 amountOut,
        uint256 limitIn,
        address dest,
        uint256 deadline
    ) internal {
        HopCall memory hopCall = HopCall({
            pool: hop.pool,
            tokenIn: hopIn,
            tokenOut: _resolve(hop.tokenOut),
            amount: amountOut,
            exactIn: false,
            limit: limitIn,
            dest: dest,
            deadline: deadline
        });
        (uint256 spent,) = _swapHop(hopCall);
        if (limitIn > spent) hopIn.safeTransfer(msg.sender, limitIn - spent);
    }

    function _quoteExactInHops(address tokenIn, Hop[] calldata hops, uint256 amountIn)
        internal
        view
        returns (uint256 currentAmount)
    {
        address currentToken = _resolve(tokenIn);
        currentAmount = amountIn;
        for (uint256 index; index < hops.length; index++) {
            address nextToken = _resolve(hops[index].tokenOut);
            (, currentAmount) = IndexPool(hops[index].pool)
                .quoteSwap(currentToken, nextToken, currentAmount, true);
            currentToken = nextToken;
        }
    }

    function _quoteExactOutHops(
        address tokenIn,
        Hop[] calldata hops,
        uint256 amountOut,
        uint256 stop
    ) internal view returns (uint256[] memory amounts) {
        uint256 count = hops.length;
        amounts = new uint256[](count + 1);
        amounts[count] = amountOut;
        for (uint256 index = count; index > stop; index--) {
            uint256 at = index - 1;
            address hopIn = at == 0 ? _resolve(tokenIn) : hops[at - 1].tokenOut;
            address hopOut = _resolve(hops[at].tokenOut);
            (amounts[at],) =
                IndexPool(hops[at].pool).quoteSwap(hopIn, hopOut, amounts[index], false);
        }
    }

    function _swapHop(HopCall memory hopCall)
        internal
        returns (uint256 spent, uint256 received)
    {
        uint256 spendLimit = hopCall.exactIn ? hopCall.amount : hopCall.limit;
        hopCall.tokenIn.safeApproveWithRetry(hopCall.pool, spendLimit);
        (spent, received) = IndexPool(hopCall.pool)
            .swap(
                hopCall.tokenIn,
                hopCall.tokenOut,
                hopCall.amount,
                hopCall.exactIn,
                hopCall.limit,
                hopCall.dest,
                hopCall.deadline
            );
        // Clear any leftover allowance immediately so pools hold no standing spend right.
        hopCall.tokenIn.safeApprove(hopCall.pool, 0);
    }

    function _validateCommon(address recipient, uint256 deadline) internal view {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidRecipient();
        if (recipient == address(this)) revert InvalidRecipient();
        if (recipient == weth) revert InvalidRecipient();
    }

    function _validateSwap(
        address recipient,
        uint256 amount,
        uint256 deadline,
        Hop[] calldata hops
    ) internal view {
        _validateCommon(recipient, deadline);
        if (amount == 0) revert ZeroAmount();
        _validatePath(hops);
    }

    function _validateSplit(Route[] calldata routes)
        internal
        view
        returns (uint256 totalAmount, address finalOut)
    {
        uint256 routeCount = routes.length;
        if (routeCount == 0) revert InvalidPath();
        if (routeCount > MAX_ROUTES) revert InvalidPath();
        address[16] memory seen;
        uint256 seenCount;
        for (uint256 index; index < routeCount; index++) {
            uint256 legAmount = routes[index].amount;
            if (legAmount == 0) revert ZeroAmount();
            totalAmount += legAmount;
            Hop[] calldata hops = routes[index].hops;
            uint256 hopCount = hops.length;
            if (hopCount == 0) revert InvalidPath();
            if (hopCount > MAX_HOPS) revert InvalidPath();
            address legOut = hops[hopCount - 1].tokenOut;
            if (index == 0) {
                finalOut = legOut;
            } else {
                if (legOut != finalOut) revert InvalidToken();
            }
            seenCount = _validateSplitHops(hops, seen, seenCount);
        }
    }

    function _validateSplitHops(Hop[] calldata hops, address[16] memory seen, uint256 seenCount)
        internal
        view
        returns (uint256)
    {
        uint256 hopCount = hops.length;
        for (uint256 index; index < hopCount; index++) {
            address pool = hops[index].pool;
            for (uint256 prev; prev < seenCount; prev++) {
                if (seen[prev] == pool) revert InvalidPath();
            }
            if (!factory.isPool(pool)) revert UnknownPool();
            seen[seenCount] = pool;
            seenCount++;
            if (index + 1 < hopCount) {
                if (hops[index].tokenOut == address(0)) revert InvalidToken();
            }
        }
        return seenCount;
    }

    function _validatePath(Hop[] calldata hops) internal view {
        uint256 count = hops.length;
        if (count == 0) revert InvalidPath();
        if (count > MAX_HOPS) revert InvalidPath();
        for (uint256 index; index < count; index++) {
            address pool = hops[index].pool;
            for (uint256 prev; prev < index; prev++) {
                if (hops[prev].pool == pool) revert InvalidPath();
            }
            if (!factory.isPool(pool)) revert UnknownPool();
            if (index + 1 < count) {
                if (hops[index].tokenOut == address(0)) revert InvalidToken();
            }
        }
    }

    function _checkValue(address tokenIn, uint256 expected) internal view {
        if (tokenIn == address(0)) {
            if (msg.value != expected) revert InvalidValue();
            return;
        }
        if (msg.value != 0) revert UnexpectedValue();
    }

    function _takeInput(address tokenIn, uint256 amount) internal {
        if (amount == 0) return;
        if (tokenIn == address(0)) {
            IRouterWeth(weth).deposit{ value: amount }();
            return;
        }
        uint256 before = tokenIn.balanceOf(address(this));
        tokenIn.safeTransferFrom(msg.sender, address(this), amount);
        if (tokenIn.balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    function _refund(address tokenIn, uint256 amount) internal {
        if (tokenIn == address(0)) {
            _unwrapTo(msg.sender, amount);
            return;
        }
        tokenIn.safeTransfer(msg.sender, amount);
    }

    function _unwrapTo(address to, uint256 amount) internal {
        IRouterWeth(weth).withdraw(amount);
        SafeTransferLib.safeTransferETH(to, amount);
    }

    function _resolve(address token) internal view returns (address) {
        return token == address(0) ? weth : token;
    }

    function _hopDest(bool isLast, address rawOut, address recipient)
        internal
        view
        returns (address)
    {
        if (!isLast) return address(this);
        if (rawOut == address(0)) return address(this);
        return recipient;
    }
}
