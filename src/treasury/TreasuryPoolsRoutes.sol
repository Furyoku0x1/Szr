// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency, CurrencyLibrary } from "v4-core/types/Currency.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { IndexPools } from "../index/pools/IndexPools.sol";
import { IMetricFactory } from "../interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../interfaces/ISzrModules.sol";
import {
    IMetricPool,
    IMetricSwapCallback,
    MetricImmutables
} from "../interfaces/metric/IMetricPool.sol";

interface ITreasuryWeth {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface ITreasuryPools {
    function protocol() external view returns (address);
    function liquidity() external view returns (ISzrLiquidity);
    function idOf(address share) external view returns (uint256);
    function swap(IndexPools.Step[] calldata steps, address recipient, uint256 deadline)
        external
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut);
    function exit(
        uint256 id,
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external;
    function claim(address token) external returns (uint256 amount);
    function collect(uint256 id, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
}

/// @notice The swap routing of the treasury of the shared index pools: up to `MAX_HOPS`
/// exact-in hops over v4, Metric and index pools, each hop's output taken from a source its
/// venue cannot fake (the pool manager's delta for v4, the pool's report for Metric pools of
/// `metricFactory`, and the return of `swap` for pools of `pools`, whose `protocol` is this
/// contract). Balances only back that up (a hop spends at most its input and delivers at least
/// its output), because anyone may pay this contract mid-hop, for example through
/// `payProtocol`. Each hop settles on its own. Native ETH only exists inside a v4 hop; between
/// hops the treasury holds WETH.
/// @dev A copy of `TreasuryRoutes` with the index parts moved to the shared `IndexPools`
/// (`docs/specs/index-pools-integrators.md`, (b) and its 2026-12-10 update).
abstract contract TreasuryPoolsRoutes is ReentrancyGuard, IUnlockCallback, IMetricSwapCallback {
    using CurrencyLibrary for Currency;

    enum Venue {
        V4,
        METRIC,
        INDEX
    }

    struct Hop {
        Venue venue;
        PoolKey key; // V4 only
        address pool; // METRIC and INDEX only
        address tokenOut; // currency zero means native ETH, V4 only
    }

    uint256 public constant MAX_HOPS = 4;

    // Marks the unlock that redeems a claim. A swap's unlock data is seven words (224 bytes),
    // this one two (64), so the length alone tells them apart.
    bytes32 internal constant REDEEM = keccak256("szr.remoteTreasury.redeem");

    IPoolManager public immutable poolManager;
    address public immutable weth;
    IMetricFactory public immutable metricFactory;
    // Checked at construction to name this contract as `protocol`, so that it surely pays its
    // pools' cut to this treasury.
    ITreasuryPools public immutable pools;

    // The hash of the one unlock this contract has opened, and nothing otherwise.
    bytes32 internal transient expected;
    // The one Metric pool whose callback may be answered, while this contract calls it, with
    // the input token it may ask for and how much of it is left.
    address internal transient active;
    address internal transient activeToken;
    bool internal transient activeZeroForOne;
    uint256 internal transient activeLeft;

    event EtherWrapped(uint256 amount);
    event ClaimRedeemed(address indexed token, uint256 amount);

    error NotManager();
    error DeadlinePassed();
    error ZeroAmount();
    error ZeroAddress();
    error TooManyHops();
    error BadRoute();
    error Overspent();
    error BelowMinimum();
    error NotPool();
    error InvalidDelta();
    error TransferMismatch();
    error AboveMaximum();
    error UnknownPool();
    error ShortDelivery();
    error WrongPools();
    error ShareInput();

    constructor(
        IPoolManager poolManager_,
        address weth_,
        IMetricFactory metricFactory_,
        ISzrLiquidity liquidity_,
        ITreasuryPools pools_
    ) {
        if (address(poolManager_) == address(0)) {
            revert ZeroAddress();
        }
        if (address(pools_) == address(0)) revert ZeroAddress();
        // The cut must come here, and the pools' hooks must be approved by this treasury's
        // own manager.
        if (pools_.protocol() != address(this)) revert WrongPools();
        if (address(pools_.liquidity()) != address(liquidity_)) revert WrongPools();
        poolManager = poolManager_;
        weth = weth_;
        metricFactory = metricFactory_;
        pools = pools_;
    }

    /// @dev Anyone may send ETH, for bridges that deliver it without a call. `wrapEther`
    /// turns it into WETH; a v4 hop wraps only what it took, so a donation never counts.
    receive() external payable { }

    /// @notice Wraps all the ETH held, whoever sends it. Not during a hop.
    function wrapEther() external nonReentrant {
        uint256 amount = address(this).balance;
        ITreasuryWeth(weth).deposit{ value: amount }();
        emit EtherWrapped(amount);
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

    /// @notice Collects the fees this contract earned on its shares of pool `id`, for each
    /// listed token. Anyone may call: `collect` pays only its caller, this contract.
    function collectIndex(uint256 id, address[] calldata tokenList)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        return pools.collect(id, tokenList);
    }

    /// @notice Pays this contract the `token` its exits deferred. Anyone may call: `claim`
    /// pays only its caller, this contract.
    function claimIndex(address token) external nonReentrant returns (uint256 amount) {
        return pools.claim(token);
    }

    /// @notice Burns this contract's `shares` of pool `id` for its tokens, paid here, with
    /// `pools.exit`'s own arguments. A share cut cannot always be sold back into the pool that
    /// charged it (its cap on that share's input per swap may bind), and `protocol` never
    /// changes, so the manager can always turn a cut into the pool's tokens this way.
    function exitIndex(
        uint256 id,
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external nonReentrant {
        _gate(deadline);
        pools.exit(id, shares, minOut, deferring, deadline);
    }

    /// @notice The account that runs the treasury, read live from the chain's authority.
    function manager() public view virtual returns (address);

    /// @dev Only the pool manager, and only for the unlock this contract opened.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPool();
        if (keccak256(data) != expected) revert NotPool();
        expected = bytes32(0);
        return _unlocked(data);
    }

    /// @dev What an unlock this contract opened does: redeem a claim or swap.
    function _unlocked(bytes calldata data) internal returns (bytes memory) {
        if (data.length == 64) return _redeemed(data);
        (PoolKey memory key, bool zeroForOne, uint256 amount) =
            abi.decode(data, (PoolKey, bool, uint256));
        return abi.encode(_swapCallback(key, zeroForOne, amount));
    }

    function _redeemed(bytes calldata data) internal returns (bytes memory) {
        (, address token) = abi.decode(data, (bytes32, address));
        Currency currency = Currency.wrap(token);
        uint256 amount = poolManager.balanceOf(address(this), currency.toId());
        if (amount == 0) revert ZeroAmount();
        poolManager.burn(address(this), currency.toId(), amount);
        poolManager.take(currency, address(this), amount);
        return abi.encode(amount);
    }

    /// @dev Only the Metric pool being called may ask, only for its input token, and never
    /// for more than the hop was given.
    function metricOmmSwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        if (msg.sender != active) revert NotPool();
        bool zeroForOne = activeZeroForOne;
        int256 input = zeroForOne ? amount0 : amount1;
        int256 output = zeroForOne ? amount1 : amount0;
        if (output > 0) revert Overspent();
        if (input <= 0) return;
        if (uint256(input) > activeLeft) revert Overspent();
        activeLeft -= uint256(input);
        SafeTransferLib.safeTransfer(activeToken, msg.sender, uint256(input));
    }

    function _gate(uint256 deadline) internal view {
        if (msg.sender != manager()) revert NotManager();
        if (block.timestamp > deadline) revert DeadlinePassed();
    }

    /// @dev Runs the hops, each spending what the last one received, and checks the route
    /// ends in `last` with at least `minimumOut`. Returns what the treasury now holds of it.
    function _run(
        address tokenIn,
        uint256 amountIn,
        Hop[] calldata route,
        address last,
        uint256 minimumOut
    ) internal returns (uint256 held) {
        if (amountIn == 0) revert ZeroAmount();
        if (route.length > MAX_HOPS) revert TooManyHops();
        // Outside a v4 hop the treasury holds only WETH, never native ETH.
        if (tokenIn == address(0)) revert BadRoute();
        address token = tokenIn;
        held = amountIn;
        for (uint256 index; index < route.length; index++) {
            Hop calldata hop = route[index];
            address out = hop.tokenOut;
            if (hop.venue == Venue.V4) {
                if (out == address(0)) out = weth;
            }
            if (out == address(0)) revert BadRoute();
            if (out == token) revert BadRoute();
            held = _hop(hop, token, out, held);
            token = out;
        }
        if (token != last) revert BadRoute();
        if (held < minimumOut) revert BelowMinimum();
    }

    /// @dev One hop. What it got is what the venue authenticates (the pool manager's delta,
    /// Metric's report, the index pool's return), never a balance rise alone: anyone may pay
    /// this contract mid-hop, for example through an index pool's `payProtocol`. The balance
    /// must still have risen by that much, and the token in must not have fallen by more than
    /// the hop was given. ETH a v4 hop leaves behind is wrapped.
    function _hop(Hop calldata hop, address tokenIn, address tokenOut, uint256 amount)
        internal
        returns (uint256 received)
    {
        if (amount > type(uint128).max) revert AboveMaximum();
        // The treasury never hands shares to a venue. On Metric an ERC-20 transfer would carry
        // the treasury's earned fees away; on v4 (a custodian) the fees would stay behind but
        // the treasury would then need a sale route back. Shares leave only through an INDEX
        // hop or `exitIndex`.
        if (hop.venue != Venue.INDEX) {
            if (pools.idOf(tokenIn) != 0) revert ShareInput();
        }
        uint256 inBefore = SafeTransferLib.balanceOf(tokenIn, address(this));
        uint256 outBefore = SafeTransferLib.balanceOf(tokenOut, address(this));
        uint256 ethBefore = address(this).balance;
        if (hop.venue == Venue.V4) received = _v4(hop, tokenIn, amount);
        else if (hop.venue == Venue.METRIC) received = _metric(hop, tokenIn, tokenOut, amount);
        else received = _index(hop, tokenIn, tokenOut, amount);
        uint256 ethAfter = address(this).balance;
        if (ethAfter > ethBefore) ITreasuryWeth(weth).deposit{ value: ethAfter - ethBefore }();
        uint256 inAfter = SafeTransferLib.balanceOf(tokenIn, address(this));
        // Tokens that arrive mid-hop only add to what the treasury holds.
        if (inBefore > inAfter) {
            if (inBefore - inAfter > amount) revert Overspent();
        }
        if (SafeTransferLib.balanceOf(tokenOut, address(this)) < outBefore + received) {
            revert ShortDelivery();
        }
    }

    function _v4(Hop calldata hop, address tokenIn, uint256 amount) internal returns (uint256) {
        bool zeroForOne = _direction(hop, tokenIn);
        Currency currencyIn = zeroForOne ? hop.key.currency0 : hop.key.currency1;
        if (Currency.unwrap(currencyIn) == address(0)) ITreasuryWeth(weth).withdraw(amount);
        bytes memory data = abi.encode(hop.key, zeroForOne, amount);
        expected = keccak256(data);
        bytes memory result = poolManager.unlock(data);
        if (expected != bytes32(0)) revert NotPool();
        return abi.decode(result, (uint256));
    }

    /// @dev Which way the swap goes: the token out must be one currency of the key and the
    /// token in the other, where WETH stands in for native ETH on the treasury's side.
    function _direction(Hop calldata hop, address tokenIn) internal view returns (bool) {
        address zero = Currency.unwrap(hop.key.currency0);
        address one = Currency.unwrap(hop.key.currency1);
        if (hop.tokenOut == one) {
            if (_matches(zero, tokenIn)) return true;
        }
        if (hop.tokenOut == zero) {
            if (_matches(one, tokenIn)) return false;
        }
        revert BadRoute();
    }

    function _matches(address currency, address token) internal view returns (bool) {
        if (currency == token) return true;
        return currency == address(0) && token == weth;
    }

    function _swapCallback(PoolKey memory key, bool zeroForOne, uint256 amount)
        internal
        returns (uint256)
    {
        BalanceDelta delta = poolManager.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        int128 input = zeroForOne ? delta.amount0() : delta.amount1();
        int128 output = zeroForOne ? delta.amount1() : delta.amount0();
        if (input > 0) revert InvalidDelta();
        if (output < 0) revert InvalidDelta();
        uint256 spent = uint256(-int256(input));
        if (spent > amount) revert Overspent();
        // A swap through an empty pool spends nothing and only moves its price.
        if (spent != 0) _pay(zeroForOne ? key.currency0 : key.currency1, spent);
        // The pool manager's own delta is the output, whatever else lands during the swap.
        if (output != 0) {
            poolManager.take(
                zeroForOne ? key.currency1 : key.currency0, address(this), uint128(output)
            );
        }
        return uint128(output);
    }

    function _pay(Currency currency, uint256 amount) internal {
        address asset = Currency.unwrap(currency);
        if (asset == address(0)) {
            if (poolManager.settle{ value: amount }() != amount) revert TransferMismatch();
            return;
        }
        poolManager.sync(currency);
        SafeTransferLib.safeTransfer(asset, address(poolManager), amount);
        if (poolManager.settle() != amount) revert TransferMismatch();
    }

    /// @dev The pool's callback is answered only while this call is open, and with the
    /// widest price limit: the minimum out is the only price protection.
    function _metric(Hop calldata hop, address tokenIn, address tokenOut, uint256 amount)
        internal
        returns (uint256 received)
    {
        if (amount > uint256(uint128(type(int128).max))) revert AboveMaximum();
        // A chain without Metric leaves the factory unset, and then no pool is known.
        if (address(metricFactory) == address(0)) revert UnknownPool();
        if (!metricFactory.isPool(hop.pool)) revert UnknownPool();
        MetricImmutables memory imm = IMetricPool(hop.pool).getImmutables();
        bool zeroForOne = imm.token0 == tokenIn;
        if (zeroForOne) {
            if (imm.token1 != tokenOut) revert BadRoute();
        } else {
            if (imm.token1 != tokenIn) revert BadRoute();
            if (imm.token0 != tokenOut) revert BadRoute();
        }
        active = hop.pool;
        activeToken = tokenIn;
        activeZeroForOne = zeroForOne;
        activeLeft = amount;
        (int128 amount0, int128 amount1) = IMetricPool(hop.pool)
            .swap(
                address(this),
                zeroForOne,
                int128(uint128(amount)),
                zeroForOne ? 0 : type(uint128).max,
                "",
                ""
            );
        active = address(0);
        activeLeft = 0;
        // The pool's report is the output; the balance check in `_hop` backs it.
        int128 output = zeroForOne ? amount1 : amount0;
        if (output < 0) received = uint256(-int256(output));
    }

    /// @dev `hop.pool` is the pool's share. The approval to `pools` is exactly the input and
    /// is set back to zero after the swap. A share input is pulled with that same allowance,
    /// and the pools contract taking shares leaves the treasury's fees with it.
    function _index(Hop calldata hop, address tokenIn, address tokenOut, uint256 amount)
        internal
        returns (uint256 received)
    {
        uint256 id = pools.idOf(hop.pool);
        if (id == 0) revert UnknownPool();
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, amount, true, 0);
        SafeTransferLib.safeApprove(tokenIn, address(pools), amount);
        (, uint256[] memory amountsOut) = pools.swap(steps, address(this), block.timestamp);
        SafeTransferLib.safeApprove(tokenIn, address(pools), 0);
        received = amountsOut[0];
    }
}
