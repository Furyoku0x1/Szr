// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexHookCalls } from "../interfaces/IIndexHook.sol";
import { IIndexPoolsHook } from "../interfaces/IIndexPoolsHook.sol";
import { ISzrLiquidity } from "../interfaces/ISzrModules.sol";
import { IndexMath } from "./IndexMath.sol";
import { IndexShare } from "./IndexShare.sol";

interface IIndexPoolsToken {
    function decimals() external view returns (uint8);
}

/// @notice Singleton contract holding every weighted index pool, sharing custody and net
/// settlement while keeping each pool's reserves, weights, fee, outflow limit and claimable
/// fees isolated.
/// @dev Spec: `docs/specs/index-singleton.md`. Reserves are never commingled: a swap on pool A
/// can never take more of a token than pool A records. Pricing calls `IndexMath` in the exact
/// order and rounding direction of `IndexPool`. Swap fees (less the protocol cut) and released
/// donations accrue to `feesPerShare` and are collected by holders rather than compounded.
contract IndexPools is ReentrancyGuardTransient {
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
        // Slot 1: share supply and bitmask of tokens with an unreleased donation.
        uint128 supply;
        uint8 releaseMask;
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
        uint256[8] feesPerShare;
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

    uint256 public constant MIN_TOKENS = 2;
    uint256 public constant MAX_TOKENS = 8;
    uint256 public constant MIN_WEIGHT = 1e16;
    uint256 public constant MIN_SWAP_FEE = 1e13;
    uint256 public constant MAX_SWAP_FEE = 1e17;
    uint256 public constant MAX_IN_RATIO = 30e16;
    uint256 public constant MAX_OUT_RATIO = 30e16;
    uint256 public constant MIN_TRADE = 1e6;
    uint256 public constant MIN_BALANCE = 1e6;
    uint256 public constant DEAD_SHARES = 1e6;
    uint256 public constant PROTOCOL_CUT_BPS = 1500;
    uint256 public constant DONATION_CUT_BPS = 3000;
    uint256 public constant DONATION_RELEASE = 24 hours;
    uint256 public constant MAX_HOOK_GAS = 8_000_000;
    uint256 public constant MIN_START_SHARES = 1e12;
    uint256 public constant MIN_START_INDEX = 1e12;
    uint256 public constant OUTFLOW_WINDOW = 24 hours;
    uint256 public constant OUTFLOW_FLOOR = 70e16;
    uint256 public constant HOOK_CALL_GAS = 10_000;
    uint256 public constant CALLS_GAS = 30_000;
    uint256 public constant MAX_STEPS = 8;
    uint256 public constant CHAIN = type(uint256).max;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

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

    ISzrLiquidity public immutable liquidity;
    address public immutable protocol;
    address public immutable shareImplementation;

    uint256 public poolCount;
    bool public openHooks;
    mapping(address hook => uint32) public approvedHookGas;
    mapping(address token => uint256) public owed;
    mapping(address holder => mapping(address token => uint256)) public deferred;
    mapping(address share => uint256) public idOf;

    mapping(uint256 id => Pool) internal pools;
    mapping(uint256 id => mapping(address token => uint256)) internal slot;
    mapping(uint256 id => mapping(address holder => HolderFee[8])) internal holderFees;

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

    constructor(ISzrLiquidity liquidity_, address protocol_) {
        if (address(liquidity_) == address(0)) revert ZeroAddress();
        if (protocol_ == address(0)) revert ZeroAddress();
        liquidity = liquidity_;
        protocol = protocol_;
        shareImplementation = address(new IndexShare());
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

    /// @notice `gas` of zero removes the approval. Pools already created keep their hook.
    function setHookApproved(address hook, uint32 gas) external {
        _onlyManager();
        if (hook == address(0)) revert ZeroAddress();
        if (gas > MAX_HOOK_GAS) revert InvalidHookGas();
        approvedHookGas[hook] = gas;
        emit HookApproved(hook, gas);
    }

    /// @notice On: a creator may attach any hook. It can be turned back off.
    function setOpenHooks(bool open) external {
        _onlyManager();
        openHooks = open;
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
    ) external nonReentrant returns (uint256 id) {
        if (tokens_.length < MIN_TOKENS) revert InvalidTokenCount();
        if (tokens_.length > MAX_TOKENS) revert InvalidTokenCount();
        if (weights_.length != tokens_.length) revert LengthMismatch();
        if (swapFee < MIN_SWAP_FEE) revert InvalidSwapFee();
        if (swapFee > MAX_SWAP_FEE) revert InvalidSwapFee();
        id = ++poolCount;
        bool approved = _initPool(id, tokens_, weights_, swapFee, hook, hookGas);
        address share = _deployShare(id, name, symbol);
        emit PoolCreated(id, share, msg.sender, hook, approved);
    }

    /// @notice The first deposit, by the creator, who chooses the share count.
    function start(uint256 id, uint256[] calldata amounts, uint256 shares, uint256 deadline)
        external
        nonReentrant
    {
        Pool storage p = _pool(id);
        if (block.timestamp > deadline) revert Expired();
        if (msg.sender != p.creator) revert NotCreator();
        if (p.flags & FLAG_STARTED != 0) revert AlreadyStarted();
        if (shares < MIN_START_SHARES) revert InvalidShares();
        if (shares > type(uint128).max) revert InvalidShares();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (amounts.length != count) revert LengthMismatch();
        p.flags |= FLAG_STARTED;
        p.supply = uint128(shares);
        for (uint256 index; index < count; index++) {
            TokenConfig memory cfg = p.tokens[index];
            // A thousand times the minimum keeps a fresh pool far from where one unit counts.
            if (amounts[index] < 1000 * _minimumRaw(cfg.scaleExp)) revert StartTooSmall();
            _checkBalanceCap(p, index, amounts[index]);
            _pullToken(cfg.token, amounts[index]);
            _writeStored(p, index, amounts[index]);
        }
        IndexShare share = IndexShare(p.share);
        share.mint(DEAD, DEAD_SHARES);
        share.mint(msg.sender, shares - DEAD_SHARES);
        if (_growthIndex(p, shares) < MIN_START_INDEX) revert InvalidShares();
        emit Started(id, msg.sender, shares, amounts);
    }

    /// @notice Mints `shares` for the same fraction of every token, each rounded up.
    function join(uint256 id, uint256 shares, uint256[] calldata maxIn, uint256 deadline)
        external
        nonReentrant
    {
        Pool storage p = _ready(id, deadline);
        if (shares == 0) revert ZeroAmount();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (maxIn.length != count) revert LengthMismatch();
        uint256 supply = p.supply;
        if (shares > type(uint128).max - supply) revert InvalidShares();
        IndexShare share = _releaseAndSettleCaller(id, p, count);
        uint256[] memory amounts = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 bal = _readStored(p, index);
            uint256 amount = bal.fullMulDivUp(shares, supply);
            if (amount > maxIn[index]) revert Slippage();
            _checkBalanceCap(p, index, amount);
            _pullToken(p.tokens[index].token, amount);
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
    ) external nonReentrant {
        Pool storage p = _ready(id, deadline);
        if (shares == 0) revert ZeroAmount();
        uint256 count = p.flags & FLAG_COUNT_MASK;
        if (minOut.length != count) revert LengthMismatch();
        uint256 mask = _deferMask(id, deferring);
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
                deferred[msg.sender][p.tokens[index].token] += amount;
            }
        }
        // Balances and supply are final before any token leaves.
        for (uint256 index; index < count; index++) {
            if (mask & (1 << index) != 0) continue;
            if (amounts[index] == 0) continue;
            p.tokens[index].token.safeTransfer(msg.sender, amounts[index]);
        }
        emit Exited(id, msg.sender, shares, amounts, mask);
    }

    /// @notice Pays what earlier `exit` calls deferred of `token`.
    function claim(address token) external returns (uint256 amount) {
        return _claim(token, msg.sender);
    }

    /// @notice Pays the caller's deferred `token` to `recipient`.
    function claim(address token, address recipient) external returns (uint256 amount) {
        if (recipient == address(0)) revert InvalidRecipient();
        if (recipient == address(this)) revert InvalidRecipient();
        return _claim(token, recipient);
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

    /// @notice Sends the protocol's cut of `token` to `protocol`. Anyone may call it.
    function payProtocol(address token) external nonReentrant returns (uint256 paid) {
        paid = owed[token];
        if (paid == 0) return 0;
        owed[token] = 0;
        token.safeTransfer(protocol, paid);
        emit ProtocolPaid(token, paid);
    }

    /// @notice Gives `amount` of `token` to pool `id`'s shares, less the protocol's 30%,
    /// released into `feesPerShare` over `DONATION_RELEASE`.
    function donate(uint256 id, address token, uint256 amount) external nonReentrant {
        Pool storage p = _startedPool(id);
        uint256 index = _index(id, token);
        if (amount == 0) revert ZeroAmount();
        _release(p, index);
        _checkBalanceCap(p, index, amount);
        _pullToken(token, amount);
        uint256 cut = amount * DONATION_CUT_BPS / 10_000;
        owed[token] += cut;
        uint256 added = amount - cut;
        Release storage rel = p.releases[index];
        uint256 held = rel.amount;
        rel.end = uint48(block.timestamp + _timeLeft(held, rel.end, added));
        rel.amount = uint128(held + added);
        rel.last = uint48(block.timestamp);
        p.releaseMask |= uint8(1 << index);
        emit Donated(id, msg.sender, token, amount, cut);
    }

    /// @notice Releases what is due, settles the caller and pays its earned fees for each
    /// listed token. Pays `msg.sender` only, so a blocklist cannot be bypassed.
    function collect(uint256 id, address[] calldata tokenList)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        Pool storage p = _startedPool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        _releaseAll(p, count);
        uint256 holderShares = IndexShare(p.share).balanceOf(msg.sender);
        amounts = new uint256[](tokenList.length);
        for (uint256 i; i < tokenList.length; i++) {
            uint256 index = _index(id, tokenList[i]);
            _settleToken(id, p, index, msg.sender, holderShares);
            HolderFee storage hf = holderFees[id][msg.sender][index];
            uint256 amount = hf.earned;
            if (amount == 0) continue;
            hf.earned = 0;
            amounts[i] = amount;
        }
        for (uint256 i; i < tokenList.length; i++) {
            if (amounts[i] == 0) continue;
            tokenList[i].safeTransfer(msg.sender, amounts[i]);
            emit Collected(id, msg.sender, tokenList[i], amounts[i]);
        }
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
        uint256 id = idOf[msg.sender];
        if (id == 0) revert NotShare();
        if (amount == 0) return;
        // Let the share token revert with InsufficientBalance if the sender lacks shares.
        if (amount > fromBalance) return;
        Pool storage p = pools[id];
        uint256 count = p.flags & FLAG_COUNT_MASK;
        _releaseAll(p, count);
        for (uint256 index; index < count; index++) {
            _settleToken(id, p, index, from, fromBalance);
            _settleToken(id, p, index, to, toBalance);
            HolderFee storage fromFee = holderFees[id][from][index];
            uint256 fromEarned = fromFee.earned;
            if (fromEarned == 0) continue;
            uint256 moved = fromEarned.fullMulDiv(amount, fromBalance);
            if (moved == 0) continue;
            fromFee.earned = fromEarned - moved;
            holderFees[id][to][index].earned += moved;
        }
    }

    // ---------------------------------------------------------------- views

    function pool(uint256 id) external view nonReadReentrant returns (PoolInfo memory info) {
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

    function totalSupply(uint256 id) external view nonReadReentrant returns (uint256) {
        return pools[id].supply;
    }

    function tokens(uint256 id) external view returns (address[] memory list) {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        list = new address[](count);
        for (uint256 index; index < count; index++) {
            list[index] = p.tokens[index].token;
        }
    }

    function weights(uint256 id) external view returns (uint256[] memory list) {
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
        nonReadReentrant
        returns (uint256)
    {
        Pool storage p = _pool(id);
        uint256 index = _index(id, token);
        if (p.releaseMask & (1 << index) == 0) return 0;
        Release memory rel = p.releases[index];
        return rel.amount - _due(rel);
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
        (uint256 indexIn, uint256 indexOut) = _pair(id, tokenIn, tokenOut);
        uint256 balanceOut = _readStored(p, indexOut);
        Quote memory quote = _price(p, indexIn, indexOut, amount, exactIn);
        (Level memory level,) = _levelNow(p, indexOut, balanceOut);
        _checkOutflow(p, balanceOut - quote.amountOut, level);
        return (quote.amountIn, quote.amountOut);
    }

    /// @notice Invariant per share, WAD.
    function growthIndex(uint256 id) external view nonReadReentrant returns (uint256) {
        Pool storage p = _pool(id);
        uint256 supply = p.supply;
        if (supply == 0) revert NotStarted();
        return _growthIndex(p, supply);
    }

    function previewJoin(uint256 id, uint256 shares)
        external
        view
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        return _preview(id, shares, true);
    }

    function previewExit(uint256 id, uint256 shares)
        external
        view
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        return _preview(id, shares, false);
    }

    /// @notice Fees per share for `token` in pool `id`, Q128, including what is due to release.
    function feesPerShare(uint256 id, address token)
        external
        view
        nonReadReentrant
        returns (uint256)
    {
        Pool storage p = _pool(id);
        return _feesPerShareNow(p, _index(id, token));
    }

    /// @notice What `collect` would pay `holder` now for each token of pool `id`.
    function earned(uint256 id, address holder)
        external
        view
        nonReadReentrant
        returns (uint256[] memory amounts)
    {
        Pool storage p = _pool(id);
        uint256 count = p.flags & FLAG_COUNT_MASK;
        amounts = new uint256[](count);
        uint256 holderShares = IndexShare(p.share).balanceOf(holder);
        for (uint256 index; index < count; index++) {
            uint256 fps = _feesPerShareNow(p, index);
            HolderFee storage hf = holderFees[id][holder][index];
            uint256 total = hf.earned;
            if (holderShares != 0) {
                total += holderShares.fullMulDiv(fps - hf.settledAt, Q128);
            }
            amounts[index] = total;
        }
    }

    // ---------------------------------------------------------------- creation helpers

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
        share = LibClone.cloneDeterministic(shareImplementation, bytes32(id));
        pools[id].share = share;
        idOf[share] = id;
        IndexShare(share).initialize(name, symbol);
    }

    function _onlyManager() internal view {
        if (msg.sender != liquidity.manager()) revert NotManager();
    }

    function _resolveHook(address hook, uint32 hookGas)
        internal
        view
        returns (uint32 gas, bool approved, uint8 hookFlags)
    {
        if (hook == address(0)) return (0, false, 0);
        gas = approvedHookGas[hook];
        approved = gas != 0;
        if (!approved) {
            if (!openHooks) revert HookNotApproved();
            gas = hookGas;
        }
        if (gas == 0) revert InvalidHookGas();
        if (gas > MAX_HOOK_GAS) revert InvalidHookGas();
        uint256 mode;
        bytes4 selector = IIndexHookCalls.indexHookCalls.selector;
        // Any missing, failing, over-gas or non-word answer keeps both calls, so a
        // misbehaving hook can neither block creation nor skip a call by accident.
        assembly ("memory-safe") {
            mstore(0, selector)
            if staticcall(CALLS_GAS, hook, 0, 4, 0, 32) {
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
        for (uint256 index; index < tokens_.length; index++) {
            address token = tokens_[index];
            uint256 weight = weights_[index];
            if (token == address(0)) revert NativeToken();
            if (token <= previous) revert UnsortedTokens();
            if (idOf[token] != 0) revert ShareAsToken();
            if (weight < MIN_WEIGHT) revert WeightTooLow();
            uint8 decimals = IIndexPoolsToken(token).decimals();
            if (decimals > 18) revert TooManyDecimals();
            p.tokens[index] = TokenConfig(token, uint64(weight), 18 - decimals);
            slot[id][token] = index + 1;
            previous = token;
            total += weight;
        }
        if (total != 1e18) revert WeightsNotWhole();
    }

    // ---------------------------------------------------------------- swap phases

    /// Validates everything that needs no pricing before any hook is called.
    function _validateSteps(Step[] calldata steps, address recipient, uint256 deadline)
        internal
        view
    {
        if (block.timestamp > deadline) revert Expired();
        if (recipient == address(this)) revert InvalidRecipient();
        uint256 stepCount = steps.length;
        if (stepCount == 0) revert InvalidStepCount();
        if (stepCount > MAX_STEPS) revert InvalidStepCount();
        bool nested = _inHook();
        for (uint256 i; i < stepCount; i++) {
            Step calldata step = steps[i];
            Pool storage p = _startedPool(step.id);
            _pair(step.id, step.tokenIn, step.tokenOut);
            if (step.amount == CHAIN) {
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
        }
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
            uint8 flags = p.flags;
            if (flags & flag == 0) continue;
            bytes memory data = isBefore
                ? abi.encodeCall(
                    IIndexPoolsHook.beforeSwap,
                    (step.id, msg.sender, step.tokenIn, step.tokenOut)
                )
                : abi.encodeCall(
                    IIndexPoolsHook.afterSwap,
                    (
                        step.id,
                        msg.sender,
                        step.tokenIn,
                        step.tokenOut,
                        amountsIn[i],
                        amountsOut[i]
                    )
                );
            _runHook(hook, p.hookGas, flags & FLAG_APPROVED != 0, isBefore, data);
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
        for (uint256 i; i < stepCount; i++) {
            Step calldata step = steps[i];
            uint256 amount = step.amount;
            if (amount == CHAIN) amount = amountsOut[i - 1];
            (uint256 amountIn, uint256 amountOut) = _bookStep(step, amount);
            amountsIn[i] = amountIn;
            amountsOut[i] = amountOut;
            netCount = _addNet(netTokens, netDeltas, netCount, step.tokenIn, int256(amountIn));
            netCount =
                _addNet(netTokens, netDeltas, netCount, step.tokenOut, -int256(amountOut));
        }
        for (uint256 k; k < netCount; k++) {
            int256 delta = netDeltas[k];
            if (delta > 0) _pullToken(netTokens[k], uint256(delta));
        }
        for (uint256 k; k < netCount; k++) {
            int256 delta = netDeltas[k];
            if (delta < 0) netTokens[k].safeTransfer(recipient, uint256(-delta));
        }
    }

    function _bookStep(Step calldata step, uint256 amount)
        internal
        returns (uint256 amountIn, uint256 amountOut)
    {
        Pool storage p = pools[step.id];
        (uint256 indexIn, uint256 indexOut) = _pair(step.id, step.tokenIn, step.tokenOut);
        _release(p, indexIn);
        _release(p, indexOut);
        uint256 balanceIn = _readStored(p, indexIn);
        uint256 balanceOut = _readStored(p, indexOut);
        Quote memory quote = _price(p, indexIn, indexOut, amount, step.exactIn);
        amountIn = quote.amountIn;
        amountOut = quote.amountOut;
        if (step.exactIn) {
            if (amountOut < step.limit) revert Slippage();
        } else {
            if (amountIn > step.limit) revert Slippage();
        }
        _checkBalanceCap(p, indexIn, amountIn);
        // Both tokens are touched, so a level can never be recorded after an inflow that
        // the same window has already seen.
        _touch(p, indexIn, balanceIn);
        _checkOutflow(p, balanceOut - amountOut, _touch(p, indexOut, balanceOut));
        owed[step.tokenIn] += quote.cut;
        uint256 holderFee = quote.paidFee - quote.cut;
        if (holderFee != 0) {
            p.feesPerShare[indexIn] += holderFee.fullMulDiv(Q128, p.supply);
        }
        _writeStored(p, indexIn, balanceIn + amountIn - quote.paidFee);
        _writeStored(p, indexOut, balanceOut - amountOut);
        emit Swapped(
            step.id, msg.sender, step.tokenIn, step.tokenOut, amountIn, amountOut, p.swapFee
        );
    }

    function _addNet(
        address[] memory netTokens,
        int256[] memory netDeltas,
        uint256 netCount,
        address token,
        int256 delta
    ) internal pure returns (uint256) {
        for (uint256 k; k < netCount; k++) {
            if (netTokens[k] == token) {
                netDeltas[k] += delta;
                return netCount;
            }
        }
        netTokens[netCount] = token;
        netDeltas[netCount] = delta;
        return netCount + 1;
    }

    // ---------------------------------------------------------------- hooks

    /// Runs a single hook call under the singleton gas rule. `data` is already encoded so
    /// `gasleft()` is measured immediately before the call.
    function _runHook(
        address hook,
        uint256 hookGas,
        bool approved,
        bool isBefore,
        bytes memory data
    ) internal {
        uint256 full = hookGas * 64 / 63 + HOOK_CALL_GAS;
        uint256 available = gasleft();
        bool strict;
        uint256 gasToGive = hookGas;
        if (available < full) {
            if (!approved) revert InsufficientGas();
            strict = true;
            gasToGive = available;
        }
        bool canBlock;
        if (approved) canBlock = isBefore;
        _setInHook(true);
        (bool ok, bool blocked) = _callHook(hook, gasToGive, data, canBlock);
        _setInHook(false);
        if (blocked) revert HookBlocked();
        if (strict) {
            if (!ok) revert InsufficientGas();
        }
    }

    /// Calls the hook and copies at most four bytes of return data so a hostile hook cannot
    /// return-bomb the caller.
    function _callHook(address target, uint256 gasAmount, bytes memory data, bool canBlock)
        internal
        returns (bool ok, bool blocked)
    {
        uint256 refusal = uint32(IIndexPoolsHook.Blocked.selector);
        assembly ("memory-safe") {
            ok := call(gasAmount, target, 0, add(data, 0x20), mload(data), 0, 0)
            if iszero(ok) {
                if canBlock {
                    if eq(returndatasize(), 4) {
                        returndatacopy(0, 0, 4)
                        blocked := eq(shr(224, mload(0)), refusal)
                    }
                }
            }
        }
    }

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
        quote.cut = quote.paidFee * PROTOCOL_CUT_BPS / 10_000;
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
        if (amount * scaleIn < MIN_TRADE) revert TradeTooSmall();
        paidFee = amount.mulWadUp(fee);
        uint256 out = IndexMath.outGivenExactIn(
            balanceIn * scaleIn,
            inCfg.weight,
            balanceOut * scaleOut,
            outCfg.weight,
            (amount - paidFee) * scaleIn
        );
        if (out < MIN_TRADE) revert TradeTooSmall();
        // Bound what the pool gives as well as what it takes, matching `IndexPool`.
        if (out > (balanceOut * scaleOut).mulWad(MAX_OUT_RATIO)) {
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
        if (amount * scaleOut < MIN_TRADE) revert TradeTooSmall();
        uint256 needed = IndexMath.inGivenExactOut(
            balanceIn * scaleIn,
            inCfg.weight,
            balanceOut * scaleOut,
            outCfg.weight,
            amount * scaleOut
        );
        if (needed < MIN_TRADE) revert TradeTooSmall();
        if (needed > (balanceIn * scaleIn).mulWad(MAX_IN_RATIO)) revert IndexMath.MaxInRatio();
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
        window = uint32(block.timestamp / OUTFLOW_WINDOW + 1);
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

    function _aboveFloor(
        uint256 newBalance,
        uint256 balance,
        uint256 levelSupply,
        uint256 supply
    ) internal pure returns (bool) {
        return IndexMath.productAtLeast(newBalance * 100, levelSupply, balance * 70, supply);
    }

    // ---------------------------------------------------------------- donations and fees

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
        Release storage rel = p.releases[index];
        uint256 due = _due(rel);
        // Moving `last` only when something is released keeps a busy pool on the straight line.
        if (due == 0) return;
        rel.last = uint48(block.timestamp);
        uint256 remaining = rel.amount - due;
        rel.amount = uint128(remaining);
        if (remaining == 0) p.releaseMask &= ~uint8(bit);
        p.feesPerShare[index] += due.fullMulDiv(Q128, p.supply);
    }

    function _timeLeft(uint256 held, uint256 end, uint256 added)
        internal
        view
        returns (uint256)
    {
        if (held == 0) return DONATION_RELEASE;
        uint256 left = end - block.timestamp;
        uint256 total = held * left + added * DONATION_RELEASE;
        return total / (held + added);
    }

    function _due(Release memory release) internal view returns (uint256) {
        if (release.amount == 0) return 0;
        if (block.timestamp >= release.end) return release.amount;
        uint256 elapsed = block.timestamp - release.last;
        return uint256(release.amount) * elapsed / (release.end - release.last);
    }

    function _feesPerShareNow(Pool storage p, uint256 index) internal view returns (uint256) {
        uint256 fps = p.feesPerShare[index];
        if (p.releaseMask & (1 << index) == 0) return fps;
        uint256 due = _due(p.releases[index]);
        if (due == 0) return fps;
        return fps + due.fullMulDiv(Q128, p.supply);
    }

    function _releaseAndSettleCaller(uint256 id, Pool storage p, uint256 count)
        internal
        returns (IndexShare share)
    {
        _releaseAll(p, count);
        share = IndexShare(p.share);
        uint256 holderShares = share.balanceOf(msg.sender);
        for (uint256 index; index < count; index++) {
            _settleToken(id, p, index, msg.sender, holderShares);
        }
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

    // ---------------------------------------------------------------- accounting helpers

    function _claim(address token, address recipient)
        internal
        nonReentrant
        returns (uint256 amount)
    {
        amount = deferred[msg.sender][token];
        if (amount == 0) return 0;
        deferred[msg.sender][token] = 0;
        token.safeTransfer(recipient, amount);
        emit Claimed(msg.sender, token, recipient, amount);
    }

    function _checkBalanceCap(Pool storage p, uint256 index, uint256 amount) internal view {
        uint256 held = _readStored(p, index) + uint256(p.releases[index].amount);
        if (amount > type(uint128).max - held) revert BalanceTooHigh();
    }

    function _pullToken(address token, uint256 amount) internal {
        if (amount == 0) return;
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != before + amount) revert TransferMismatch();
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

    function _deferMask(uint256 id, address[] calldata deferring)
        internal
        view
        returns (uint256 mask)
    {
        for (uint256 index; index < deferring.length; index++) {
            mask |= 1 << _index(id, deferring[index]);
        }
    }

    function _pair(uint256 id, address tokenIn, address tokenOut)
        internal
        view
        returns (uint256 indexIn, uint256 indexOut)
    {
        if (tokenIn == tokenOut) revert SameToken();
        indexIn = _index(id, tokenIn);
        indexOut = _index(id, tokenOut);
    }

    function _index(uint256 id, address token) internal view returns (uint256) {
        uint256 found = slot[id][token];
        if (found == 0) revert UnknownToken();
        return found - 1;
    }

    function _minimumRaw(uint8 scaleExp) internal pure returns (uint256) {
        uint256 scale = _scale(scaleExp);
        if (scale >= MIN_BALANCE) return 1;
        return MIN_BALANCE / scale;
    }

    function _known(uint256 id) internal view {
        if (id == 0) revert UnknownPool();
        if (id > poolCount) revert UnknownPool();
    }

    function _pool(uint256 id) internal view returns (Pool storage) {
        _known(id);
        return pools[id];
    }

    function _startedPool(uint256 id) internal view returns (Pool storage p) {
        p = _pool(id);
        if (p.flags & FLAG_STARTED == 0) revert NotStarted();
    }

    function _ready(uint256 id, uint256 deadline) internal view returns (Pool storage p) {
        p = _pool(id);
        if (block.timestamp > deadline) revert Expired();
        if (p.flags & FLAG_STARTED == 0) revert NotStarted();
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
}
