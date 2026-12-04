// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, console } from "forge-std/Test.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { DeployHookAuthority } from "../../script/DeployHookAuthority.s.sol";
import { DeployRemoteTreasury } from "../../script/DeployRemoteTreasury.s.sol";
import { HookAuthority } from "../../src/HookAuthority.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../../src/index/IndexPoolFactory.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../../src/treasury/RemoteTreasury.sol";
import { TreasuryRoutes } from "../../src/treasury/TreasuryRoutes.sol";

interface IWhype {
    function deposit() external payable;
}

/// @dev The launch of docs/specs/elysium-launch.md rehearsed on an Elysium fork at the latest
/// block: the two deploy scripts, then a first pool of WHYPE, USDC and UETH with no hook, and
/// the treasury converting its cut through the live v4 and Metric pools. Skipped unless
/// ELYSIUM_RPC_URL is set:
///     ELYSIUM_RPC_URL=https://rpc.elysium.kinetiq.xyz \
///         forge test --match-path test/fork/ElysiumLaunchFork.t.sol -vv
contract ElysiumLaunchForkTest is Test {
    uint256 internal constant CHAIN_ID = 99901;
    address internal constant POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
    address internal constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address internal constant UETH = 0x7A66A75fe41Bc26867C17fe1bc7D1C076EBd4eCd;
    address internal constant METRIC_POOL = 0xDB67014c624cab4Fc82467Ee8b4b5749de3eee76;
    address internal constant MANAGER = 0x099Abbe33c279C8b02c5ecD75AD15FEF4b7F8d36;
    address internal constant HOME = 0xe088741420FCDBDab973997A1e02a5277F9a9469;
    uint256 internal constant FAR = type(uint256).max;

    bool internal live;
    HookAuthority internal authority;
    RemoteTreasury internal treasury;
    IndexPoolFactory internal factory;
    IndexPool internal pool;
    address internal creator = makeAddr("creator");
    address internal trader = makeAddr("trader");
    address[] internal list; // sorted by address
    uint256[] internal opening;

    function setUp() public {
        string memory url = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        live = true;
        DeployHookAuthority authorityScript =
            DeployHookAuthority(deployCode("DeployHookAuthority.s.sol:DeployHookAuthority"));
        DeployRemoteTreasury treasuryScript =
            DeployRemoteTreasury(deployCode("DeployRemoteTreasury.s.sol:DeployRemoteTreasury"));
        uint256 gasStart = gasleft();
        authority = authorityScript.run(CHAIN_ID, POOL_MANAGER, WHYPE, MANAGER);
        console.log("gas, HookAuthority script run", gasStart - gasleft());
        gasStart = gasleft();
        treasury = treasuryScript.run(
            CHAIN_ID,
            ISzrLiquidity(address(authority)),
            IPoolManager(POOL_MANAGER),
            WHYPE,
            IMetricFactory(METRIC_FACTORY),
            HOME
        );
        console.log("gas, RemoteTreasury script run (with the factory)", gasStart - gasleft());
        factory = treasury.indexFactory();
        _createPool();
    }

    modifier onlyFork() {
        if (!live) {
            vm.skip(true);
            return;
        }
        _;
    }

    /// 40/40/20 of WHYPE, USDC and UETH, 0.3%, no hook. The amounts need not match the market.
    function _createPool() internal {
        list.push(USDC);
        list.push(UETH);
        list.push(WHYPE);
        // Sorted by address, as `create` wants.
        for (uint256 i = 1; i < 3; i++) {
            for (uint256 j = i; j > 0; j--) {
                if (list[j - 1] <= list[j]) break;
                (list[j - 1], list[j]) = (list[j], list[j - 1]);
            }
        }
        uint256[] memory weights = new uint256[](3);
        for (uint256 i; i < 3; i++) {
            weights[i] = list[i] == UETH ? 0.2e18 : 0.4e18;
            opening.push(_openingAmount(list[i]));
        }
        uint256 gasStart = gasleft();
        vm.prank(creator);
        pool = IndexPool(factory.create("Elysium", "ELY", list, weights, 3e15, address(0), 0));
        console.log("gas, pool creation", gasStart - gasleft());
        for (uint256 i; i < 3; i++) {
            _fund(creator, list[i], opening[i]);
            vm.prank(creator);
            IERC20(list[i]).approve(address(pool), FAR);
        }
        vm.prank(creator);
        pool.start(opening, 1e24, FAR);
    }

    function _openingAmount(address token) internal pure returns (uint256) {
        if (token == WHYPE) return 1000e18;
        if (token == USDC) return 40_000e6;
        return 10e18;
    }

    /// WHYPE wraps HYPE. The others use `deal`, which works on these tokens.
    function _fund(address to, address token, uint256 amount) internal {
        if (token == WHYPE) {
            vm.deal(to, to.balance + amount);
            vm.prank(to);
            IWhype(WHYPE).deposit{ value: amount }();
            return;
        }
        deal(token, to, IERC20(token).balanceOf(to) + amount);
    }

    // ------------------------------------------------------------------ 1. deployment

    function testDeployment() public onlyFork {
        assertEq(treasury.homeTreasury(), HOME);
        assertEq(treasury.homeChainId(), 4663);
        assertEq(address(treasury.authority()), address(authority));
        assertEq(address(treasury.poolManager()), POOL_MANAGER);
        assertEq(treasury.weth(), WHYPE);
        assertEq(address(treasury.metricFactory()), METRIC_FACTORY);
        assertEq(factory.protocol(), address(treasury), "the cut goes to the treasury");
        assertEq(address(factory.liquidity()), address(authority), "the authority");
        assertFalse(factory.openHooks(), "hooks closed");
        assertEq(authority.manager(), MANAGER);
        assertEq(treasury.manager(), MANAGER, "the manager is the authority's");
        assertEq(pool.hook(), address(0), "no hook");
        assertTrue(factory.isPool(address(pool)));
        assertEq(pool.protocol(), address(treasury));
        assertTrue(pool.started());
    }

    // ------------------------------------------------------------------ 2. round trip

    function testHolderRoundTrip() public onlyFork {
        address holder = makeAddr("holder");
        uint256[] memory limit = new uint256[](3);
        uint256[] memory zero = new uint256[](3);
        uint256[] memory before = new uint256[](3);
        for (uint256 i; i < 3; i++) {
            limit[i] = FAR;
            _fund(holder, list[i], opening[i]);
            before[i] = IERC20(list[i]).balanceOf(holder);
            vm.prank(holder);
            IERC20(list[i]).approve(address(pool), FAR);
        }
        vm.startPrank(holder);
        pool.join(1e23, limit, FAR);
        uint256[] memory paid = new uint256[](3);
        for (uint256 i; i < 3; i++) {
            paid[i] = before[i] - IERC20(list[i]).balanceOf(holder);
            assertGt(paid[i], 0, "paid in");
        }
        pool.exit(pool.balanceOf(holder), zero, new address[](0), FAR);
        vm.stopPrank();
        assertEq(pool.balanceOf(holder), 0, "no shares left");
        for (uint256 i; i < 3; i++) {
            uint256 back = IERC20(list[i]).balanceOf(holder) - (before[i] - paid[i]);
            assertLe(back, paid[i], "no more than it paid");
            assertLe(paid[i] - back, 3, "at most a few units less");
        }
    }

    // ------------------------------------------------------------------ 3. swaps

    function testSwapsBetweenEveryPair() public onlyFork {
        for (uint256 i; i < 3; i++) {
            _fund(trader, list[i], opening[i]);
            vm.prank(trader);
            IERC20(list[i]).approve(address(pool), FAR);
        }
        for (uint256 i; i < 3; i++) {
            for (uint256 j; j < 3; j++) {
                if (i == j) continue;
                _swap(list[i], list[j], opening[i] / 100, true);
                _swap(list[i], list[j], opening[j] / 200, false);
            }
        }
    }

    function _swap(address tokenIn, address tokenOut, uint256 amount, bool exactIn) internal {
        uint256 inBefore = IERC20(tokenIn).balanceOf(trader);
        uint256 outBefore = IERC20(tokenOut).balanceOf(trader);
        vm.prank(trader);
        (uint256 amountIn, uint256 amountOut) =
            pool.swap(tokenIn, tokenOut, amount, exactIn, exactIn ? 0 : FAR, trader, FAR);
        assertEq(inBefore - IERC20(tokenIn).balanceOf(trader), amountIn, "paid");
        assertEq(IERC20(tokenOut).balanceOf(trader) - outBefore, amountOut, "received");
        if (exactIn) assertEq(amountIn, amount, "exact in");
        else assertEq(amountOut, amount, "exact out");
    }

    // ------------------------------------------------------------------ 4. the cut

    function testCutArrivesAtTheTreasury() public onlyFork {
        testSwapsBetweenEveryPair();
        for (uint256 i; i < 3; i++) {
            address token = list[i];
            uint256 cut = pool.owed(token);
            assertGt(cut, 0, "a cut accrued");
            uint256 held = IERC20(token).balanceOf(address(treasury));
            assertEq(pool.payProtocol(token), cut, "paid the cut");
            assertEq(IERC20(token).balanceOf(address(treasury)) - held, cut, "arrived");
            assertEq(pool.owed(token), 0, "nothing left owed");
        }
    }

    // ------------------------------------------------------------------ 5. v4

    function testCutConvertsThroughV4() public onlyFork {
        uint256 amount = 100e6;
        _fund(address(treasury), USDC, amount);
        PoolKey memory key = PoolKey(
            Currency.wrap(address(0)), Currency.wrap(USDC), 3000, 60, IHooks(address(0))
        );
        TreasuryRoutes.Hop[] memory route = new TreasuryRoutes.Hop[](1);
        route[0] = TreasuryRoutes.Hop(TreasuryRoutes.Venue.V4, key, address(0), address(0));
        uint256 whype = IERC20(WHYPE).balanceOf(address(treasury));
        vm.prank(MANAGER);
        uint256 received = treasury.convert(USDC, amount, route, 1, FAR);
        console.log("100 USDC converted to WHYPE (wei)", received);
        assertGt(received, 0);
        assertEq(IERC20(WHYPE).balanceOf(address(treasury)) - whype, received, "as WHYPE");
        assertEq(IERC20(USDC).balanceOf(address(treasury)), 0, "USDC spent");
        // And back: WHYPE is unwrapped to native HYPE for the pool, and USDC arrives.
        route[0] = TreasuryRoutes.Hop(TreasuryRoutes.Venue.V4, key, address(0), USDC);
        vm.prank(MANAGER);
        uint256 back = treasury.convert(WHYPE, received, route, amount * 98 / 100, FAR);
        console.log("and back to USDC (raw)", back);
        assertEq(IERC20(WHYPE).balanceOf(address(treasury)), whype, "WHYPE spent");
        assertEq(IERC20(USDC).balanceOf(address(treasury)), back, "USDC arrived");
        assertGe(back, amount * 98 / 100, "within fees of the start");
    }

    // ------------------------------------------------------------------ 6. Metric

    function testCutConvertsThroughMetric() public onlyFork {
        uint256 amount = 0.01e18;
        _fund(address(treasury), UETH, amount);
        PoolKey memory none;
        TreasuryRoutes.Hop[] memory route = new TreasuryRoutes.Hop[](1);
        route[0] = TreasuryRoutes.Hop(TreasuryRoutes.Venue.METRIC, none, METRIC_POOL, USDC);
        vm.prank(MANAGER);
        uint256 received = treasury.convert(UETH, amount, route, 1, FAR);
        console.log("0.01 UETH converted to USDC (raw)", received);
        assertGt(received, 0);
        assertEq(IERC20(USDC).balanceOf(address(treasury)), received, "as USDC");
        assertEq(IERC20(UETH).balanceOf(address(treasury)), 0, "UETH spent");
    }

    // ------------------------------------------------------------------ 7. only the manager

    function testOnlyTheManager() public onlyFork {
        TreasuryRoutes.Hop[] memory route = new TreasuryRoutes.Hop[](1);
        PoolKey memory none;
        route[0] = TreasuryRoutes.Hop(TreasuryRoutes.Venue.METRIC, none, METRIC_POOL, USDC);
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        vm.expectRevert(TreasuryRoutes.NotManager.selector);
        treasury.convert(UETH, 1, route, 0, FAR);
        vm.expectRevert(IndexPoolFactory.NotManager.selector);
        factory.setHookApproved(address(0xBEEF), 1_000_000);
        vm.stopPrank();
        address[] memory tokens = list;
        uint256[] memory weights = new uint256[](3);
        for (uint256 i; i < 3; i++) {
            weights[i] = list[i] == UETH ? 0.2e18 : 0.4e18;
        }
        vm.prank(creator);
        vm.expectRevert(IndexPoolFactory.HookNotApproved.selector);
        factory.create("Hooked", "HK", tokens, weights, 3e15, address(0xBEEF), 1_000_000);
    }
}
