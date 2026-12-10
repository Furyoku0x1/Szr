// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IMetricFactory } from "../interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../interfaces/ISzrModules.sol";
import { IBridgeAdapter } from "./IBridgeAdapter.sol";
import { ITreasuryPools, ITreasuryWeth, TreasuryPoolsRoutes } from "./TreasuryPoolsRoutes.sol";

/// @notice The protocol's income address on a chain without SZR (docs/specs/remote-treasury.md,
/// ported to the shared `IndexPools` per docs/specs/index-pools-integrators.md). It collects the
/// shared index pools' cut and the arbitrage hook's share, and the manager swaps them into a
/// token a bridge carries and sends them to the SZR treasury on Robinhood Chain.
/// @dev Tokens leave only into a venue during a hop, or to a registered adapter in `bridge`,
/// and `bridge` always names `homeTreasury` and `homeChainId`: no caller picks a recipient.
/// Pool shares never leave through `bridge` (`ShareInput`): they must be exited (`exitIndex`) or
/// sold on `IndexPools` so uncollected fees are never carried away. An adapter is trusted, as a
/// hook is: registering one takes effect at once.
contract RemoteTreasury is TreasuryPoolsRoutes {
    ISzrLiquidity public immutable authority;
    address public immutable homeTreasury;
    uint256 public immutable homeChainId;
    mapping(address adapter => bool) public isAdapter;

    event AdapterSet(address indexed adapter, bool allowed);
    event Converted(
        address indexed tokenIn, uint256 amountIn, address tokenOut, uint256 received
    );
    event Bridged(
        address indexed adapter, address indexed token, uint256 amount, uint256 nativeFee
    );

    error NotAdapter();
    error MissingCode();
    error ZeroChain();
    error AdapterKeptFunds();
    error BalanceMismatch();

    constructor(
        ISzrLiquidity authority_,
        IPoolManager poolManager_,
        address weth_,
        IMetricFactory metricFactory_,
        ITreasuryPools pools_,
        address homeTreasury_,
        uint256 homeChainId_
    ) TreasuryPoolsRoutes(poolManager_, weth_, metricFactory_, authority_, pools_) {
        if (address(authority_) == address(0)) revert ZeroAddress();
        if (weth_ == address(0)) revert ZeroAddress();
        if (homeTreasury_ == address(0)) revert ZeroAddress();
        if (homeChainId_ == 0) revert ZeroChain();
        authority = authority_;
        homeTreasury = homeTreasury_;
        homeChainId = homeChainId_;
    }

    /// @notice The chain's `HookAuthority` manager, read live.
    function manager() public view override returns (address) {
        return authority.manager();
    }

    /// @notice Manager only, no delay.
    function setAdapter(address adapter, bool allowed) external {
        if (msg.sender != manager()) revert NotManager();
        if (adapter.code.length == 0) revert MissingCode();
        isAdapter[adapter] = allowed;
        emit AdapterSet(adapter, allowed);
    }

    /// @notice Swaps `amountIn` of `tokenIn` along `route` into the route's last token, which
    /// stays here for `bridge`.
    function convert(
        address tokenIn,
        uint256 amountIn,
        Hop[] calldata route,
        uint256 minimumOut,
        uint256 deadline
    ) external nonReentrant returns (uint256 received) {
        _gate(deadline);
        // Nothing is converted without a hop, and `Converted` must not name idle tokens.
        if (route.length == 0) revert BadRoute();
        address last = route[route.length - 1].tokenOut;
        // A v4 hop may name native ETH, which the treasury holds as WETH.
        if (last == address(0)) last = weth;
        received = _run(tokenIn, amountIn, route, last, minimumOut);
        emit Converted(tokenIn, amountIn, last, received);
    }

    /// @notice Sends `amount` of `token` to the home treasury through `adapter`, with
    /// `nativeFee` of WETH unwrapped and sent along as the bridge's native fee.
    function bridge(
        address adapter,
        address token,
        uint256 amount,
        uint256 nativeFee,
        bytes calldata data,
        uint256 deadline
    ) external nonReentrant {
        _gate(deadline);
        if (!isAdapter[adapter]) revert NotAdapter();
        if (amount == 0) revert ZeroAmount();
        if (token == address(0)) revert ZeroAddress();
        if (pools.idOf(token) != 0) revert ShareInput();
        uint256 before = SafeTransferLib.balanceOf(token, address(this));
        uint256 held = SafeTransferLib.balanceOf(token, adapter);
        if (nativeFee != 0) ITreasuryWeth(weth).withdraw(nativeFee);
        SafeTransferLib.safeTransfer(token, adapter, amount);
        IBridgeAdapter(adapter).bridge{ value: nativeFee }(
            token, amount, homeTreasury, homeChainId, address(this), data
        );
        // The adapter must pass on everything, or anyone could later send it elsewhere.
        if (SafeTransferLib.balanceOf(token, adapter) > held) revert AdapterKeptFunds();
        uint256 spent = amount;
        if (token == weth) spent += nativeFee;
        if (before - SafeTransferLib.balanceOf(token, address(this)) != spent) {
            revert BalanceMismatch();
        }
        emit Bridged(adapter, token, amount, nativeFee);
    }
}
