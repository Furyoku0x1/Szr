// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Vm } from "forge-std/Vm.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev The balancer under Amsterdam's gas rules (`docs/specs/index-balancer-amsterdam.md`):
/// the eight scenarios measured on 2026-12-01, each from cold accounts, each capturing the
/// same under both rule sets, with the gas of the swap that ran the hook logged. Run it with
/// `FOUNDRY_PROFILE=amsterdam` as well as the default profile. The expected captures were
/// measured on the default profile at the launch allowance; a scenario that captured less
/// under the other rule set would fail here.
contract IndexBalancerAmsterdamTest is BalancerWorld {
    uint104 internal constant RESERVE = 2000e18;
    address internal unit;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
    }

    function testTheRuleSetIsDetectedFromTheCostOfANewSlot() public {
        uint256 cost = _newSlotGas();
        console2.log("new slot gas, amsterdam", cost, amsterdam ? 1 : 0);
        if (amsterdam) assertGt(cost, 120_000, "EIP-8037 prices a new slot at about 131,000");
        if (!amsterdam) assertLt(cost, 60_000, "today's rules price one at about 48,000");
    }

    // ------------------------------------------------------------------ helpers

    function _pool(address token) internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
    }

    function _withToken() internal returns (address token) {
        token = address(new IndexToken(18));
        _readyToken(token);
    }

    /// Marks every account a hooked swap touches cold, as in a fresh transaction.
    function _coolAll(IndexPool pool, address[] memory more) internal {
        address[7] memory touched = [
            address(manager),
            address(pool),
            address(balancer),
            address(balancer.sizer()),
            address(balancer.metric()),
            address(factory),
            unit
        ];
        for (uint256 index; index < touched.length; index++) {
            vm.cool(touched[index]);
        }
        address[] memory tokens = pool.tokens();
        for (uint256 index; index < tokens.length; index++) {
            vm.cool(tokens[index]);
        }
        for (uint256 index; index < more.length; index++) {
            vm.cool(more[index]);
        }
    }

    /// What the balancer's cycles reported in the logs recorded since the last call.
    function _captured() internal returns (uint256 profit, uint256 cycles) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (, uint256 earned) = abi.decode(logs[index].data, (uint256, uint256));
            (profit, cycles) = (profit + earned, cycles + 1);
        }
    }

    /// One hooked swap of `amount` `tokenIn` for `tokenOut`, from cold: what the balancer
    /// captured over its before and after calls, and the swap's whole gas, less a hookless
    /// swap's is not taken: the gas is the swap with its hooks.
    function _hookedSwap(
        IndexPool pool,
        address tokenIn,
        address tokenOut,
        address[] memory venues,
        string memory name
    ) internal returns (uint256 profit, uint256 cycles) {
        uint256 plain = _plainSwap(pool, tokenIn, tokenOut, _same(name, "v4Seasoned"));
        _coolAll(pool, venues);
        vm.recordLogs();
        uint256 before = gasleft();
        pool.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), FAR);
        uint256 spent = before - gasleft();
        _record(name, spent, spent > plain ? spent - plain : 0);
        (profit, cycles) = _captured();
        console2.log(
            string.concat("AMS ", name, " capture/cycles/swapGas"), profit, cycles, spent
        );
        console2.log(amsterdam ? "  (amsterdam rules)" : "  (today's rules)");
    }

    /// The gas of the same swap on a hookless twin of the pool, from cold: what the hooks
    /// add is the hooked swap's gas less this.
    function _plainSwap(IndexPool pool, address tokenIn, address tokenOut, bool seasoned)
        internal
        returns (uint256)
    {
        address[] memory tokens = pool.tokens();
        IndexPool twin = _create(tokens, pool.weights(), FEE, address(0), 0);
        for (uint256 index; index < tokens.length; index++) {
            IndexToken(tokens[index]).approve(address(twin), type(uint256).max);
        }
        twin.start(pool.balances(), 1e24, FAR);
        // A seasoned scenario's twin is seasoned the same way: one swap first, so that the
        // measured one writes no new slot, as the hooked one after its own first swap.
        if (seasoned) twin.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), FAR);
        vm.cool(address(twin));
        vm.cool(address(manager));
        uint256 before = gasleft();
        twin.swap(tokenIn, tokenOut, 1e18, true, 0, address(this), FAR);
        return before - gasleft();
    }

    /// The token order, and so the last digits of a capture, follow the addresses the test
    /// deploys at: a part in a billion is the same capture.
    function _sameCapture(uint256 got, uint256 expected) internal pure {
        assertApproxEqRel(got, expected, 1e9, "capture");
    }

    function _noVenues() internal pure returns (address[] memory) {
        return new address[](0);
    }

    function _one(address venue) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = venue;
    }

    // ------------------------------------------------------------------ the eight

    /// 1. A v4 venue of the token and the unit, fresh: the balancer has never traded.
    function testScenarioV4VenueFresh() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, unit, token, _noVenues(), "v4Fresh");
        _sameCapture(profit, EXPECT_V4_FRESH);
        assertEq(cycles, 1, "cycles");
    }

    /// 2. The same venue seasoned: a second swap, the balancer's slots written already.
    function testScenarioV4VenueSeasoned() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        PoolKey memory venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
        _hookedSwap(pool, unit, token, _noVenues(), "v4First");
        // The venue moves again, as outside prices do, and the gap reopens.
        _push(venue, unit, 2400e18);
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, unit, token, _noVenues(), "v4Seasoned");
        _sameCapture(profit, EXPECT_V4_SEASONED);
        assertEq(cycles, 1, "cycles");
    }

    /// 3. A Metric venue and no v4 one.
    function testScenarioMetricOnly() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        MockBinPool venue = _metricVenue(token, unit, 1.05e18, RESERVE, true);
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, unit, token, _one(address(venue)), "metricOnly");
        _sameCapture(profit, EXPECT_METRIC_ONLY);
        assertEq(cycles, 1, "cycles");
    }

    /// The launch setup: a pool of two tokens, a v4 and a Metric venue for each, the unit
    /// outside the pool. The first token's venues are dear by `gap`.
    function _launch(uint256 firstPrice)
        internal
        returns (IndexPool pool, address[] memory venues)
    {
        address[] memory list = _two(18, 18);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        venues = new address[](2);
        for (uint256 index; index < 2; index++) {
            uint256 price = index == 0 ? firstPrice : 1e18;
            MockBinPool metric = _metricVenue(list[index], unit, price, RESERVE, true);
            venues[index] = address(metric);
            IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
            routes[0] = IndexBalancerState.Route(
                false, _venue(list[index], unit, price, DEEP, 3000), address(0)
            );
            routes[1].metric = true;
            routes[1].pool = address(metric);
            _attachRoutes(pool, unit, list[index], routes, 1e15, 0);
        }
    }

    /// 4. A v4 and a Metric venue per token, the unit outside the pool.
    function testScenarioLaunchSetup() public {
        (IndexPool pool, address[] memory venues) = _launch(1.05e18);
        address[] memory list = pool.tokens();
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, list[1], list[0], venues, "launchSetup");
        _sameCapture(profit, EXPECT_LAUNCH);
        assertGe(cycles, 1, "cycles");
    }

    /// 5. Two v4 venues for the token.
    function testScenarioTwoV4Venues() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(
            false, _venue(token, unit, 1.05e18, DEEP, 3000), address(0)
        );
        routes[1] = IndexBalancerState.Route(
            false, _venue(token, unit, 1.06e18, DEEP, 500), address(0)
        );
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
        (uint256 profit, uint256 cycles) = _hookedSwap(pool, unit, token, _noVenues(), "twoV4");
        _sameCapture(profit, EXPECT_TWO_V4);
        assertEq(cycles, 1, "cycles");
    }

    /// 6. A gap of two caps and of three: the before call runs one cycle, the after call up
    /// to three more while the gap lasts. Reported in the spec as 83.9 and 155.0 at the
    /// launch allowance with mock venues.
    function testScenarioAGapOfTwoCaps() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        _attach(pool, unit, token, _venue(token, unit, 2e18, DEEP, 3000), 1e15, 0);
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, unit, token, _noVenues(), "twoCaps");
        _sameCapture(profit, EXPECT_TWO_CAPS);
        assertEq(cycles, EXPECT_TWO_CAPS_CYCLES, "cycles");
    }

    function testScenarioAGapOfThreeCaps() public {
        address token = _withToken();
        IndexPool pool = _pool(token);
        _attach(pool, unit, token, _venue(token, unit, 3e18, DEEP, 3000), 1e15, 0);
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, unit, token, _noVenues(), "threeCaps");
        _sameCapture(profit, EXPECT_THREE_CAPS);
        assertEq(cycles, EXPECT_THREE_CAPS_CYCLES, "cycles");
    }

    /// 7. The launch setup with every venue in line with the pool: nothing to capture, and
    /// the swap pays only for the plans.
    function testScenarioQuietLaunchSetup() public {
        (IndexPool pool, address[] memory venues) = _launch(1e18);
        address[] memory list = pool.tokens();
        (uint256 profit, uint256 cycles) =
            _hookedSwap(pool, list[1], list[0], venues, "quietLaunch");
        assertEq(profit, 0, "capture");
        assertEq(cycles, 0, "cycles");
    }

    /// 8. A sweep of a three-token pool, a gap on two pairs.
    function testScenarioASweep() public {
        address[] memory list = _tokens(_same(18, 3));
        _ready(list);
        uint256[] memory weights = new uint256[](3);
        (weights[0], weights[1], weights[2]) = (4e17, 3e17, 3e17);
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (1600e18, 1200e18, 1200e18);
        IndexPool pool = _hooked(list, weights, amounts);
        uint256[3] memory prices = [uint256(1.05e18), 1e18, 1.05e18];
        for (uint256 index; index < 3; index++) {
            _attachRoutes(
                pool,
                unit,
                list[index],
                _routes(_venue(list[index], unit, prices[index], DEEP, 3000)),
                1e15,
                0
            );
        }
        _coolAll(pool, _noVenues());
        vm.recordLogs();
        uint256 before = gasleft();
        uint256 paid = balancer.sweep(address(pool));
        uint256 spent = before - gasleft();
        (uint256 profit, uint256 cycles) = _captured();
        _record("sweep", spent, spent);
        console2.log("AMS sweep capture/cycles/paidPairs/gas", profit, cycles, paid);
        console2.log("  sweep gas", spent);
        _sameCapture(profit, EXPECT_SWEEP);
        assertEq(paid, EXPECT_SWEEP_PAIRS, "pairs");
    }

    // ------------------------------------------------------------------ the gas table

    string internal constant TABLE = "test/data/index-balancer-gas.json";
    /// A figure may move this much (in hundredths of a percent: 2%) before the file must be
    /// regenerated.
    uint256 internal constant TOLERANCE = 200;

    /// A scenario's figures, kept in the environment, which a snapshot does not undo, so that
    /// each scenario runs from its own snapshot and leaves its figures behind.
    function _record(string memory name, uint256 swap, uint256 hook) internal {
        vm.setEnv(
            string.concat("GT_", name), string.concat(vm.toString(swap), ",", vm.toString(hook))
        );
    }

    function _run(uint256 which) internal {
        if (which == 0) testScenarioV4VenueFresh();
        if (which == 1) testScenarioV4VenueSeasoned();
        if (which == 2) testScenarioMetricOnly();
        if (which == 3) testScenarioLaunchSetup();
        if (which == 4) testScenarioTwoV4Venues();
        if (which == 5) testScenarioAGapOfTwoCaps();
        if (which == 6) testScenarioAGapOfThreeCaps();
        if (which == 7) testScenarioQuietLaunchSetup();
        if (which == 8) testScenarioASweep();
    }

    function _key() internal view returns (string memory) {
        return amsterdam ? "amsterdam" : "today";
    }

    /// The nine scenarios' swap gas and the hooks' share of it, each from its own snapshot,
    /// under the rule set the tests run in, against `test/data/index-balancer-gas.json`
    /// (tracked): a figure more than 2% off fails until the file is regenerated, by
    ///   REGEN_GAS_TABLE=1 forge test --match-test testTheGasTableHolds
    /// and the same with `FOUNDRY_PROFILE=amsterdam`. The hook gas is the hooked swap less a
    /// hookless twin's, from cold (seasoned for the seasoned row). The figures are at the
    /// world's default hook allowance (3,000,000 today, 7,000,000 for the Amsterdam run).
    function testTheGasTableHolds() public {
        string[9] memory names = [
            "v4Fresh",
            "v4Seasoned",
            "metricOnly",
            "launchSetup",
            "twoV4",
            "twoCaps",
            "threeCaps",
            "quietLaunch",
            "sweep"
        ];
        bool regenerate = vm.envOr("REGEN_GAS_TABLE", false);
        string memory body = "{";
        for (uint256 index; index < names.length; index++) {
            uint256 snapshot = vm.snapshotState();
            _run(index);
            vm.revertToState(snapshot);
            uint256[] memory figures = vm.envUint(string.concat("GT_", names[index]), ",");
            assertGt(figures[0], 0, "a swap's gas");
            assertGt(figures[1], 0, "the hooks' gas");
            if (regenerate) {
                body = string.concat(
                    body,
                    bytes(body).length > 1 ? "," : "",
                    '"',
                    names[index],
                    '":{"swap":',
                    vm.toString(figures[0]),
                    ',"hook":',
                    vm.toString(figures[1]),
                    "}"
                );
                continue;
            }
            string memory file = vm.readFile(TABLE);
            string memory at = string.concat(".", _key(), ".", names[index]);
            _within(vm.parseJsonUint(file, string.concat(at, ".swap")), figures[0], "swap");
            _within(vm.parseJsonUint(file, string.concat(at, ".hook")), figures[1], "hook");
        }
        if (!regenerate) return;
        if (!vm.exists(TABLE)) vm.writeFile(TABLE, "{}");
        vm.writeJson(string.concat(body, "}"), TABLE, string.concat(".", _key()));
    }

    function _same(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function _within(uint256 kept, uint256 now_, string memory what) internal pure {
        uint256 gap = kept > now_ ? kept - now_ : now_ - kept;
        assertLe(gap * 10_000, kept * TOLERANCE, string.concat(what, " gas moved over 2%"));
    }

    // ------------------------------------------------------------------ expectations
    // Measured on the default profile at the launch allowance of 5,200,000, and held under
    // the amsterdam profile: the same capture under both rule sets.

    uint256 internal constant EXPECT_V4_FRESH = 443548615842524612;
    uint256 internal constant EXPECT_V4_SEASONED = 462097765206585106;
    uint256 internal constant EXPECT_METRIC_ONLY = 479203253636627503;
    uint256 internal constant EXPECT_LAUNCH = 447447231411319061;
    uint256 internal constant EXPECT_TWO_V4 = 722535925671371672;
    uint256 internal constant EXPECT_TWO_CAPS = 83775878682212400807;
    uint256 internal constant EXPECT_TWO_CAPS_CYCLES = 2;
    uint256 internal constant EXPECT_THREE_CAPS = 154856393117592634195;
    uint256 internal constant EXPECT_THREE_CAPS_CYCLES = 3;
    uint256 internal constant EXPECT_SWEEP = 585051060955355725;
    uint256 internal constant EXPECT_SWEEP_PAIRS = 3;
}
