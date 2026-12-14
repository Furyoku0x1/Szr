// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { DeployPoolsTreasury } from "../../script/DeployPoolsTreasury.s.sol";
import { DeployUniswapVenueAdapter } from "../../script/DeployUniswapVenueAdapter.s.sol";
import { SzrCore } from "../../src/SzrCore.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsRouter } from "../../src/index/periphery/IndexPoolsRouter.sol";
import { SzrPoolsTreasury } from "../../src/treasury/SzrPoolsTreasury.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../../src/index/venues/UniswapVenueAdapter.sol";
import { IIndexPools } from "../utils/IndexPoolsWorld.sol";
import { IndexToken } from "../utils/IndexWorld.sol";

interface IAuditWeth {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

/// Audit 2026-12-14, periphery: runs the real deploy scripts and the router on a fork of
/// Robinhood Chain with its live Core, Liquidity, PoolManager and (proxied) WETH. Skipped
/// unless `AUDIT_FORK_RPC` is set.
contract AuditPeripheryTest is Test {
    address internal constant CORE = 0x094802cE72613a7010AbC9aB0f5e311d26B1c696;
    address internal constant METRIC = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
    address internal constant MANAGER = 0x099Abbe33c279C8b02c5ecD75AD15FEF4b7F8d36;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    SzrPoolsTreasury internal treasury;
    IndexPools internal pools;

    function setUp() public {
        string memory url = vm.envOr("AUDIT_FORK_RPC", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(url);
        DeployPoolsTreasury script = new DeployPoolsTreasury();
        (treasury, pools) = script.run(SzrCore(CORE), IMetricFactory(METRIC));
    }

    /// The scripts wire the live manager and the treasury as protocol; the adapter script
    /// deploys an adapter that only the live manager can approve.
    function testFork_scriptsWireLiveRoles() public {
        assertEq(pools.liquidity().manager(), MANAGER);
        assertEq(pools.protocol(), address(treasury));
        assertEq(treasury.manager(), MANAGER);
        assertEq(treasury.weth(), WETH);
        vm.roll(block.number + 1);
        assertTrue(pools.isVenue(POOL_MANAGER));
        UniswapVenueAdapter adapter =
            new DeployUniswapVenueAdapter().run(IIndexPoolsVenueAccess(address(pools)));
        assertEq(adapter.protocol(), address(treasury));
        assertFalse(pools.isAdapter(address(adapter)));
        vm.expectRevert();
        pools.setAdapter(address(adapter), true);
        vm.prank(MANAGER);
        pools.setAdapter(address(adapter), true);
        assertTrue(pools.isAdapter(address(adapter)));
    }

    /// ETH in and ETH out through the router with the chain's real, proxied WETH: the
    /// unwrap reaches the router's `receive`, and the router keeps nothing (R1, R3).
    function testFork_routerEthRoundTripWithLiveWeth() public {
        IndexPoolsRouter router = new IndexPoolsRouter(pools, WETH);
        IndexToken token = new IndexToken(18);
        uint256 id = _pool(token);
        address user = makeAddr("user");
        vm.deal(user, 2 ether);
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, WETH, address(token), 1 ether, true, 0);
        vm.prank(user);
        (, uint256 got) = router.swap{ value: 1 ether }(
            steps, address(0), 1 ether, address(token), 1, user, 1e18
        );
        assertEq(token.balanceOf(user), got);
        steps[0] = IndexPools.Step(id, address(token), WETH, got, true, 0);
        vm.startPrank(user);
        token.approve(address(router), got);
        router.swap(steps, address(token), got, address(0), 1, user, type(uint256).max);
        vm.stopPrank();
        assertGt(user.balance, 1.9 ether);
        assertEq(address(router).balance, 0);
        assertEq(IAuditWeth(WETH).balanceOf(address(router)), 0);
        assertEq(token.balanceOf(address(router)), 0);
        assertEq(IAuditWeth(WETH).allowance(address(router), address(pools)), 0);
        assertEq(token.allowance(address(router), address(pools)), 0);
    }

    function _pool(IndexToken token) internal returns (uint256 id) {
        address[] memory list = new address[](2);
        bool wethFirst = WETH < address(token);
        list[0] = wethFirst ? WETH : address(token);
        list[1] = wethFirst ? address(token) : WETH;
        uint256[] memory weights = new uint256[](2);
        weights[0] = 5e17;
        weights[1] = 5e17;
        IIndexPools singleton = IIndexPools(address(pools));
        id = singleton.create("Audit", "AUD", list, weights, 3e15, address(0));
        vm.deal(address(this), 100 ether);
        IAuditWeth(WETH).deposit{ value: 100 ether }();
        IAuditWeth(WETH).approve(address(pools), type(uint256).max);
        token.mint(address(this), 100 ether);
        token.approve(address(pools), type(uint256).max);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100 ether;
        amounts[1] = 100 ether;
        singleton.start(id, amounts, 1e24, type(uint256).max);
    }
}
