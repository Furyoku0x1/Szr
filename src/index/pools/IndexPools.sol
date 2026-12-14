// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IIndexPoolsHook } from "../../interfaces/IIndexPoolsHook.sol";
import { IIndexVenueAdapter } from "../../interfaces/IIndexVenueAdapter.sol";
import { ISzrLiquidity } from "../../interfaces/ISzrModules.sol";
import { IndexMath } from "../IndexMath.sol";
import { IndexShare } from "./IndexShare.sol";
import { IndexPoolsState } from "./IndexPoolsState.sol";
import { IndexPoolsAux } from "./IndexPoolsAux.sol";

/// @notice Singleton contract holding every weighted index pool, sharing custody and net
/// settlement while keeping each pool's reserves, weights, fee, outflow limit and claimable
/// fees isolated.
/// @dev Spec: `docs/specs/index-singleton.md` and `docs/specs/index-nested.md` Part 1. The
/// swap path, hooks, pricing, outflow, `quoteSwap`, `shareMoved`, `totalSupply` and public
/// getters run directly here; pool creation, lifecycle, liquidity, fees, admin and the other
/// views run in `IndexPoolsAux` via delegatecall on this contract's storage.
contract IndexPools is IndexPoolsState {
    using FixedPointMathLib for uint256;

    struct Step {
        uint256 id;
        address tokenIn;
        address tokenOut;
        uint256 amount;
        bool exactIn;
        uint256 limit;
    }

    struct Quote {
        uint256 amountIn;
        uint256 amountOut;
        uint256 paidFee;
        uint256 cut;
    }

    uint256 public constant MIN_TOKENS = _MIN_TOKENS;
    uint256 public constant MAX_TOKENS = _MAX_TOKENS;
    uint256 public constant MAX_FEE_TOKENS = _MAX_FEE_TOKENS;
    uint256 public constant MAX_INNER_TOKENS = _MAX_INNER_TOKENS;
    uint256 public constant MIN_WEIGHT = _MIN_WEIGHT;
    uint256 public constant MIN_SWAP_FEE = _MIN_SWAP_FEE;
    uint256 public constant MAX_SWAP_FEE = _MAX_SWAP_FEE;
    uint256 public constant MAX_IN_RATIO = _MAX_IN_RATIO;
    uint256 public constant MAX_OUT_RATIO = _MAX_OUT_RATIO;
    uint256 public constant MIN_TRADE = _MIN_TRADE;
    uint256 public constant MIN_BALANCE = _MIN_BALANCE;
    uint256 public constant DEAD_SHARES = _DEAD_SHARES;
    uint256 public constant PROTOCOL_CUT_BPS = _PROTOCOL_CUT_BPS;
    uint256 public constant DONATION_CUT_BPS = _DONATION_CUT_BPS;
    uint256 public constant DONATION_RELEASE = _DONATION_RELEASE;
    uint256 public constant MIN_START_SHARES = _MIN_START_SHARES;
    uint256 public constant MIN_START_INDEX = _MIN_START_INDEX;
    uint256 public constant OUTFLOW_WINDOW = _OUTFLOW_WINDOW;
    uint256 public constant OUTFLOW_FLOOR = _OUTFLOW_FLOOR;
    uint256 public constant MAX_STEPS = _MAX_STEPS;
    uint256 public constant CHAIN = _CHAIN;
    address public constant DEAD = _DEAD;

    address public immutable aux;

    /// @param initialAdapter An adapter approved from deployment (zero for none), and
    /// `initialVenues` its venues, registered at the deployment block so they count from the
    /// next one, before any pool can exist.
    constructor(
        ISzrLiquidity liquidity_,
        address protocol_,
        IndexPoolsAux aux_,
        address initialAdapter,
        address[] memory initialVenues
    ) IndexPoolsState(liquidity_, protocol_) {
        if (address(aux_).code.length == 0) revert WrongModule();
        (bool ok, bytes memory data) =
            address(aux_).delegatecall(abi.encodeCall(IndexPoolsAux._auxConfig, ()));
        if (!ok) revert WrongModule();
        if (data.length != 64) revert WrongModule();
        (ISzrLiquidity auxLiquidity, address auxProtocol) =
            abi.decode(data, (ISzrLiquidity, address));
        if (auxLiquidity != liquidity_) revert WrongModule();
        if (auxProtocol != protocol_) revert WrongModule();
        aux = address(aux_);
        _shareImplementation = address(new IndexShare());
        _setInitialVenues(initialAdapter, initialVenues, address(aux_));
    }

    function _setInitialVenues(address adapter, address[] memory venues, address module)
        private
    {
        if (adapter == address(0)) {
            if (venues.length != 0) revert InvalidVenue();
            return;
        }
        _checkAdapter(adapter, module);
        _adapters[adapter] = true;
        emit AdapterSet(adapter, true);
        for (uint256 i; i < venues.length; i++) {
            _register(venues[i], adapter, module);
        }
    }

    /// An adapter must be code that is neither this contract, the module, a share nor a venue.
    function _checkAdapter(address adapter, address module) private view {
        if (adapter == address(0)) revert InvalidAdapter();
        if (adapter.code.length == 0) revert InvalidAdapter();
        if (adapter == address(this)) revert InvalidAdapter();
        if (adapter == module) revert InvalidAdapter();
        if (_idOf[adapter] != 0) revert InvalidAdapter();
        if (_venues[adapter].since != 0) revert InvalidAdapter();
    }

    /// Every refusal of D3 and D10, the adapter's `isVenue` included, then the record.
    function _register(address venue, address adapter, address module) private {
        if (venue == address(0)) revert InvalidVenue();
        if (venue.code.length == 0) revert InvalidVenue();
        if (venue == address(this)) revert InvalidVenue();
        if (venue == module) revert InvalidVenue();
        if (venue == _protocol) revert InvalidVenue();
        if (_idOf[venue] != 0) revert InvalidVenue();
        if (_adapters[venue]) revert InvalidVenue();
        if (_venues[venue].since != 0) revert InvalidVenue();
        if (!_vouches(adapter, venue)) revert InvalidVenue();
        _venues[venue] = Venue(adapter, uint96(block.number));
        emit VenueRegistered(venue, adapter);
    }

    /// @dev Routes every non-swap entry point and auxiliary view to `IndexPoolsAux` on this
    /// contract's storage, preserving `msg.sender`, staticcall semantics and exact return or
    /// revert data.
    fallback() external {
        address module = aux;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), module, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }

    /// @notice Runs 1 to `MAX_STEPS` swap steps with net settlement across all distinct tokens.
    function swap(Step[] calldata steps, address recipient, uint256 deadline)
        external
        nonReadReentrant
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut)
    {
        _validateSteps(steps, recipient, deadline);
        uint256[] memory empty;
        _callHooks(steps, empty, empty, true);
        (amountsIn, amountsOut) = _executeSwap(steps, recipient);
        _callHooks(steps, amountsIn, amountsOut, false);
    }

    /// @notice Called by a pool's share token before a transfer moves shares between two
    /// distinct non-zero addresses, settling both sides and moving the transferred shares'
    /// proportion of the sender's uncollected fees to the receiver.
    function shareMoved(
        address from,
        uint256 fromBalance,
        address to,
        uint256 toBalance,
        uint256 amount
    ) external nonReentrant {
        uint256 id = _idOf[msg.sender];
        if (id == 0) revert NotShare();
        if (from == address(this)) revert InvalidRecipient();
        if (amount == 0) return;
        // Let the share token revert with InsufficientBalance if the sender lacks shares.
        if (amount > fromBalance) return;
        Pool storage p = pools[id];
        uint256 feeCount = p.feeCount;
        _releaseAll(p, feeCount);
        _syncAll(id, p, p.flags & FLAG_COUNT_MASK);
        // The flash guard reads only this pool's transient epoch, so checking before settling
        // is the same as after: the pool is already up to date.
        bool custodial;
        if (_isVenue(to)) {
            _enterCustodian(id, to, amount);
            custodial = true;
        }
        if (_isVenue(from)) {
            _leaveCustodian(id, from, amount);
            custodial = true;
        }
        for (uint256 index; index < feeCount; index++) {
            _settleToken(id, p, index, from, fromBalance);
            _settleToken(id, p, index, to, toBalance);
            // Shares moving to or from a venue take no fees with them.
            if (custodial) continue;
            HolderFee storage fromFee = holderFees[id][from][index];
            uint256 fromEarned = fromFee.earned;
            if (fromEarned == 0) continue;
            uint256 moved = fromEarned.fullMulDiv(amount, fromBalance);
            if (moved == 0) continue;
            fromFee.earned = fromEarned - moved;
            holderFees[id][to][index].earned += moved;
        }
    }

    // ---------------------------------------------------------------- public getters & views

    function liquidity() external view returns (ISzrLiquidity) {
        return _liquidity;
    }

    function protocol() external view returns (address) {
        return _protocol;
    }

    function shareImplementation() external view returns (address) {
        return _shareImplementation;
    }

    function poolCount() external view returns (uint256) {
        return _poolCount;
    }

    function isHookApproved(address hook) external view returns (bool) {
        return _approvedHooks[hook];
    }

    function owed(address token) external view returns (uint256) {
        return _owed[token];
    }

    function deferred(address holder, address token) external view returns (uint256) {
        return _deferred[holder][token];
    }

    function idOf(address share) external view returns (uint256) {
        return _idOf[share];
    }

    function isAdapter(address who) external view returns (bool) {
        return _adapters[who];
    }

    /// @notice A venue's adapter and the block it was registered in; zero when it is not one.
    function venueOf(address venue) external view returns (address adapter, uint256 since) {
        Venue memory v = _venues[venue];
        return (v.adapter, v.since);
    }

    /// @notice Whether `who` is treated as a venue now: registered in an earlier block.
    function isVenue(address who) external view returns (bool) {
        return _isVenue(who);
    }

    /// @notice Approves or revokes an adapter at once. Revoking leaves its venues registered;
    /// their fees then go to the protocol through `toProtocol`.
    function setAdapter(address adapter, bool approved) external {
        if (msg.sender != _liquidity.manager()) revert NotManager();
        if (approved) _checkAdapter(adapter, aux);
        _adapters[adapter] = approved;
        emit AdapterSet(adapter, approved);
    }

    /// @notice Registers `venue` under an approved adapter that vouches for it. It counts as
    /// a venue from the next block, and stays one for good.
    function registerVenue(address venue, address adapter) external nonReentrant {
        if (!_adapters[adapter]) revert InvalidVenue();
        _register(venue, adapter, aux);
    }

    /// @notice Moves an existing venue to another approved adapter that vouches for it. Its
    /// earned fees stay with it and are collected by the new adapter.
    function setVenueAdapter(address venue, address adapter) external {
        if (msg.sender != _liquidity.manager()) revert NotManager();
        if (_venues[venue].since == 0) revert NotVenue();
        if (!_adapters[adapter]) revert InvalidAdapter();
        if (!_vouches(adapter, venue)) revert InvalidAdapter();
        _venues[venue].adapter = adapter;
        emit VenueAdapterSet(venue, adapter);
    }

    /// `adapter.isVenue(venue)` as a gas-capped staticcall that must return exactly the
    /// word 1, so a hostile adapter cannot burn the caller's gas or return junk.
    function _vouches(address adapter, address venue) private view returns (bool ok) {
        bytes memory data = abi.encodeCall(IIndexVenueAdapter.isVenue, (venue));
        uint256 word;
        assembly ("memory-safe") {
            ok := staticcall(200000, adapter, add(data, 0x20), mload(data), 0, 0x20)
            if iszero(eq(returndatasize(), 0x20)) { ok := 0 }
            word := mload(0)
        }
        if (!ok) return false;
        return word == 1;
    }

    function totalSupply(uint256 id) external view nonReadReentrant returns (uint256) {
        return pools[id].supply;
    }

    /// @notice The amounts a single-step `swap` on pool `id` would take and pay now.
    function quoteSwap(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) external view nonReadReentrant returns (uint256 amountIn, uint256 amountOut) {
        Pool storage p = _startedPool(id);
        (uint256 indexIn, uint256 indexOut) = _pair(id, p, tokenIn, tokenOut);
        uint256 balanceOut = _readStored(p, indexOut);
        Quote memory quote = _price(p, indexIn, indexOut, amount, exactIn);
        _checkBalanceCap(p, indexIn, quote.amountIn);
        (Level memory level,) = _levelNow(p, indexOut, balanceOut);
        _checkOutflow(p, balanceOut - quote.amountOut, level);
        return (quote.amountIn, quote.amountOut);
    }

    // ---------------------------------------------------------------- swap phases

    /// Validates everything that needs no pricing before any hook is called.
    function _validateSteps(Step[] calldata steps, address recipient, uint256 deadline)
        internal
        view
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(0)) revert InvalidRecipient();
        if (recipient == address(this)) revert InvalidRecipient();
        uint256 stepCount = steps.length;
        if (stepCount == 0) revert InvalidStepCount();
        if (stepCount > _MAX_STEPS) revert InvalidStepCount();
        bool nested = _inHook();
        uint256[] memory movedInner;
        uint256 movedCount;
        if (stepCount > 1) movedInner = new uint256[](stepCount * 2);
        for (uint256 i; i < stepCount; i++) {
            Step calldata step = steps[i];
            Pool storage p = _startedPool(step.id);
            (uint256 indexIn, uint256 indexOut) = _pair(step.id, p, step.tokenIn, step.tokenOut);
            if (step.amount == _CHAIN) {
                if (i == 0) revert InvalidChain();
                if (!step.exactIn) revert InvalidChain();
                if (step.tokenIn != steps[i - 1].tokenOut) revert InvalidChain();
            }
            if (nested) {
                address hook = p.hook;
                if (hook != address(0)) {
                    if (hook != msg.sender) revert HookNested();
                }
            }
            if (stepCount > 1) {
                movedCount =
                    _checkInnerOrder(step.id, p, indexIn, indexOut, movedInner, movedCount);
            }
        }
    }

    function _checkInnerOrder(
        uint256 id,
        Pool storage p,
        uint256 indexIn,
        uint256 indexOut,
        uint256[] memory movedInner,
        uint256 movedCount
    ) internal view returns (uint256) {
        for (uint256 m; m < movedCount; m++) {
            if (movedInner[m] == id) revert InnerAfterShare();
        }
        uint8 innerMask = p.innerMask;
        if (innerMask == 0) return movedCount;
        if (innerMask & (1 << indexIn) != 0) {
            movedInner[movedCount] = innerPools[id][indexIn].poolId;
            movedCount++;
        }
        if (innerMask & (1 << indexOut) != 0) {
            movedInner[movedCount] = innerPools[id][indexOut].poolId;
            movedCount++;
        }
        return movedCount;
    }

    function _callHooks(
        Step[] calldata steps,
        uint256[] memory amountsIn,
        uint256[] memory amountsOut,
        bool isBefore
    ) internal {
        uint8 flag = isBefore ? FLAG_BEFORE : FLAG_AFTER;
        for (uint256 i; i < steps.length; i++) {
            Step calldata step = steps[i];
            Pool storage p = pools[step.id];
            address hook = p.hook;
            if (hook == address(0)) continue;
            if (hook == msg.sender) continue;
            if (p.flags & flag == 0) continue;
            _setInHook(true);
            if (isBefore) {
                IIndexPoolsHook(hook)
                    .beforeSwap(step.id, msg.sender, step.tokenIn, step.tokenOut);
            } else {
                IIndexPoolsHook(hook)
                    .afterSwap(
                        step.id,
                        msg.sender,
                        step.tokenIn,
                        step.tokenOut,
                        amountsIn[i],
                        amountsOut[i]
                    );
            }
            _setInHook(false);
        }
    }

    /// Locked middle of a swap: prices and books every step in order, then settles net token
    /// deltas with all pulls before any payment.
    function _executeSwap(Step[] calldata steps, address recipient)
        internal
        nonReentrant
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut)
    {
        uint256 stepCount = steps.length;
        amountsIn = new uint256[](stepCount);
        amountsOut = new uint256[](stepCount);
        address[] memory netTokens = new address[](stepCount * 2);
        int256[] memory netDeltas = new int256[](stepCount * 2);
        uint256 netCount;
        uint256 shareNetMask;
        for (uint256 i; i < stepCount; i++) {
            Step calldata step = steps[i];
            uint256 amount = step.amount;
            if (amount == _CHAIN) amount = amountsOut[i - 1];
            (uint256 amountIn, uint256 amountOut, uint8 shareFlags) = _bookStep(step, amount);
            amountsIn[i] = amountIn;
            amountsOut[i] = amountOut;
            uint256 idx;
            (netCount, idx) =
                _addNet(netTokens, netDeltas, netCount, step.tokenIn, int256(amountIn));
            if (shareFlags & 1 != 0) shareNetMask |= 1 << idx;
            (netCount, idx) =
                _addNet(netTokens, netDeltas, netCount, step.tokenOut, -int256(amountOut));
            if (shareFlags & 2 != 0) shareNetMask |= 1 << idx;
        }
        for (uint256 k; k < netCount; k++) {
            int256 delta = netDeltas[k];
            if (delta > 0) {
                _pullToken(netTokens[k], uint256(delta), shareNetMask & (1 << k) != 0);
            }
        }
        for (uint256 k; k < netCount; k++) {
            int256 delta = netDeltas[k];
            if (delta < 0) {
                _pushToken(
                    netTokens[k], recipient, uint256(-delta), shareNetMask & (1 << k) != 0
                );
            }
        }
    }

    function _bookStep(Step calldata step, uint256 amount)
        internal
        returns (uint256 amountIn, uint256 amountOut, uint8 shareFlags)
    {
        Pool storage p = pools[step.id];
        (uint256 indexIn, uint256 indexOut) = _pair(step.id, p, step.tokenIn, step.tokenOut);
        _release(p, indexIn);
        _release(p, indexOut);
        shareFlags = _syncStepShares(step.id, p, indexIn, indexOut);
        Quote memory quote = _price(p, indexIn, indexOut, amount, step.exactIn);
        amountIn = quote.amountIn;
        amountOut = quote.amountOut;
        if (step.exactIn) {
            if (amountOut < step.limit) revert Slippage();
        } else {
            if (amountIn > step.limit) revert Slippage();
        }
        _checkBalanceCap(p, indexIn, amountIn);
        _settleBookedStep(step.id, p, step.tokenIn, indexIn, indexOut, quote);
        emit Swapped(
            step.id, msg.sender, step.tokenIn, step.tokenOut, amountIn, amountOut, quote.paidFee
        );
    }

    function _settleBookedStep(
        uint256 id,
        Pool storage p,
        address tokenIn,
        uint256 indexIn,
        uint256 indexOut,
        Quote memory quote
    ) internal {
        uint256 balanceIn = _readStored(p, indexIn);
        uint256 balanceOut = _readStored(p, indexOut);
        // Both tokens are touched, so a level can never be recorded after an inflow that
        // the same window has already seen. A level already in this window is left alone.
        uint32 window = uint32(block.timestamp / _OUTFLOW_WINDOW + 1);
        if (p.levelWindows[indexIn] != window) _touch(p, indexIn, balanceIn);
        uint256 newBalance = balanceOut - quote.amountOut;
        if (p.levelWindows[indexOut] != window) {
            _checkOutflow(p, newBalance, _touch(p, indexOut, balanceOut));
        } else {
            _checkStoredOutflow(p, indexOut, newBalance);
        }
        _owed[tokenIn] += quote.cut;
        uint256 holderFee = quote.paidFee - quote.cut;
        if (holderFee != 0) {
            p.feesPerShare[indexIn] += holderFee.fullMulDiv(Q128, p.supply);
            _bumpEpoch(id);
        }
        _writeStored(p, indexIn, balanceIn + quote.amountIn - quote.paidFee);
        _writeStored(p, indexOut, balanceOut - quote.amountOut);
    }

    function _syncStepShares(uint256 id, Pool storage p, uint256 indexIn, uint256 indexOut)
        internal
        returns (uint8 shareFlags)
    {
        uint8 innerMask = p.innerMask;
        if (innerMask == 0) return 0;
        if (innerMask & (1 << indexIn) != 0) {
            shareFlags |= 1;
            _syncInner(id, p, indexIn);
        }
        if (innerMask & (1 << indexOut) != 0) {
            shareFlags |= 2;
            _syncInner(id, p, indexOut);
        }
    }

    function _addNet(
        address[] memory netTokens,
        int256[] memory netDeltas,
        uint256 netCount,
        address token,
        int256 delta
    ) internal pure returns (uint256, uint256) {
        for (uint256 k; k < netCount; k++) {
            if (netTokens[k] == token) {
                netDeltas[k] += delta;
                return (netCount, k);
            }
        }
        netTokens[netCount] = token;
        netDeltas[netCount] = delta;
        return (netCount + 1, netCount);
    }

    // ---------------------------------------------------------------- pricing

    function _price(
        Pool storage p,
        uint256 indexIn,
        uint256 indexOut,
        uint256 amount,
        bool exactIn
    ) internal view returns (Quote memory quote) {
        TokenConfig memory inCfg = p.tokens[indexIn];
        TokenConfig memory outCfg = p.tokens[indexOut];
        uint256 balanceIn = _readStored(p, indexIn);
        uint256 balanceOut = _readStored(p, indexOut);
        uint256 fee = p.swapFee;
        if (balanceIn < _minimumRaw(inCfg.scaleExp)) revert BalanceTooLow();
        if (exactIn) {
            (quote.amountOut, quote.paidFee) =
                _priceExactIn(inCfg, outCfg, balanceIn, balanceOut, amount, fee);
            quote.amountIn = amount;
        } else {
            (quote.amountIn, quote.paidFee) =
                _priceExactOut(inCfg, outCfg, balanceIn, balanceOut, amount, fee);
            quote.amountOut = amount;
        }
        if (balanceOut - quote.amountOut < _minimumRaw(outCfg.scaleExp)) {
            revert BalanceTooLow();
        }
        quote.cut = quote.paidFee * _PROTOCOL_CUT_BPS / 10_000;
    }

    function _priceExactIn(
        TokenConfig memory inCfg,
        TokenConfig memory outCfg,
        uint256 balanceIn,
        uint256 balanceOut,
        uint256 amount,
        uint256 fee
    ) internal pure returns (uint256 amountOut, uint256 paidFee) {
        uint256 scaleIn = _scale(inCfg.scaleExp);
        uint256 scaleOut = _scale(outCfg.scaleExp);
        if (amount * scaleIn < _MIN_TRADE) revert TradeTooSmall();
        paidFee = amount.mulWadUp(fee);
        uint256 out = IndexMath.outGivenExactIn(
            balanceIn * scaleIn,
            inCfg.weight,
            balanceOut * scaleOut,
            outCfg.weight,
            (amount - paidFee) * scaleIn
        );
        if (out < _MIN_TRADE) revert TradeTooSmall();
        // Bound what the pool gives as well as what it takes, matching `IndexPool`.
        if (out > (balanceOut * scaleOut).mulWad(_MAX_OUT_RATIO)) {
            revert IndexMath.MaxOutRatio();
        }
        amountOut = IndexMath.fromWadDown(out, scaleOut);
        if (amountOut == 0) revert TradeTooSmall();
    }

    function _priceExactOut(
        TokenConfig memory inCfg,
        TokenConfig memory outCfg,
        uint256 balanceIn,
        uint256 balanceOut,
        uint256 amount,
        uint256 fee
    ) internal pure returns (uint256 amountIn, uint256 paidFee) {
        uint256 scaleIn = _scale(inCfg.scaleExp);
        uint256 scaleOut = _scale(outCfg.scaleExp);
        if (amount * scaleOut < _MIN_TRADE) revert TradeTooSmall();
        uint256 needed = IndexMath.inGivenExactOut(
            balanceIn * scaleIn,
            inCfg.weight,
            balanceOut * scaleOut,
            outCfg.weight,
            amount * scaleOut
        );
        if (needed < _MIN_TRADE) revert TradeTooSmall();
        if (needed > (balanceIn * scaleIn).mulWad(_MAX_IN_RATIO)) {
            revert IndexMath.MaxInRatio();
        }
        uint256 net = IndexMath.fromWadUp(needed, scaleIn);
        paidFee = net.fullMulDivUp(fee, 1e18 - fee);
        amountIn = net + paidFee;
    }

    // ---------------------------------------------------------------- outflow limit

    function _touch(Pool storage p, uint256 index, uint256 balance)
        internal
        returns (Level memory level)
    {
        uint32 window;
        (level, window) = _levelNow(p, index, balance);
        if (p.levelWindows[index] != window) {
            p.levelWindows[index] = window;
            p.levels[index] = level;
        }
    }

    function _levelNow(Pool storage p, uint256 index, uint256 balance)
        internal
        view
        returns (Level memory level, uint32 window)
    {
        window = uint32(block.timestamp / _OUTFLOW_WINDOW + 1);
        uint32 storedWindow = p.levelWindows[index];
        level = p.levels[index];
        if (storedWindow == window) return (level, window);
        uint128 supply = p.supply;
        if (uint256(storedWindow) + 1 != uint256(window)) {
            return (Level(uint128(balance), supply, 0, 0), window);
        }
        return (Level(uint128(balance), supply, level.balance, level.supply), window);
    }

    function _checkOutflow(Pool storage p, uint256 newBalance, Level memory level)
        internal
        view
    {
        uint256 supply = p.supply;
        if (_aboveFloor(newBalance, level.balance, level.supply, supply)) return;
        if (level.previousSupply == 0) revert OutflowLimit();
        if (!_aboveFloor(newBalance, level.previousBalance, level.previousSupply, supply)) {
            revert OutflowLimit();
        }
    }

    /// `_checkOutflow` against the stored level of the current window, reading the previous
    /// level only when the current one does not clear the floor.
    function _checkStoredOutflow(Pool storage p, uint256 index, uint256 newBalance)
        internal
        view
    {
        Level storage level = p.levels[index];
        uint256 supply = p.supply;
        if (_aboveFloor(newBalance, level.balance, level.supply, supply)) return;
        uint256 previousSupply = level.previousSupply;
        if (previousSupply == 0) revert OutflowLimit();
        if (!_aboveFloor(newBalance, level.previousBalance, previousSupply, supply)) {
            revert OutflowLimit();
        }
    }

    function _aboveFloor(
        uint256 newBalance,
        uint256 balance,
        uint256 levelSupply,
        uint256 supply
    ) internal pure returns (bool) {
        return IndexMath.productAtLeast(newBalance * 100, levelSupply, balance * 70, supply);
    }

    // ---------------------------------------------------------------- pair helper

    function _pair(uint256 id, Pool storage p, address tokenIn, address tokenOut)
        internal
        view
        returns (uint256 indexIn, uint256 indexOut)
    {
        if (tokenIn == tokenOut) revert SameToken();
        indexIn = _index(id, p, tokenIn);
        indexOut = _index(id, p, tokenOut);
    }
}
