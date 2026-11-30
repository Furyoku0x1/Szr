// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { IMetricFactory } from "../interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../interfaces/ISzrModules.sol";
import { IBridgeAdapter } from "./IBridgeAdapter.sol";
import { ITreasuryWeth, TreasuryRoutes } from "./TreasuryRoutes.sol";

/// @notice The protocol's income address on a chain without SZR (docs/specs/remote-treasury.md).
/// It collects the index pools' cut and the arbitrage hook's share, and the manager swaps them
/// into a token a bridge carries and sends them to the SZR treasury on Robinhood Chain.
/// @dev Tokens leave only into a venue during a hop, or to a registered adapter in `bridge`,
/// and `bridge` always names `homeTreasury` and `homeChainId`: no caller picks a recipient.
/// An adapter is trusted, as a hook is: registering one takes effect at once.
contract RemoteTreasury is TreasuryRoutes {
    using CurrencyLibrary for Currency;

    ISzrLiquidity public immutable authority;
    address public immutable homeTreasury;
    uint256 public immutable homeChainId;
    mapping(address adapter => bool) public isAdapter;

    // Marks the unlock that redeems a claim. A swap's unlock data is seven words, this one two.
    bytes32 internal constant REDEEM = keccak256("szr.remoteTreasury.redeem");

    event AdapterSet(address indexed adapter, bool allowed);
    event Converted(
        address indexed tokenIn, uint256 amountIn, address tokenOut, uint256 received
    );
    event ClaimRedeemed(address indexed token, uint256 amount);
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
        address homeTreasury_,
        uint256 homeChainId_
    ) TreasuryRoutes(poolManager_, weth_, metricFactory_, authority_) {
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

    /// @notice Turns the pool-manager claim the arbitrage hook minted here, when it could not
    /// pay its share out, into the token itself. Anyone may call: it pays only this contract.
    /// Currency zero arrives as ETH and is wrapped. A zero balance reverts `ZeroAmount`.
    function redeem(address token) external nonReentrant returns (uint256 amount) {
        bytes memory data = abi.encode(REDEEM, token);
        expected = keccak256(data);
        amount = abi.decode(poolManager.unlock(data), (uint256));
        if (expected != bytes32(0)) revert NotPool();
        if (token == address(0)) ITreasuryWeth(weth).deposit{ value: amount }();
        emit ClaimRedeemed(token, amount);
    }

    function _unlocked(bytes calldata data) internal override returns (bytes memory) {
        if (data.length != 64) return super._unlocked(data);
        (, address token) = abi.decode(data, (bytes32, address));
        Currency currency = Currency.wrap(token);
        uint256 amount = poolManager.balanceOf(address(this), currency.toId());
        if (amount == 0) revert ZeroAmount();
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, address(this), amount);
        return abi.encode(amount);
    }
}
