// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { SafeCastLib } from "solady/utils/SafeCastLib.sol";
import { IIndexHookCalls } from "../../interfaces/IIndexHook.sol";
import { ISzrLiquidity } from "../../interfaces/ISzrModules.sol";
import { IndexMath } from "../IndexMath.sol";
import { IndexShare } from "./IndexShare.sol";
import { IndexPoolsState } from "./IndexPoolsState.sol";

interface IIndexPoolsToken {
    function decimals() external view returns (uint8);
}

/// @notice Auxiliary module for `IndexPools`: pool creation, lifecycle, liquidity, fees, admin
/// settings and non-swap views. Reached exclusively by delegatecall from `IndexPools`'s fallback;
/// direct calls revert so no state or tokens can ever be trapped in this contract.
contract IndexPoolsAux is IndexPoolsState {
    using FixedPointMathLib for uint256;

    address private immutable _self;

    constructor(ISzrLiquidity liquidity_, address protocol_, address[] memory custodians_)
        IndexPoolsState(liquidity_, protocol_, custodians_)
    {
        _self = address(this);
    }

    modifier onlyDelegateCall() {
        _checkDelegateCall();
        _;
    }

    /// @dev Returns this module's immutable `liquidity`, `protocol` and custodians to
    /// `IndexPools`'s constructor over delegatecall so main can verify the pairing without
    /// exposing any direct-callable getter or colliding with main's `liquidity()` /
    /// `protocol()` selectors. Reverts with empty data once the caller has deployed code,
    /// matching an unknown selector.
    function _auxConfig()
        external
        view
        onlyDelegateCall
        returns (ISzrLiquidity, address, address[4] memory)
    {
        if (address(this).code.length != 0) {
            assembly ("memory-safe") {
                revert(0, 0)
            }
        }
        return (_liquidity, _protocol, _custodianList());
    }

    /// @notice `gas` of zero removes the approval. Pools already created keep their hook.
    function setHookApproved(address hook, uint32 gas) external onlyDelegateCall {
        _onlyManager();
        if (hook == address(0)) revert ZeroAddress();
        if (gas > _MAX_HOOK_GAS) revert InvalidHookGas();
        _approvedHookGas[hook] = gas;
        emit HookApproved(hook, gas);
    }

    /// @notice On: a creator may attach any hook. It can be turned back off.
    function setOpenHooks(bool open) external onlyDelegateCall {
        _onlyManager();
        _openHooks = open;
        emit OpenHooksSet(open);
    }

    /// @notice Creates a pool with the caller as its creator and deploys its share clone.
    function create(
        string calldata name,
        string calldata symbol,
        address[] calldata tokens_,
        uint256[] calldata weights_,
        uint256 swapFee,
        address hook,
        uint32 hookGas
    ) external onlyDelegateCall nonReentrant returns (uint256 id) {
        if (tokens_.length < _MIN_TOKENS) revert InvalidTokenCount();
        if (tokens_.length > _MAX_TOKENS) revert InvalidTokenCount();
        if (weights_.length != tokens_.length) revert LengthMismatch();
        if (swapFee < _MIN_SWAP_FEE) revert InvalidSwapFee();
        if (swapFee > _MAX_SWAP_FEE) revert InvalidSwapFee();
        id = ++_poolCount;
        bool approved = _initPool(id, tokens_, weights_, swapFee, hook, hookGas);
        address share = _deployShare(id, name, symbol);
        emit PoolCreated(id, share, msg.sender, hook, approved);
    }

    /// @notice The first deposit, by the creator, who chooses the share count.
    function start(uint256 id, uint256[] calldata amounts, uint256 shares, uint256 deadline)
        external
        onlyDelegateCall
        nonReentrant
    {
        Pool storage p = _pool(id);
        if (block.timestamp > deadline) revert Expired();
        if (msg.sender != p.creator) revert NotCreator();
        if (p.flags & FLAG_STARTED != 0) revert AlreadyStarted();
        if (shares < _MIN_START_SHARES) revert InvalidShares();
        if (shares > type(uint128).max) revert InvalidShares();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (amounts.length != count) revert LengthMismatch();
        p.flags |= FLAG_STARTED;
        p.supply = uint128(shares);
        // `stored` is still zero, so this sets `poolSettledAt` checkpoints only.
        _syncAll(id, p, count);
        uint8 innerMask = p.innerMask;
        for (uint256 index; index < count; index++) {
            TokenConfig memory cfg = p.tokens[index];
            // A thousand times the minimum keeps a fresh pool far from where one unit counts.
            if (amounts[index] < 1000 * _minimumRaw(cfg.scaleExp)) revert StartTooSmall();
            _checkBalanceCap(p, index, amounts[index]);
            _pullToken(cfg.token, amounts[index], innerMask & (1 << index) != 0);
            _writeStored(p, index, amounts[index]);
        }
        IndexShare share = IndexShare(p.share);
        share.mint(_DEAD, _DEAD_SHARES);
        share.mint(msg.sender, shares - _DEAD_SHARES);
        if (_growthIndex(p, shares) < _MIN_START_INDEX) revert InvalidShares();
        emit Started(id, msg.sender, shares, amounts);
    }

    /// @notice Mints `shares` for the same fraction of every token, each rounded up.
    function join(uint256 id, uint256 shares, uint256[] calldata maxIn, uint256 deadline)
        external
        onlyDelegateCall
        nonReentrant
    {
        Pool storage p = _ready(id, deadline);
        if (shares == 0) revert ZeroAmount();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (maxIn.length != count) revert LengthMismatch();
        uint256 supply = p.supply;
        if (shares > type(uint128).max - supply) revert InvalidShares();
        IndexShare share = _releaseAndSettleCaller(id, p, count);
        uint8 innerMask = p.innerMask;
        uint256[] memory amounts = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 bal = _readStored(p, index);
            uint256 amount = bal.fullMulDivUp(shares, supply);
            if (amount > maxIn[index]) revert Slippage();
            _checkBalanceCap(p, index, amount);
            _pullToken(p.tokens[index].token, amount, innerMask & (1 << index) != 0);
            _writeStored(p, index, bal + amount);
            amounts[index] = amount;
        }
        p.supply = uint128(supply + shares);
        share.mint(msg.sender, shares);
        emit Joined(id, msg.sender, shares, amounts);
    }

    /// @notice Burns `shares` for the same fraction of every token, each rounded down.
    function exit(
        uint256 id,
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external onlyDelegateCall nonReentrant {
        Pool storage p = _ready(id, deadline);
        if (shares == 0) revert ZeroAmount();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (minOut.length != count) revert LengthMismatch();
        uint256 mask = _deferMask(id, p, deferring);
        IndexShare share = _releaseAndSettleCaller(id, p, count);
        uint256 supply = p.supply;
        share.burn(msg.sender, shares);
        p.supply = uint128(supply - shares);
        uint256[] memory amounts = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 bal = _readStored(p, index);
            uint256 amount = bal.fullMulDiv(shares, supply);
            if (amount < minOut[index]) revert Slippage();
            _writeStored(p, index, bal - amount);
            amounts[index] = amount;
            if (mask & (1 << index) != 0) {
                _deferred[msg.sender][p.tokens[index].token] += amount;
            }
        }
        // Balances and supply are final before any token leaves.
        uint8 innerMask = p.innerMask;
        for (uint256 index; index < count; index++) {
            if (mask & (1 << index) != 0) continue;
            if (amounts[index] == 0) continue;
            _pushToken(
                p.tokens[index].token, msg.sender, amounts[index], innerMask & (1 << index) != 0
            );
        }
        emit Exited(id, msg.sender, shares, amounts, mask);
    }

    /// @notice Pays what earlier `exit` calls deferred of `token`.
    function claim(address token) external onlyDelegateCall returns (uint256 amount) {
        return _claim(token, msg.sender);
    }

    /// @notice Pays the caller's deferred `token` to `recipient`.
    function claim(address token, address recipient)
        external
        onlyDelegateCall
        returns (uint256 amount)
    {
        if (recipient == address(0)) revert InvalidRecipient();
        if (recipient == address(this)) revert InvalidRecipient();
        return _claim(token, recipient);
    }

    /// @notice Sends the protocol's cut of `token` to `protocol`. Anyone may call it.
    function payProtocol(address token)
        external
        onlyDelegateCall
        nonReentrant
        returns (uint256 paid)
    {
        paid = _owed[token];
        if (paid == 0) return 0;
        _owed[token] = 0;
        _pushToken(token, _protocol, paid, true);
        emit ProtocolPaid(token, paid);
    }

    /// @notice Gives `amount` of `token` to pool `id`'s shares, less the protocol's 30%,
    /// released into `feesPerShare` over `DONATION_RELEASE`.
    function donate(uint256 id, address token, uint256 amount)
        external
        onlyDelegateCall
        nonReentrant
    {
        Pool storage p = _startedPool(id);
        uint256 index = _index(id, p, token);
        if (amount == 0) revert ZeroAmount();
        _release(p, index);
        _checkBalanceCap(p, index, amount);
        _pullToken(token, amount, p.innerMask & (1 << index) != 0);
        uint256 cut = amount * _DONATION_CUT_BPS / 10_000;
        _owed[token] += cut;
        uint256 added = amount - cut;
        Release storage rel = p.releases[index];
        uint256 held = rel.amount;
        rel.end = uint48(block.timestamp + _timeLeft(held, rel.end, added));
        rel.amount = uint128(held + added);
        rel.last = uint48(block.timestamp);
        p.releaseMask |= uint16(1 << index);
        emit Donated(id, msg.sender, token, amount, cut);
    }

    /// @notice Releases what is due, settles the caller and pays its earned fees for each
    /// listed token. Pays `msg.sender` only, so a blocklist cannot be bypassed.
    function collect(uint256 id, address[] calldata tokenList)
        external
        onlyDelegateCall
        nonReentrant
        returns (uint256[] memory amounts)
    {
        // A custodian's fees go to its collector or back to holders, never to itself.
        if (_isCustodian(msg.sender)) revert CustodianCollect();
        return _collect(id, msg.sender, tokenList);
    }

    /// @notice `collect` for `custodian`'s fees, paid to the caller, its active collector.
    function collectFor(uint256 id, address custodian, address[] calldata tokenList)
        external
        onlyDelegateCall
        nonReentrant
        returns (uint256[] memory amounts)
    {
        if (!_isCustodian(custodian)) revert NotCustodian();
        if (msg.sender != _collectors[custodian].active) revert NotCollector();
        return _collect(id, custodian, tokenList);
    }

    /// @notice Moves `custodian`'s earned fees of each listed fee token of pool `id`, no cut,
    /// into that token's timed release for the pool's holders. Anyone may call it while the
    /// custodian has no active collector. No token moves.
    function giveBack(uint256 id, address custodian, address[] calldata tokenList)
        external
        onlyDelegateCall
        nonReentrant
    {
        Pool storage p = _startedPool(id);
        if (!_isCustodian(custodian)) revert NotCustodian();
        if (_collectors[custodian].active != address(0)) revert CollectorActive();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        _releaseAll(p, p.feeCount);
        _syncAll(id, p, count);
        uint256 holderShares = IndexShare(p.share).balanceOf(custodian);
        for (uint256 i; i < tokenList.length; i++) {
            uint256 index = _feeIndex(id, tokenList[i]);
            _settleToken(id, p, index, custodian, holderShares);
            uint256 amount = _giveBackOne(p, holderFees[id][custodian][index], index, count);
            if (amount != 0) emit GivenBack(id, custodian, tokenList[i], amount);
        }
    }

    function proposeCollector(address custodian, address collector) external onlyDelegateCall {
        _onlyManager();
        if (!_isCustodian(custodian)) revert NotCustodian();
        if (collector == address(0)) revert InvalidCollector();
        if (_isCustodian(collector)) revert InvalidCollector();
        if (collector == address(this)) revert InvalidCollector();
        if (collector == _self) revert InvalidCollector();
        uint256 activeAt = block.timestamp + _COLLECTOR_DELAY;
        Collector storage c = _collectors[custodian];
        c.pending = collector;
        c.activeAt = SafeCastLib.toUint48(activeAt);
        emit CollectorProposed(custodian, collector, activeAt);
    }

    /// @notice Anyone may activate a proposed collector once its delay has passed.
    function activateCollector(address custodian) external onlyDelegateCall {
        if (!_isCustodian(custodian)) revert NotCustodian();
        Collector storage c = _collectors[custodian];
        address pending = c.pending;
        if (pending == address(0)) revert CollectorNotReady();
        if (block.timestamp < c.activeAt) revert CollectorNotReady();
        c.active = pending;
        c.pending = address(0);
        c.activeAt = 0;
        emit CollectorActivated(custodian, pending);
    }

    function cancelCollector(address custodian) external onlyDelegateCall {
        _onlyManager();
        if (!_isCustodian(custodian)) revert NotCustodian();
        Collector storage c = _collectors[custodian];
        c.pending = address(0);
        c.activeAt = 0;
        emit CollectorCancelled(custodian);
    }

    /// @notice Stops the active collector at once; a pending one keeps its own delay.
    function revokeCollector(address custodian) external onlyDelegateCall {
        _onlyManager();
        if (!_isCustodian(custodian)) revert NotCustodian();
        Collector storage c = _collectors[custodian];
        address revoked = c.active;
        c.active = address(0);
        emit CollectorRevoked(custodian, revoked);
    }

    function _collect(uint256 id, address holder, address[] calldata tokenList)
        internal
        returns (uint256[] memory amounts)
    {
        Pool storage p = _startedPool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        _releaseAll(p, p.feeCount);
        _syncAll(id, p, count);
        uint256 holderShares = IndexShare(p.share).balanceOf(holder);
        uint8 innerMask = p.innerMask;
        amounts = new uint256[](tokenList.length);
        bool[] memory shareFlags = new bool[](tokenList.length);
        for (uint256 i; i < tokenList.length; i++) {
            uint256 index = _feeIndex(id, tokenList[i]);
            _settleToken(id, p, index, holder, holderShares);
            HolderFee storage hf = holderFees[id][holder][index];
            uint256 amount = hf.earned;
            if (amount == 0) continue;
            hf.earned = 0;
            amounts[i] = amount;
            if (innerMask != 0) {
                if (index < count) shareFlags[i] = innerMask & (1 << index) != 0;
            }
        }
        for (uint256 i; i < tokenList.length; i++) {
            if (amounts[i] == 0) continue;
            _pushToken(tokenList[i], msg.sender, amounts[i], shareFlags[i]);
            emit Collected(id, holder, tokenList[i], amounts[i]);
        }
    }

    // ---------------------------------------------------------------- views

    function pool(uint256 id)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (PoolInfo memory info)
    {
        Pool storage p = _pool(id);
        uint8 flags = p.flags;
        info = PoolInfo({
            creator: p.creator,
            hook: p.hook,
            hookGas: p.hookGas,
            hookApproved: flags & FLAG_APPROVED != 0,
            callsBefore: flags & FLAG_BEFORE != 0,
            callsAfter: flags & FLAG_AFTER != 0,
            swapFee: p.swapFee,
            started: flags & FLAG_STARTED != 0,
            tokenCount: flags & FLAG_COUNT_MASK,
            share: p.share
        });
    }

    function tokens(uint256 id) external view onlyDelegateCall returns (address[] memory list) {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        list = new address[](count);
        for (uint256 index; index < count; index++) {
            list[index] = p.tokens[index].token;
        }
    }

    /// @notice Pool's own tokens followed by each distinct extra token of its inner pools.
    function feeTokens(uint256 id)
        external
        view
        onlyDelegateCall
        returns (address[] memory list)
    {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        uint256 feeCount = p.feeCount;
        list = new address[](feeCount);
        for (uint256 index; index < count; index++) {
            list[index] = p.tokens[index].token;
        }
        for (uint256 index = count; index < feeCount; index++) {
            list[index] = extraFeeTokens[id][index];
        }
    }

    function weights(uint256 id)
        external
        view
        onlyDelegateCall
        returns (uint256[] memory list)
    {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        list = new uint256[](count);
        for (uint256 index; index < count; index++) {
            list[index] = p.tokens[index].weight;
        }
    }

    /// @notice Raw balances the pool prices on (fees and donations are kept out of `stored`).
    function balances(uint256 id)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256[] memory result)
    {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        result = new uint256[](count);
        for (uint256 index; index < count; index++) {
            result[index] = _readStored(p, index);
        }
    }

    /// @notice What of a donation in `token` on pool `id` is still to be released.
    function unreleased(uint256 id, address token)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256)
    {
        Pool storage p = _pool(id);
        return _unreleased(p, _feeIndex(id, token));
    }

    function previewJoin(uint256 id, uint256 shares)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        return _preview(id, shares, true);
    }

    function previewExit(uint256 id, uint256 shares)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        return _preview(id, shares, false);
    }

    /// @notice Fees per share for `token` in pool `id`, Q128, including what is due to release
    /// and what an inner-pool sync would credit.
    function feesPerShare(uint256 id, address token)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256)
    {
        Pool storage p = _pool(id);
        return _feesPerShareNow(id, p, _feeIndex(id, token));
    }

    /// @notice What `collect` would pay `holder` now for each fee token of pool `id`.
    function earned(uint256 id, address holder)
        external
        view
        onlyDelegateCall
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        uint256 holderShares =
            holder == address(this) ? 0 : IndexShare(p.share).balanceOf(holder);
        if (p.innerMask == 0) {
            amounts = new uint256[](count);
            for (uint256 index; index < count; index++) {
                amounts[index] =
                    _holderEarned(id, holder, index, holderShares, _plainFpsNow(p, index));
            }
            return amounts;
        }
        uint256 feeCount = p.feeCount;
        uint256[] memory fpsList = _allFpsNow(id, p, count, feeCount);
        amounts = new uint256[](feeCount);
        for (uint256 index; index < feeCount; index++) {
            amounts[index] = _holderEarned(id, holder, index, holderShares, fpsList[index]);
        }
    }

    // ---------------------------------------------------------------- creation helpers

    function _checkDelegateCall() internal view {
        if (address(this) == _self) revert DirectCall();
    }

    function _initPool(
        uint256 id,
        address[] calldata tokens_,
        uint256[] calldata weights_,
        uint256 swapFee,
        address hook,
        uint32 hookGas
    ) internal returns (bool approved) {
        uint32 gas;
        uint8 hookFlags;
        (gas, approved, hookFlags) = _resolveHook(hook, hookGas);
        Pool storage p = pools[id];
        _addTokens(id, p, tokens_, weights_);
        p.hook = hook;
        p.swapFee = uint64(swapFee);
        p.hookGas = uint24(gas);
        p.flags = uint8(tokens_.length) | hookFlags;
        p.creator = msg.sender;
    }

    function _deployShare(uint256 id, string calldata name, string calldata symbol)
        internal
        returns (address share)
    {
        share = LibClone.cloneDeterministic(_shareImplementation, bytes32(id));
        pools[id].share = share;
        _idOf[share] = id;
        IndexShare(share).initialize(name, symbol);
    }

    function _onlyManager() internal view {
        if (msg.sender != _liquidity.manager()) revert NotManager();
    }

    function _resolveHook(address hook, uint32 hookGas)
        internal
        view
        returns (uint32 gas, bool approved, uint8 hookFlags)
    {
        if (hook == address(0)) return (0, false, 0);
        gas = _approvedHookGas[hook];
        approved = gas != 0;
        if (!approved) {
            if (!_openHooks) revert HookNotApproved();
            gas = hookGas;
        }
        if (gas == 0) revert InvalidHookGas();
        if (gas > _MAX_HOOK_GAS) revert InvalidHookGas();
        uint256 mode;
        bytes4 selector = IIndexHookCalls.indexHookCalls.selector;
        // Any missing, failing, over-gas or non-word answer keeps both calls, so a
        // misbehaving hook can neither block creation nor skip a call by accident.
        assembly ("memory-safe") {
            mstore(0, selector)
            if staticcall(_CALLS_GAS, hook, 0, 4, 0, 32) {
                if eq(returndatasize(), 32) { mode := mload(0) }
            }
        }
        if (approved) hookFlags |= FLAG_APPROVED;
        if (mode != 2) hookFlags |= FLAG_BEFORE;
        if (mode != 1) hookFlags |= FLAG_AFTER;
    }

    function _addTokens(
        uint256 id,
        Pool storage p,
        address[] calldata tokens_,
        uint256[] calldata weights_
    ) internal {
        uint256 total;
        address previous;
        uint8 innerMask;
        for (uint256 index; index < tokens_.length; index++) {
            address token = tokens_[index];
            uint256 weight = weights_[index];
            if (_addOneToken(id, p, index, token, weight, previous)) {
                innerMask |= uint8(1 << index);
            }
            previous = token;
            total += weight;
        }
        if (total != 1e18) revert WeightsNotWhole();
        uint256 feeCount = tokens_.length;
        if (innerMask != 0) {
            feeCount = _registerInnerPools(id, p, tokens_.length, innerMask);
        }
        p.innerMask = innerMask;
        p.feeCount = uint8(feeCount);
    }

    function _addOneToken(
        uint256 id,
        Pool storage p,
        uint256 index,
        address token,
        uint256 weight,
        address previous
    ) internal returns (bool isInner) {
        if (token == address(0)) revert NativeToken();
        if (token <= previous) revert UnsortedTokens();
        if (token == _shareImplementation) revert ShareAsToken();
        uint256 innerId = _idOf[token];
        if (innerId != 0) {
            if (pools[innerId].innerMask != 0) revert ShareAsToken();
            isInner = true;
        }
        if (weight < _MIN_WEIGHT) revert WeightTooLow();
        uint8 decimals = IIndexPoolsToken(token).decimals();
        if (decimals > 18) revert TooManyDecimals();
        p.tokens[index] = TokenConfig(token, uint64(weight), 18 - decimals);
        slot[id][token] = index + 1;
    }

    function _registerInnerPools(uint256 id, Pool storage p, uint256 count, uint8 innerMask)
        internal
        returns (uint256 feeCount)
    {
        feeCount = count;
        uint256 innerTokenSum;
        for (uint256 index; index < count; index++) {
            if (innerMask & (1 << index) == 0) continue;
            uint256 innerId = _idOf[p.tokens[index].token];
            uint256 bCount = pools[innerId].flags & FLAG_COUNT_MASK;
            innerTokenSum += bCount;
            if (innerTokenSum > _MAX_INNER_TOKENS) revert TooManyFeeTokens();
            uint64 feeMap;
            (feeMap, feeCount) = _mapInnerFeeTokens(id, innerId, bCount, feeCount);
            innerPools[id][index] = InnerPool(uint128(innerId), feeMap, uint8(bCount));
        }
    }

    function _mapInnerFeeTokens(
        uint256 outerId,
        uint256 innerId,
        uint256 bCount,
        uint256 feeCount
    ) internal returns (uint64 feeMap, uint256 nextFeeCount) {
        nextFeeCount = feeCount;
        Pool storage innerPool = pools[innerId];
        for (uint256 i; i < bCount; i++) {
            address innerToken = innerPool.tokens[i].token;
            uint256 found = slot[outerId][innerToken];
            uint256 feeIdx;
            if (found != 0) {
                feeIdx = found - 1;
            } else {
                if (nextFeeCount >= _MAX_FEE_TOKENS) revert TooManyFeeTokens();
                feeIdx = nextFeeCount;
                nextFeeCount++;
                slot[outerId][innerToken] = feeIdx + 1;
                extraFeeTokens[outerId][feeIdx] = innerToken;
            }
            feeMap |= uint64(feeIdx) << uint64(i * 8);
        }
    }

    // ---------------------------------------------------------------- lifecycle and fee helpers

    function _timeLeft(uint256 held, uint256 end, uint256 added)
        internal
        view
        returns (uint256)
    {
        if (held == 0) return _DONATION_RELEASE;
        uint256 left = end - block.timestamp;
        uint256 total = held * left + added * _DONATION_RELEASE;
        return total / (held + added);
    }

    /// Adds a custodian's earned fee to the release at fee index `index`, capped so the
    /// release (and the stored balance, for a basket token) stays within `uint128`.
    function _giveBackOne(Pool storage p, HolderFee storage hf, uint256 index, uint256 count)
        internal
        returns (uint256 amount)
    {
        amount = hf.earned;
        if (amount == 0) return 0;
        Release storage rel = _releaseOf(p, index);
        uint256 held = rel.amount;
        uint256 used = held;
        if (index < count) used += _readStored(p, index);
        uint256 room = type(uint128).max - used;
        if (amount > room) amount = room;
        if (amount == 0) return 0;
        hf.earned -= amount;
        rel.end = SafeCastLib.toUint48(block.timestamp + _timeLeft(held, rel.end, amount));
        rel.amount = SafeCastLib.toUint128(held + amount);
        rel.last = SafeCastLib.toUint48(block.timestamp);
        p.releaseMask |= uint16(1 << index);
    }

    function _plainFpsNow(Pool storage p, uint256 index) internal view returns (uint256) {
        uint256 fps = p.feesPerShare[index];
        if (p.releaseMask & (1 << index) == 0) return fps;
        uint256 due = _due(_releaseOf(p, index));
        if (due == 0) return fps;
        return fps + due.fullMulDiv(Q128, p.supply);
    }

    function _feesPerShareNow(uint256 id, Pool storage p, uint256 feeIdx)
        internal
        view
        returns (uint256 fps)
    {
        uint256 count = p.flags & FLAG_COUNT_MASK;
        fps = _plainFpsNow(p, feeIdx);
        uint256 innerMask = p.innerMask;
        if (innerMask == 0) return fps;
        uint256 outerSupply = p.supply;
        if (outerSupply == 0) return fps;
        for (uint256 idx; idx < count; idx++) {
            if (innerMask & (1 << idx) == 0) continue;
            uint256 held = _readStored(p, idx);
            if (held == 0) continue;
            InnerPool memory inner = innerPools[id][idx];
            fps += _innerFpsGainFor(id, inner, held, outerSupply, feeIdx);
        }
    }

    function _innerFpsGainFor(
        uint256 outerId,
        InnerPool memory inner,
        uint256 held,
        uint256 outerSupply,
        uint256 targetFeeIdx
    ) internal view returns (uint256 delta) {
        uint256 innerId = inner.poolId;
        Pool storage innerPool = pools[innerId];
        uint256 feeMap = inner.feeMap;
        uint256 innerCount = inner.tokenCount;
        uint256[8] storage settled = poolSettledAt[innerId][outerId];
        for (uint256 i; i < innerCount; i++) {
            if (((feeMap >> (i * 8)) & 0xff) != targetFeeIdx) continue;
            uint256 innerFps = _plainFpsNow(innerPool, i);
            uint256 prev = settled[i];
            if (innerFps == prev) continue;
            delta += held.fullMulDiv(innerFps - prev, outerSupply);
        }
    }

    function _allFpsNow(uint256 id, Pool storage p, uint256 count, uint256 feeCount)
        internal
        view
        returns (uint256[] memory fpsList)
    {
        fpsList = new uint256[](feeCount);
        for (uint256 index; index < count; index++) {
            fpsList[index] = _plainFpsNow(p, index);
        }
        for (uint256 index = count; index < feeCount; index++) {
            fpsList[index] = _plainFpsNow(p, index);
        }
        uint256 outerSupply = p.supply;
        if (outerSupply == 0) return fpsList;
        uint256 innerMask = p.innerMask;
        for (uint256 idx; idx < count; idx++) {
            if (innerMask & (1 << idx) == 0) continue;
            uint256 held = _readStored(p, idx);
            if (held == 0) continue;
            _addInnerFps(id, innerPools[id][idx], held, outerSupply, fpsList);
        }
    }

    function _addInnerFps(
        uint256 outerId,
        InnerPool memory inner,
        uint256 held,
        uint256 outerSupply,
        uint256[] memory fpsList
    ) internal view {
        uint256 innerId = inner.poolId;
        Pool storage innerPool = pools[innerId];
        uint256 feeMap = inner.feeMap;
        uint256 innerCount = inner.tokenCount;
        uint256[8] storage settled = poolSettledAt[innerId][outerId];
        for (uint256 i; i < innerCount; i++) {
            uint256 innerFps = _plainFpsNow(innerPool, i);
            uint256 prev = settled[i];
            if (innerFps == prev) continue;
            uint256 feeIdx = (feeMap >> (i * 8)) & 0xff;
            fpsList[feeIdx] += held.fullMulDiv(innerFps - prev, outerSupply);
        }
    }

    function _holderEarned(
        uint256 id,
        address holder,
        uint256 index,
        uint256 holderShares,
        uint256 fps
    ) internal view returns (uint256 total) {
        HolderFee storage hf = holderFees[id][holder][index];
        total = hf.earned;
        if (holderShares != 0) {
            total += holderShares.fullMulDiv(fps - hf.settledAt, Q128);
        }
    }

    function _releaseAndSettleCaller(uint256 id, Pool storage p, uint256 count)
        internal
        returns (IndexShare share)
    {
        _releaseAll(p, p.feeCount);
        _syncAll(id, p, count);
        share = IndexShare(p.share);
        uint256 holderShares = share.balanceOf(msg.sender);
        uint256 feeCount = p.feeCount;
        for (uint256 index; index < feeCount; index++) {
            _settleToken(id, p, index, msg.sender, holderShares);
        }
    }

    function _claim(address token, address recipient)
        internal
        nonReentrant
        returns (uint256 amount)
    {
        amount = _deferred[msg.sender][token];
        if (amount == 0) return 0;
        _deferred[msg.sender][token] = 0;
        _pushToken(token, recipient, amount, true);
        emit Claimed(msg.sender, token, recipient, amount);
    }

    function _growthIndex(Pool storage p, uint256 supply)
        internal
        view
        returns (uint256 value)
    {
        uint256 count = p.flags & FLAG_COUNT_MASK;
        value = 1e18;
        for (uint256 index; index < count; index++) {
            TokenConfig memory cfg = p.tokens[index];
            uint256 scaled = _readStored(p, index) * _scale(cfg.scaleExp);
            value = value.mulWad(IndexMath.powDown(scaled, cfg.weight));
        }
        return value.divWad(supply);
    }

    function _preview(uint256 id, uint256 shares, bool up)
        internal
        view
        returns (uint256[] memory amounts)
    {
        Pool storage p = _pool(id);
        uint256 supply = p.supply;
        if (supply == 0) revert NotStarted();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        amounts = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 bal = _readStored(p, index);
            amounts[index] =
                up ? bal.fullMulDivUp(shares, supply) : bal.fullMulDiv(shares, supply);
        }
    }

    function _deferMask(uint256 id, Pool storage p, address[] calldata deferring)
        internal
        view
        returns (uint256 mask)
    {
        for (uint256 index; index < deferring.length; index++) {
            mask |= 1 << _index(id, p, deferring[index]);
        }
    }

    function _ready(uint256 id, uint256 deadline) internal view returns (Pool storage p) {
        p = _pool(id);
        if (block.timestamp > deadline) revert Expired();
        if (p.flags & FLAG_STARTED == 0) revert NotStarted();
    }
}
