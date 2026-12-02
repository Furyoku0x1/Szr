// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IndexPool } from "./IndexPool.sol";
import { IndexPoolFactory } from "./IndexPoolFactory.sol";
import { IndexMetric } from "./IndexMetric.sol";

/// @notice Everything the index balancer keeps, shared by the balancer and its settings
/// module, which the balancer reaches by delegatecall. Only this contract declares storage,
/// so both read the same slots; never add state to either of the others.
abstract contract IndexBalancerState {
    struct Route {
        bool metric; // false: a Uniswap v4 pool. true: a Metric pool.
        PoolKey venue; // v4: the pool of the token and the unit, with no hook
        address pool; // Metric: the pool of the token and the unit
    }

    struct Limits {
        uint128 minimumGap;
        uint128 minimumProfit;
    }

    struct Bench {
        uint64 until;
        uint192 gap;
    }

    uint256 public constant MAX_VENUES = 3;
    /// @dev The least tick spacing a v4 venue may have: a finer one can be stuffed with
    /// enough dust positions to make the sizing walk run out of gas.
    uint256 internal constant MIN_SPACING = 10;
    uint256 public constant CHANGE_DELAY = 24 hours;
    /// @dev A route is kept in one word. A v4 route holds its fee and tick spacing: its
    /// tokens are the route's token and the unit, and it has no hook, so the rest of its key
    /// is known. A Metric route holds its pool in the low 160 bits, the Metric flag, and
    /// whether the route's token is the Metric pool's token0.
    uint256 internal constant FEE_SHIFT = 160;
    uint256 internal constant SPACING_SHIFT = 184;
    uint256 internal constant METRIC_FLAG = 1 << 208;
    uint256 internal constant TOKEN_FIRST = 1 << 209;
    /// The least gap acted on, as a multiple of the pool's swap fee (WAD).
    uint256 public constant FEE_FLOOR = 2e18;
    /// @dev The arbitrage hook's figures: the walk's gas, and the least a try is started with.
    /// Measured under both rule sets (`docs/specs/index-balancer-amsterdam.md`): a walk costs
    /// 85,000 plain and 231,000 where it is cut at this cap, the same to within 2% under
    /// EIP-8037, so the walk's figure stands. A first try costs 0.63M to 0.74M under today's
    /// rules and 1.75M to 1.81M under EIP-8037 (every new slot is state gas, about 131,000 where
    /// today's rules ask 48,000). `ATTEMPT_GAS` is not raised to that: it is a term of
    /// `_again`, of `SIZING_RESERVE` and of the planner's check, so raising it to 1.9M stops
    /// the third cycle of a gap of three caps at 5.2M, which today captures about 155.
    uint256 internal constant SIZING_GAS = 240_000;
    uint256 internal constant ATTEMPT_GAS = 150_000;
    /// @dev What a first-ever honest try costs under EIP-8037 (1.81M measured on mock tokens
    /// and venues, new slots), with margin. Live, on the fork under the Amsterdam profile from
    /// cold accounts (2026-12-02): one Metric hop 1,844,929; sell on v4 and buy on Metric
    /// 2,011,407; two v4 hops 2,026,565; two Metric venues 2,181,056; sell on Metric and buy
    /// on v4 2,276,172. The cost moves with the venues' state by about 270,000 (two new
    /// slots; the last read 2,000,033 a few hours earlier), so 2,600,000 is 14.2% over the
    /// highest reading seen (`test/fork/IndexBalancerFullTryFork.t.sol`). A Metric venue's
    /// refusal sets its candidate aside only on a try given at least this (`_quick`);
    /// nothing else asks about gas. The figure goes with the launch allowance of 7,000,000:
    /// a first try is given about half of what is left after planning, so at 6,500,000 a
    /// first refusal would clear it by about 5% and real refusals would mostly stop being
    /// set aside. The price: under Amsterdam's rules at 7,000,000 a pair whose Metric venues
    /// all refuse is set aside venue by venue and not as a pair (the later rounds' tries get
    /// under a full try; the limit lies between 2,500,000 and 2,550,000), and the swap after
    /// costs about 3.1M of hook gas against 0.8M. Under today's rules the pair is set aside.
    uint256 internal constant FULL_TRY_GAS = 2_600_000;
    /// @dev The gas of the unlock that sends a waiting payment back to its payer. The worst
    /// honest return is to a payer that never held the token (a router that had a user pay the
    /// pool manager by `transferFrom`): a new balance slot. The least cap that passes, probed
    /// 2026-12-02: a mock token 35,093 today and 127,342 under Amsterdam; live NVDA 42,587 and
    /// 136,484; live USDG 38,020 and 131,812. 300,000 is 2.2 times the worst and under 6% of
    /// the allowance it protects. Past it the unlock fails, the call is `stuck` and blocks
    /// before the swap, as a waiting payment that cannot be sent back does: only the payer,
    /// for its own swap.
    uint256 internal constant RELEASE_GAS = 300_000;
    /// @dev Kept back after the tries for setting a pair aside. The write and its event cost
    /// 22,600 under today's rules and 110,700 under EIP-8037 (a new slot is state gas), so
    /// 150,000 covers the worse with a third to spare. It is taken from the tries' budget and
    /// is a term of `SIZING_RESERVE`, so it moves the gas levels at which a first, second and
    /// third cycle start by about 110,000 under today's rules.
    uint256 internal constant END_GAS = 150_000;
    /// @dev The most sizings one plan makes: the most candidates a plan can have.
    uint256 internal constant MAX_SIZED = 9;
    /// A gap this many times the one that failed is tried though set aside.
    uint256 public constant BENCH_ESCAPE = 2;
    /// @dev Left over after each sizing, so that the last one still leaves the tries room for
    /// one try and the ends. Between the last sizing and the tries' budget the planner
    /// compares and returns, the balancer decodes the cycle, reads the floor and the bench
    /// and releases a waiting payment: 20,000 to 40,000 in the tests' hook gas sweep,
    /// with room to spare for cold reads and the 64th each call keeps back.
    uint256 internal constant SIZING_RESERVE = ATTEMPT_GAS + END_GAS + 60_000;

    IPoolManager public immutable poolManager;
    IndexPoolFactory public immutable factory;
    IndexMetric public immutable metric;

    mapping(address pool => address) internal units;
    mapping(address pool => mapping(address token => uint256[])) internal live;
    mapping(address pool => mapping(address token => uint256[])) internal pending;
    mapping(address pool => mapping(address token => uint256)) internal routesReadyAt;
    mapping(address pool => Limits) internal limitSet;
    mapping(address pool => Limits) internal limitPending;
    mapping(address pool => uint256) internal limitReadyAt;
    /// A unit announced once the pool had started, and when it may be applied.
    mapping(address pool => address) internal unitPending;
    mapping(address pool => uint256) internal unitReadyAt;
    mapping(bytes32 pair => Bench) internal benches;

    /// Whether a Metric venue read this call was locked: the call is inside a swap on it.
    /// Written by the planner, read by the balancer, so declared where both see its slot.
    bool internal transient metricLocked;
    /// The widest gap either way of the last plan whose pair was in line past any doubt,
    /// plus one, or zero. Written by the planner, read by the balancer.
    uint256 internal transient quietWidth;
    /// The pool and pair of the last before-swap call that planned in full and found
    /// nothing, for the call after the same swap, and the widest gap that plan read: copied
    /// from `quietWidth`, which any later plan, `gap` included, overwrites.
    bytes32 internal transient quietPair;
    uint256 internal transient quietGap;

    error ZeroAddress();
    error UnknownPool();
    error NotCreator();
    error UnitAlreadySet();
    error UnitNotSet();
    error UnknownToken();
    error TooManyVenues();
    error MetricFailed(address pool);
    error Lost(bytes32 tag);
    error WrongModule();
    error NotMetric();
    error HookedVenue();
    error WrongPair();
    error NotInitialised();
    error NothingPending();
    error NotReady();
    error InvalidIndex();
    error TooLarge();
    error NotSelf();
    error NotPoolManager();
    error Unprofitable();
    error Incomplete();
    error SpacingTooSmall();

    event UnitSet(address indexed pool, address unit);
    event UnitAnnounced(address indexed pool, address unit, uint256 readyAt);
    event RoutesSet(address indexed pool, address indexed token);
    event RoutesAnnounced(address indexed pool, address indexed token, uint256 readyAt);
    event RouteRemoved(address indexed pool, address indexed token, uint256 index);
    event LimitsSet(address indexed pool, uint256 minimumGap, uint256 minimumProfit);
    event LimitsAnnounced(
        address indexed pool, uint256 minimumGap, uint256 minimumProfit, uint256 readyAt
    );

    constructor(IPoolManager poolManager_, IndexPoolFactory factory_, IndexMetric metric_) {
        poolManager = poolManager_;
        factory = factory_;
        metric = metric_;
    }

    function _holds(address pool, address token) internal view returns (bool) {
        address[] memory list = IndexPool(pool).tokens();
        for (uint256 index; index < list.length; index++) {
            if (list[index] == token) return true;
        }
        return false;
    }

    /// @dev Whether the Metric pool `venue` was dropped earlier this call.
    function _skipped(address[] memory skip, address venue) internal pure returns (bool) {
        for (uint256 index; index < skip.length; index++) {
            if (skip[index] == venue) return true;
        }
        return false;
    }

    /// @dev Whether the last call reverted with exactly `size` bytes starting `selector`.
    function _revertedWith(bytes4 selector, uint256 size) internal pure returns (bool) {
        bytes32 word;
        assembly ("memory-safe") {
            if eq(returndatasize(), size) {
                let ptr := mload(0x40)
                returndatacopy(ptr, 0, 4)
                word := mload(ptr)
            }
        }
        return bytes4(word) == selector;
    }

    /// @dev The bench of one candidate: the pair taken one way round on two venues, named by
    /// their route words (zero for a token that is the unit). A bare pair's key, of the pool
    /// and the two tokens alone, is the bench of a pair whose Metric venues all refused.
    function _candidateKey(
        address pool,
        address pay,
        address take,
        uint256 sellRoute,
        uint256 buyRoute
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(pool, pay, take, sellRoute, buyRoute));
    }

    function _key(address token, address unit, uint256 word)
        internal
        pure
        returns (PoolKey memory key)
    {
        (address low, address high) = token < unit ? (token, unit) : (unit, token);
        key = PoolKey(
            Currency.wrap(low),
            Currency.wrap(high),
            uint24(word >> FEE_SHIFT),
            int24(uint24(word >> SPACING_SHIFT)),
            IHooks(address(0))
        );
    }
}
