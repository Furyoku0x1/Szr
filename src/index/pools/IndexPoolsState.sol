// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISzrLiquidity } from "../../interfaces/ISzrModules.sol";
import { IndexShare } from "./IndexShare.sol";

/// @notice Shared storage layout, types, constants, events, errors and helpers for `IndexPools`
/// and `IndexPoolsAux`. Only this contract declares state, so both halves read identical slots
/// across delegatecall; never add storage variables to either sibling.
abstract contract IndexPoolsState is ReentrancyGuardTransient {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct TokenConfig {
        address token;
        uint64 weight;
        uint8 scaleExp;
    }

    struct Release {
        uint128 amount;
        uint48 last;
        uint48 end;
    }

    /// A token's outflow level: its stored balance and the share supply at its first swap of
    /// either kind in its current window, and the level of the window just before when it had
    /// one. A previous supply of zero means there is none.
    struct Level {
        uint128 balance;
        uint128 supply;
        uint128 previousBalance;
        uint128 previousSupply;
    }

    struct Pool {
        // Slot 0: read on every swap, written only at creation and `start`.
        address hook;
        uint64 swapFee;
        uint24 hookGas;
        uint8 flags;
        // Slot 1: share supply, unreleased mask (one bit per fee token), inner-pool mask, and
        // total fee token count.
        uint128 supply;
        uint16 releaseMask;
        uint8 innerMask;
        uint8 feeCount;
        // Slots 2 and 3: never read by a swap.
        address share;
        address creator;
        // Slot 4: all eight outflow level windows packed in one slot.
        uint32[8] levelWindows;
        // Per-token arrays (fixed size avoids extra hashing and keeps slot packing tight).
        TokenConfig[8] tokens;
        uint128[8] stored;
        Release[8] releases;
        Level[8] levels;
        uint256[16] feesPerShare;
        // Timed releases of fee indexes 8 to 15 (extra fee tokens of an outer pool), kept after
        // every older field so the layout of the fields above does not move.
        Release[8] extraReleases;
    }

    /// A custodian's collector: `active` collects its fees; `pending` becomes active once
    /// `activeAt` has passed and anyone calls `activateCollector`.
    struct Collector {
        address active;
        address pending;
        uint48 activeAt;
    }

    /// Packed metadata for one inner pool held by an outer pool (fits in a single slot).
    /// Byte `i` of `feeMap` is the outer pool's `feeTokens` index for inner token `i`.
    struct InnerPool {
        uint128 poolId;
        uint64 feeMap;
        uint8 tokenCount;
    }

    struct HolderFee {
        uint256 settledAt;
        uint256 earned;
    }

    struct PoolInfo {
        address creator;
        address hook;
        uint24 hookGas;
        bool hookApproved;
        bool callsBefore;
        bool callsAfter;
        uint64 swapFee;
        bool started;
        uint8 tokenCount;
        address share;
    }

    // Constants are internal here and re-exported as public on `IndexPools`, so `IndexPoolsAux`
    // inherits no redundant getter selectors or bytecode.
    uint256 internal constant _MIN_TOKENS = 2;
    uint256 internal constant _MAX_TOKENS = 8;
    uint256 internal constant _MAX_FEE_TOKENS = 16;
    uint256 internal constant _MAX_INNER_TOKENS = 16;
    uint256 internal constant _MIN_WEIGHT = 1e16;
    uint256 internal constant _MIN_SWAP_FEE = 1e13;
    uint256 internal constant _MAX_SWAP_FEE = 1e17;
    uint256 internal constant _MAX_IN_RATIO = 30e16;
    uint256 internal constant _MAX_OUT_RATIO = 30e16;
    uint256 internal constant _MIN_TRADE = 1e6;
    uint256 internal constant _MIN_BALANCE = 1e6;
    uint256 internal constant _DEAD_SHARES = 1e6;
    uint256 internal constant _PROTOCOL_CUT_BPS = 1500;
    uint256 internal constant _DONATION_CUT_BPS = 3000;
    uint256 internal constant _DONATION_RELEASE = 24 hours;
    uint256 internal constant _MAX_HOOK_GAS = 8_000_000;
    uint256 internal constant _MIN_START_SHARES = 1e12;
    uint256 internal constant _MIN_START_INDEX = 1e12;
    uint256 internal constant _OUTFLOW_WINDOW = 24 hours;
    uint256 internal constant _OUTFLOW_FLOOR = 70e16;
    uint256 internal constant _HOOK_CALL_GAS = 10_000;
    uint256 internal constant _CALLS_GAS = 30_000;
    uint256 internal constant _MAX_STEPS = 8;
    uint256 internal constant _MAX_CUSTODIANS = 4;
    uint256 internal constant _COLLECTOR_DELAY = 7 days;
    uint256 internal constant _CHAIN = type(uint256).max;
    address internal constant _DEAD = 0x000000000000000000000000000000000000dEaD;

    uint256 internal constant Q128 = 1 << 128;
    uint8 internal constant FLAG_COUNT_MASK = 0x0f;
    uint8 internal constant FLAG_STARTED = 0x10;
    uint8 internal constant FLAG_APPROVED = 0x20;
    uint8 internal constant FLAG_BEFORE = 0x40;
    uint8 internal constant FLAG_AFTER = 0x80;
    /// Same transient slot as Solady `ReentrancyGuardTransient`, always transient.
    uint256 private constant _LOCK_SLOT = 0x8000000000ab143c06;
    /// Transient slot recording whether a hook call is currently executing:
    /// `uint256(keccak256("IndexPools.inHook")) - 1`.
    uint256 private constant _IN_HOOK_SLOT =
        0x0dc5aa39ad8632713928757d03dc4f3c678b9462019afda2dec8f54fa5a2b235;

    /// Transient base of the flash guard: `uint256(keccak256("IndexPools.flashGuard")) - 1`.
    /// Pool `id` owns the nine words from `_FLASH_SLOT + id * 9`: `feeEpoch`, then for each
    /// custodian index 1 to 4 its `leftAt` (word `2k - 1`) and `outstanding` (word `2k`).
    /// Ids start at 1 and grow by one per pool, so the words stay between this base and
    /// `2**256`: reaching past it needs about `6e74` pools (`5.44e75` words / 9). The lock
    /// slot (`0x80...06`) and the in-hook slot (`0x0dc5...`) are both below this base, so no
    /// pool's words reach them.
    uint256 private constant _FLASH_SLOT =
        0xf3efdb5dc32f74f635ae4cd147d7d1aeb42a72d2c8d5c51095b7baa3fae821c6;

    ISzrLiquidity internal immutable _liquidity;
    address internal immutable _protocol;
    // Custodians are fixed at deployment; unused ones are zero, and zero is never one.
    address internal immutable _custodian0;
    address internal immutable _custodian1;
    address internal immutable _custodian2;
    address internal immutable _custodian3;

    uint256 internal _poolCount;
    bool internal _openHooks;
    /// Stored rather than immutable because `IndexPoolsAux` is deployed before `IndexPools`,
    /// while `IndexPools` deploys `IndexShare` in its constructor so `IndexShare.pools` points
    /// at `IndexPools`. Packed with `_openHooks` in slot 1 so every existing slot stays put.
    address internal _shareImplementation;
    mapping(address hook => uint32) internal _approvedHookGas;
    mapping(address token => uint256) internal _owed;
    mapping(address holder => mapping(address token => uint256)) internal _deferred;
    mapping(address share => uint256) internal _idOf;

    mapping(uint256 id => Pool) internal pools;
    mapping(uint256 id => mapping(address token => uint256)) internal slot;
    mapping(uint256 id => mapping(address holder => HolderFee[16])) internal holderFees;
    mapping(uint256 id => InnerPool[8]) internal innerPools;
    mapping(uint256 id => address[16]) internal extraFeeTokens;
    mapping(uint256 innerId => mapping(uint256 outerId => uint256[8])) internal poolSettledAt;
    mapping(address custodian => Collector) internal _collectors;

    error InvalidTokenCount();
    error NativeToken();
    error UnsortedTokens();
    error WeightTooLow();
    error WeightsNotWhole();
    error TooManyDecimals();
    error InvalidSwapFee();
    error InvalidHookGas();
    error ZeroAddress();
    error NotManager();
    error HookNotApproved();
    error NotCreator();
    error AlreadyStarted();
    error NotStarted();
    error InvalidShares();
    error StartTooSmall();
    error LengthMismatch();
    error Expired();
    error UnknownToken();
    error SameToken();
    error InvalidRecipient();
    error TradeTooSmall();
    error BalanceTooLow();
    error OutflowLimit();
    error Slippage();
    error TransferMismatch();
    error ZeroAmount();
    error InsufficientGas();
    error HookBlocked();
    error BalanceTooHigh();
    error UnknownPool();
    error NotShare();
    error InvalidStepCount();
    error InvalidChain();
    error HookNested();
    error ShareAsToken();
    error TooManyFeeTokens();
    error InnerAfterShare();
    error DirectCall();
    error WrongModule();
    error InvalidCustodian();
    error InvalidCollector();
    error NotCustodian();
    error NotCollector();
    error CollectorActive();
    error CollectorNotReady();
    error CustodianCollect();
    error FlashedCustodian();

    event PoolCreated(
        uint256 indexed id,
        address indexed share,
        address indexed creator,
        address hook,
        bool hookApproved
    );
    event HookApproved(address indexed hook, uint32 gas);
    event OpenHooksSet(bool open);
    event Started(
        uint256 indexed id, address indexed creator, uint256 shares, uint256[] amounts
    );
    event Joined(uint256 indexed id, address indexed holder, uint256 shares, uint256[] amounts);
    event Exited(
        uint256 indexed id,
        address indexed holder,
        uint256 shares,
        uint256[] amounts,
        uint256 deferMask
    );
    event Claimed(
        address indexed holder, address indexed token, address indexed recipient, uint256 amount
    );
    event Swapped(
        uint256 indexed id,
        address sender,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 fee
    );
    event Donated(
        uint256 indexed id,
        address indexed donor,
        address indexed token,
        uint256 amount,
        uint256 cut
    );
    event ProtocolPaid(address indexed token, uint256 amount);
    event Collected(
        uint256 indexed id, address indexed holder, address indexed token, uint256 amount
    );
    event CollectorProposed(
        address indexed custodian, address indexed collector, uint256 activeAt
    );
    event CollectorActivated(address indexed custodian, address indexed collector);
    event CollectorCancelled(address indexed custodian);
    event CollectorRevoked(address indexed custodian, address indexed collector);
    event GivenBack(
        uint256 indexed id, address indexed custodian, address indexed token, uint256 amount
    );

    constructor(ISzrLiquidity liquidity_, address protocol_, address[] memory custodians_) {
        if (address(liquidity_) == address(0)) revert ZeroAddress();
        if (protocol_ == address(0)) revert ZeroAddress();
        _liquidity = liquidity_;
        _protocol = protocol_;
        _checkCustodians(custodians_, protocol_);
        _custodian0 = _custodianAt(custodians_, 0);
        _custodian1 = _custodianAt(custodians_, 1);
        _custodian2 = _custodianAt(custodians_, 2);
        _custodian3 = _custodianAt(custodians_, 3);
    }

    /// Refuses more than four, zero, code-less, duplicate, this contract and the protocol.
    function _checkCustodians(address[] memory list, address protocol_) private view {
        if (list.length > _MAX_CUSTODIANS) revert InvalidCustodian();
        for (uint256 i; i < list.length; i++) {
            address c = list[i];
            if (c == address(0)) revert InvalidCustodian();
            if (c == address(this)) revert InvalidCustodian();
            if (c == protocol_) revert InvalidCustodian();
            if (c.code.length == 0) revert InvalidCustodian();
            for (uint256 j; j < i; j++) {
                if (list[j] == c) revert InvalidCustodian();
            }
        }
    }

    function _custodianAt(address[] memory list, uint256 i) private pure returns (address) {
        if (i >= list.length) return address(0);
        return list[i];
    }

    modifier nonReentrant() override {
        _lock();
        _;
        _unlock();
    }

    modifier nonReadReentrant() override {
        _checkUnlocked();
        _;
    }

    // ---------------------------------------------------------------- transient guards

    function _inHook() internal view returns (bool active) {
        assembly ("memory-safe") {
            active := tload(_IN_HOOK_SLOT)
        }
    }

    function _setInHook(bool active) internal {
        assembly ("memory-safe") {
            tstore(_IN_HOOK_SLOT, active)
        }
    }

    function _lock() internal {
        _checkUnlocked();
        assembly ("memory-safe") {
            tstore(_LOCK_SLOT, address())
        }
    }

    function _unlock() internal {
        assembly ("memory-safe") {
            tstore(_LOCK_SLOT, 0)
        }
    }

    function _checkUnlocked() internal view {
        assembly ("memory-safe") {
            if tload(_LOCK_SLOT) {
                mstore(0x00, 0xab143c06) // `Reentrancy()`.
                revert(0x1c, 0x04)
            }
        }
    }

    // ---------------------------------------------------------------- custodians

    function _isCustodian(address who) internal view returns (bool) {
        return _custodianIndex(who) != 0;
    }

    /// 1 to 4 for a custodian, 0 for anyone else (zero is never a custodian).
    function _custodianIndex(address who) internal view returns (uint256) {
        if (who == address(0)) return 0;
        if (who == _custodian0) return 1;
        if (who == _custodian1) return 2;
        if (who == _custodian2) return 3;
        if (who == _custodian3) return 4;
        return 0;
    }

    function _custodianList() internal view returns (address[4] memory) {
        return [_custodian0, _custodian1, _custodian2, _custodian3];
    }

    /// Raised on every non-release rise of pool `id`'s fees per share.
    function _bumpEpoch(uint256 id) internal {
        assembly ("memory-safe") {
            let at := add(_FLASH_SLOT, mul(id, 9))
            tstore(at, add(tload(at), 1))
        }
    }

    function _epoch(uint256 id) internal view returns (uint256 value) {
        assembly ("memory-safe") {
            value := tload(add(_FLASH_SLOT, mul(id, 9)))
        }
    }

    /// Shares of pool `id` enter custodian `k`: refused when the pool's fees rose since shares
    /// of it first left that same custodian in this transaction and are not all back yet.
    /// Each custodian keeps its own record, so one custodian's lent units cannot be covered
    /// by shares put into another.
    function _enterCustodian(uint256 id, uint256 k, uint256 amount) internal {
        uint256 base;
        uint256 at;
        uint256 epoch;
        uint256 leftAt;
        uint256 outstanding;
        assembly ("memory-safe") {
            base := add(_FLASH_SLOT, mul(id, 9))
            at := add(base, sub(mul(k, 2), 1))
            epoch := tload(base)
            leftAt := tload(at)
            outstanding := tload(add(at, 1))
        }
        if (leftAt == 0) return;
        if (epoch + 1 > leftAt) revert FlashedCustodian();
        outstanding -= amount < outstanding ? amount : outstanding;
        assembly ("memory-safe") {
            tstore(add(at, 1), outstanding)
            if iszero(outstanding) { tstore(at, 0) }
        }
    }

    /// Shares of pool `id` leave custodian `k`: its first leave records the epoch.
    function _leaveCustodian(uint256 id, uint256 k, uint256 amount) internal {
        assembly ("memory-safe") {
            let base := add(_FLASH_SLOT, mul(id, 9))
            let at := add(base, sub(mul(k, 2), 1))
            if iszero(tload(at)) { tstore(at, add(tload(base), 1)) }
            tstore(add(at, 1), add(tload(add(at, 1)), amount))
        }
    }

    // ---------------------------------------------------------------- shared accounting helpers

    function _releaseAll(Pool storage p, uint256 count) internal {
        uint256 mask = p.releaseMask;
        if (mask == 0) return;
        for (uint256 index; index < count; index++) {
            if (mask & (1 << index) == 0) continue;
            _release(p, index);
        }
    }

    function _release(Pool storage p, uint256 index) internal {
        uint256 bit = 1 << index;
        if (p.releaseMask & bit == 0) return;
        Release storage rel = _releaseOf(p, index);
        uint256 due = _due(rel);
        // Moving `last` only when something is released keeps a busy pool on the straight line.
        if (due == 0) return;
        rel.last = uint48(block.timestamp);
        uint256 remaining = rel.amount - due;
        rel.amount = uint128(remaining);
        if (remaining == 0) p.releaseMask &= ~uint16(bit);
        p.feesPerShare[index] += due.fullMulDiv(Q128, p.supply);
    }

    function _releaseOf(Pool storage p, uint256 index) internal view returns (Release storage) {
        if (index < 8) return p.releases[index];
        return p.extraReleases[index - 8];
    }

    function _due(Release memory release) internal view returns (uint256) {
        if (release.amount == 0) return 0;
        if (block.timestamp >= release.end) return release.amount;
        uint256 elapsed = block.timestamp - release.last;
        return uint256(release.amount) * elapsed / (release.end - release.last);
    }

    function _settleToken(
        uint256 id,
        Pool storage p,
        uint256 index,
        address holder,
        uint256 holderShares
    ) internal {
        uint256 fps = p.feesPerShare[index];
        HolderFee storage hf = holderFees[id][holder][index];
        uint256 prev = hf.settledAt;
        if (fps == prev) return;
        if (holderShares != 0) {
            hf.earned += holderShares.fullMulDiv(fps - prev, Q128);
        }
        hf.settledAt = fps;
    }

    function _unreleased(Pool storage p, uint256 index) internal view returns (uint256) {
        if (p.releaseMask & (1 << index) == 0) return 0;
        Release memory rel = _releaseOf(p, index);
        return rel.amount - _due(rel);
    }

    function _checkBalanceCap(Pool storage p, uint256 index, uint256 amount) internal view {
        uint256 held = _readStored(p, index) + _unreleased(p, index);
        if (amount > type(uint128).max - held) revert BalanceTooHigh();
    }

    function _pullToken(address token, uint256 amount, bool maybeShare) internal {
        if (amount == 0) return;
        if (maybeShare) {
            uint256 shareId = _idOf[token];
            if (shareId != 0) {
                _moveShare(shareId, token, msg.sender, address(this), amount);
                return;
            }
        }
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    function _pushToken(address token, address to, uint256 amount, bool maybeShare) internal {
        if (amount == 0) return;
        if (maybeShare) {
            uint256 shareId = _idOf[token];
            if (shareId != 0) {
                _moveShare(shareId, token, address(this), to, amount);
                return;
            }
        }
        token.safeTransfer(to, amount);
    }

    function _moveShare(
        uint256 shareId,
        address shareToken,
        address from,
        address to,
        uint256 amount
    ) internal {
        Pool storage b = pools[shareId];
        uint256 count = b.flags & FLAG_COUNT_MASK;
        _releaseAll(b, count);
        address party = from == address(this) ? to : from;
        uint256 partyShares = IndexShare(shareToken).balanceOf(party);
        for (uint256 index; index < count; index++) {
            _settleToken(shareId, b, index, party, partyShares);
        }
        // A shared pool never holds shares itself (depth one), so it has nothing to sync.
        uint256 toIndex = _custodianIndex(to);
        if (toIndex != 0) _enterCustodian(shareId, toIndex, amount);
        uint256 fromIndex = _custodianIndex(from);
        if (fromIndex != 0) _leaveCustodian(shareId, fromIndex, amount);
        IndexShare(shareToken).poolsMove(from, to, amount);
    }

    function _syncAll(uint256 outerId, Pool storage outer, uint256 count) internal {
        uint256 mask = outer.innerMask;
        if (mask == 0) return;
        for (uint256 index; index < count; index++) {
            if (mask & (1 << index) == 0) continue;
            _syncInner(outerId, outer, index);
        }
    }

    function _syncInner(uint256 outerId, Pool storage outer, uint256 outerIndex) internal {
        InnerPool memory inner = innerPools[outerId][outerIndex];
        Pool storage innerPool = pools[inner.poolId];
        _releaseAll(innerPool, inner.tokenCount);
        uint256 held = _readStored(outer, outerIndex);
        uint256 supply = outer.supply;
        uint256[8] storage settled = poolSettledAt[inner.poolId][outerId];
        for (uint256 i; i < inner.tokenCount; i++) {
            uint256 innerFps = innerPool.feesPerShare[i];
            uint256 prev = settled[i];
            if (innerFps == prev) continue;
            if (held != 0) {
                if (supply != 0) {
                    uint256 delta = held.fullMulDiv(innerFps - prev, supply);
                    if (delta != 0) {
                        uint256 feeIdx = (uint256(inner.feeMap) >> (i * 8)) & 0xff;
                        outer.feesPerShare[feeIdx] += delta;
                        // Cannot tell this transaction's inner fees from older ones cheaply,
                        // so any pass-through after an inner fee rise counts.
                        if (_epoch(inner.poolId) != 0) _bumpEpoch(outerId);
                    }
                }
            }
            settled[i] = innerFps;
        }
    }

    function _readStored(Pool storage p, uint256 index) internal view returns (uint256) {
        return p.stored[index];
    }

    function _writeStored(Pool storage p, uint256 index, uint256 value) internal {
        p.stored[index] = uint128(value);
    }

    function _scale(uint8 scaleExp) internal pure returns (uint256) {
        unchecked {
            return 10 ** uint256(scaleExp);
        }
    }

    function _minimumRaw(uint8 scaleExp) internal pure returns (uint256) {
        uint256 scale = _scale(scaleExp);
        if (scale >= _MIN_BALANCE) return 1;
        return _MIN_BALANCE / scale;
    }

    function _index(uint256 id, Pool storage p, address token) internal view returns (uint256) {
        uint256 found = slot[id][token];
        if (found == 0) revert UnknownToken();
        uint256 index = found - 1;
        if (index >= (p.flags & FLAG_COUNT_MASK)) revert UnknownToken();
        return index;
    }

    function _feeIndex(uint256 id, address token) internal view returns (uint256) {
        uint256 found = slot[id][token];
        if (found == 0) revert UnknownToken();
        return found - 1;
    }

    function _known(uint256 id) internal view {
        if (id == 0) revert UnknownPool();
        if (id > _poolCount) revert UnknownPool();
    }

    function _pool(uint256 id) internal view returns (Pool storage) {
        _known(id);
        return pools[id];
    }

    function _startedPool(uint256 id) internal view returns (Pool storage p) {
        p = _pool(id);
        if (p.flags & FLAG_STARTED == 0) revert NotStarted();
    }
}
