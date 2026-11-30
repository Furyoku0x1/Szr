// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, console } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { DeployIndexBalancer } from "../../script/DeployIndexBalancer.s.sol";
import { DeployIndexPoolFactory } from "../../script/DeployIndexPoolFactory.s.sol";
import { DeploySzrTreasury } from "../../script/DeploySzrTreasury.s.sol";
import { IIndexHook } from "../../src/interfaces/IIndexHook.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { SzrCore } from "../../src/SzrCore.sol";
import { SzrTreasury } from "../../src/SzrTreasury.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../../src/index/IndexPoolFactory.sol";
import { IndexBalancer } from "../../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../../src/index/IndexBalancerState.sol";
import { IndexSettings } from "../../src/index/IndexSettings.sol";

/// @dev The launch of the index balancer rehearsed on Robinhood Chain at the latest block,
/// with the real deploy scripts in order (`docs/specs/index-balancer-mainnet.md`, section 3,
/// and `docs/index-launch-runbook.md`): the factory, from the treasury as in production or
/// from its own script, then the balancer, its approval, a first pool with its settings
/// made before its start, a swap whose gap the balancer captures, `balance` and `sweep`.
/// And the two order hazards. Skipped unless FORK_RPC_URL is set:
///     FORK_RPC_URL=https://rpc.mainnet.chain.robinhood.com \
///         forge test --match-path test/fork/IndexLaunchRehearsalFork.t.sol -vv
contract IndexLaunchRehearsalForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager internal constant MANAGER =
        IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);
    address internal constant LIQUIDITY = 0x8c1261C469E83E93aa19Af8f07FD939078Dd1344;
    address internal constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant Q192 = 1 << 192;

    bool internal live;
    address internal manager;
    address internal creator = makeAddr("creator");
    PoolKey internal venue;

    function setUp() public {
        string memory url = vm.envOr("FORK_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        live = true;
        manager = ISzrLiquidity(LIQUIDITY).manager();
        (address low, address high) = NVDA < USDG ? (NVDA, USDG) : (USDG, NVDA);
        venue = PoolKey(Currency.wrap(low), Currency.wrap(high), 3000, 60, IHooks(address(0)));
    }

    modifier onlyFork() {
        if (!live) {
            vm.skip(true);
            return;
        }
        _;
    }

    // ------------------------------------------------------------------ the rehearsal

    /// The production order: `DeploySzrTreasury`, whose treasury makes the factory.
    function testLaunchWithTheTreasuryFactory() public onlyFork {
        _rehearse(_treasuryFactory());
    }

    /// The same with a factory from `DeployIndexPoolFactory`, whose cut goes to the given
    /// protocol and which the treasury cannot route through.
    function testLaunchWithTheScriptFactory() public onlyFork {
        _rehearse(_scriptFactory());
    }

    function _rehearse(IndexPoolFactory factory) internal {
        (IndexBalancer balancer, uint32 hookGas) = _balancer(factory);
        assertEq(hookGas, 5_200_000, "the launch figure");
        vm.prank(manager);
        factory.setHookApproved(address(balancer), hookGas);
        IndexPool pool = _create(factory, balancer, 0);
        assertTrue(pool.hookApproved(), "approved");
        assertEq(pool.hookGas(), 5_200_000, "the approved gas, copied in");
        _settings(balancer, pool);
        _start(pool, 0.03e18);
        uint256 opened = vm.snapshotState();
        _capture(balancer, pool);
        uint256 profit = balancer.balance(address(pool), NVDA, USDG);
        uint256 pairs = balancer.sweep(address(pool));
        console.log("after the swap: balance profit, sweep pairs", profit, pairs);
        _assertClean(balancer);
        // From the same open gap, a keeper's `balance`, and then `sweep`, each capture it.
        vm.revertToState(opened);
        profit = balancer.balance(address(pool), NVDA, USDG);
        assertGt(profit, 0, "balance captures the gap");
        _assertClean(balancer);
        vm.revertToState(opened);
        assertEq(balancer.sweep(address(pool)), 1, "sweep captures the gap");
        _assertClean(balancer);
    }

    /// The scripts, driven as the existing script tests drive them: deployed from their
    /// artifacts and called with typed inputs, which `run()` reads from the environment.
    function _treasuryFactory() internal returns (IndexPoolFactory) {
        DeploySzrTreasury script =
            DeploySzrTreasury(deployCode("DeploySzrTreasury.s.sol:DeploySzrTreasury"));
        SzrCore core = SzrCore(ISzrLiquidity(LIQUIDITY).core());
        SzrTreasury treasury = script.run(core, IMetricFactory(METRIC_FACTORY));
        IndexPoolFactory factory = treasury.indexFactory();
        assertEq(factory.protocol(), address(treasury), "the cut goes to the treasury");
        assertEq(address(factory.liquidity()), LIQUIDITY, "the live Liquidity");
        return factory;
    }

    function _scriptFactory() internal returns (IndexPoolFactory factory) {
        DeployIndexPoolFactory script = DeployIndexPoolFactory(
            deployCode("DeployIndexPoolFactory.s.sol:DeployIndexPoolFactory")
        );
        factory = script.run(ISzrLiquidity(LIQUIDITY), makeAddr("protocol"));
        assertEq(address(factory.liquidity()), LIQUIDITY, "the live Liquidity");
    }

    function _balancer(IndexPoolFactory factory)
        internal
        returns (IndexBalancer balancer, uint32 hookGas)
    {
        DeployIndexBalancer script = DeployIndexBalancer(
            deployCode("DeployIndexBalancer.s.sol:DeployIndexBalancer")
        );
        hookGas = script.HOOK_GAS();
        balancer = script.run(MANAGER, factory, IMetricFactory(METRIC_FACTORY), hookGas);
        assertEq(address(balancer.poolManager()), address(MANAGER));
        assertEq(address(balancer.factory()), address(factory));
        assertEq(address(balancer.metric().factory()), METRIC_FACTORY);
    }

    function _create(IndexPoolFactory factory, IndexBalancer balancer, uint32 gas)
        internal
        returns (IndexPool)
    {
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < USDG ? (NVDA, USDG) : (USDG, NVDA);
        uint256[] memory weights = new uint256[](2);
        (weights[0], weights[1]) = (0.5e18, 0.5e18);
        vm.prank(creator);
        return IndexPool(
            factory.create("Index", "IDX", list, weights, 3e15, address(balancer), gas)
        );
    }

    /// Unit, limits and routes before the start: they apply at once.
    function _settings(IndexBalancer balancer, IndexPool pool) internal {
        IndexSettings settings = IndexSettings(address(balancer));
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](1);
        routes[0] = IndexBalancerState.Route(false, venue, address(0));
        vm.startPrank(creator);
        settings.setUnit(address(pool), USDG);
        settings.setLimits(address(pool), 1e15, 0);
        settings.setRoutes(address(pool), NVDA, routes);
        vm.stopPrank();
        assertEq(settings.unitOf(address(pool)), USDG, "unit in effect");
        assertEq(settings.routesOf(address(pool), NVDA).length, 1, "routes in effect");
        (, uint256 readyAt) = settings.pendingRoutes(address(pool), NVDA);
        assertEq(readyAt, 0, "nothing waiting");
    }

    /// Starts the pool with $100,000 a side at the venue's price, NVDA `gap` more: cheap.
    function _start(IndexPool pool, uint256 gap) internal {
        address[] memory list = pool.tokens();
        uint256[] memory amounts = new uint256[](2);
        for (uint256 index; index < 2; index++) {
            uint256 dollars = 100_000e6;
            amounts[index] = list[index] == USDG
                ? dollars
                : FixedPointMathLib.fullMulDiv(dollars, 1e18 + gap, _price());
            deal(list[index], creator, amounts[index] * 2);
            vm.prank(creator);
            IERC20(list[index]).approve(address(pool), FAR);
        }
        vm.prank(creator);
        pool.start(amounts, 1e24, FAR);
    }

    /// A small swap: the hook closes the gap before it and donates the profit.
    function _capture(IndexBalancer balancer, IndexPool pool) internal {
        uint256 venueBefore = _price();
        vm.recordLogs();
        vm.prank(creator);
        pool.swap(USDG, NVDA, 100e6, true, 0, creator, FAR);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 balanced;
        uint256 donated;
        bytes32 donor = bytes32(uint256(uint160(address(balancer))));
        for (uint256 index; index < logs.length; index++) {
            bytes32 topic = logs[index].topics[0];
            if (logs[index].emitter == address(balancer)) {
                if (topic == IndexBalancer.Balanced.selector) balanced++;
            }
            if (logs[index].emitter != address(pool)) continue;
            if (topic != IndexPool.Donated.selector) continue;
            if (logs[index].topics[1] == donor) donated++;
        }
        console.log("the first swap: cycles, donations", balanced, donated);
        assertGe(balanced, 1, "the balancer captured the gap");
        assertEq(donated, balanced, "each profit donated to the pool");
        assertTrue(_price() != venueBefore, "through the live v4 venue");
    }

    // ------------------------------------------------------------------ the order hazards

    /// A pool created before the approval: refused while hooks are closed; with them open,
    /// it is made unapproved for good, at the creator's gas, and a `Blocked` from its hook
    /// does not stop its swaps, while an approved pool's swap is refused by one.
    function testPoolCreatedBeforeApprovalIgnoresBlocked() public onlyFork {
        IndexPoolFactory factory = _treasuryFactory();
        (IndexBalancer balancer, uint32 hookGas) = _balancer(factory);
        vm.expectRevert(IndexPoolFactory.HookNotApproved.selector);
        _create(factory, balancer, 3_000_000);
        vm.prank(manager);
        factory.setOpenHooks(true);
        IndexPool early = _create(factory, balancer, 3_000_000);
        vm.prank(manager);
        factory.setHookApproved(address(balancer), hookGas);
        IndexPool approved = _create(factory, balancer, 0);
        assertFalse(early.hookApproved(), "unapproved for good");
        assertEq(early.hookGas(), 3_000_000, "the creator's gas, not the launch figure");
        assertTrue(approved.hookApproved(), "approved");
        assertEq(approved.hookGas(), hookGas, "the launch figure");
        _start(early, 0);
        _start(approved, 0);
        bytes memory before = abi.encodeWithSelector(IIndexHook.beforeSwap.selector);
        vm.mockCallRevert(
            address(balancer), before, abi.encodeWithSelector(IIndexHook.Blocked.selector)
        );
        vm.startPrank(creator);
        early.swap(USDG, NVDA, 100e6, true, 0, creator, FAR);
        vm.expectRevert(IndexPool.HookBlocked.selector);
        approved.swap(USDG, NVDA, 100e6, true, 0, creator, FAR);
        vm.stopPrank();
    }

    /// Settings made after the start wait `CHANGE_DELAY` and lapse after `APPLY_WINDOW`.
    function testSettingsAfterStartWaitAndExpire() public onlyFork {
        IndexPoolFactory factory = _treasuryFactory();
        (IndexBalancer balancer, uint32 hookGas) = _balancer(factory);
        vm.prank(manager);
        factory.setHookApproved(address(balancer), hookGas);
        IndexPool pool = _create(factory, balancer, 0);
        _start(pool, 0);
        IndexSettings settings = IndexSettings(address(balancer));
        _announce(settings, pool);
        assertEq(settings.unitOf(address(pool)), address(0), "the unit waits");
        assertEq(settings.routesOf(address(pool), NVDA).length, 0, "the routes wait");
        vm.expectRevert(IndexBalancerState.NotReady.selector);
        settings.applyChange(address(pool), address(pool));
        vm.expectRevert(IndexBalancerState.NotReady.selector);
        settings.applyChange(address(pool), NVDA);
        uint256 delay = settings.CHANGE_DELAY();
        uint256 window = settings.APPLY_WINDOW();
        assertEq(delay, 24 hours);
        assertEq(window, 7 days);
        uint256 start = block.timestamp;
        vm.warp(start + delay + window + 1);
        vm.expectRevert(IndexSettings.Expired.selector);
        settings.applyChange(address(pool), address(pool));
        vm.expectRevert(IndexSettings.Expired.selector);
        settings.applyChange(address(pool), NVDA);
        // Announced again, they apply once the delay has passed, within the window.
        _announce(settings, pool);
        vm.warp(block.timestamp + delay);
        settings.applyChange(address(pool), address(pool));
        settings.applyChange(address(pool), NVDA);
        assertEq(settings.unitOf(address(pool)), USDG, "unit in effect");
        assertEq(settings.routesOf(address(pool), NVDA).length, 1, "routes in effect");
    }

    function _announce(IndexSettings settings, IndexPool pool) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](1);
        routes[0] = IndexBalancerState.Route(false, venue, address(0));
        vm.startPrank(creator);
        settings.setUnit(address(pool), USDG);
        settings.setRoutes(address(pool), NVDA, routes);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ helpers

    /// Raw USDG per raw NVDA at the live v4 venue's mid price, WAD.
    function _price() internal view returns (uint256) {
        (uint160 root,,,) = MANAGER.getSlot0(venue.toId());
        uint256 ratio = FixedPointMathLib.fullMulDiv(uint256(root) * uint256(root), 1e18, Q192);
        if (NVDA < USDG) return ratio;
        return FixedPointMathLib.fullMulDiv(1e18, 1e18, ratio);
    }

    /// The balancer holds nothing and is owed nothing after its calls.
    function _assertClean(IndexBalancer balancer) internal view {
        assertEq(IERC20(NVDA).balanceOf(address(balancer)), 0, "no NVDA left");
        assertEq(IERC20(USDG).balanceOf(address(balancer)), 0, "no USDG left");
        assertEq(MANAGER.balanceOf(address(balancer), uint160(NVDA)), 0, "no NVDA claim");
        assertEq(MANAGER.balanceOf(address(balancer), uint160(USDG)), 0, "no USDG claim");
    }
}
