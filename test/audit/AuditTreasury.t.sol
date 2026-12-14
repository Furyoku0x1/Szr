// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolsTreasuryWorld } from "../utils/PoolsTreasuryWorld.sol";
import { RemoteWorld } from "../utils/RemoteWorld.sol";
import { TestAsset } from "../utils/TestAsset.sol";
import { MockSpokePool } from "../AcrossAdapter.t.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { AcrossAdapter } from "../../src/treasury/AcrossAdapter.sol";
import { TreasuryPoolsRoutes } from "../../src/treasury/TreasuryPoolsRoutes.sol";

/// @dev Adversarial probes of `SzrPoolsTreasury` through the shared pools (2026-12-14).
contract AuditTreasuryPoolsTest is PoolsTreasuryWorld {
    address internal constant MALLORY = address(0xBAD);

    /// Known (the manager may pass `minimumOut` 0); this measures the bound. In this setup
    /// (50/50 pool, 100,000 of each, a 10,000 hop) a one-block sandwich costs the treasury
    /// about 40% of the hop's value, and the attacker keeps most of it. The pools' caps (30%
    /// in per swap, 30% outflow per 24h window) are the only venue-side bound.
    function testBound_zeroMinimumIndexHopIsSandwichedWithinTheOutflowFloor() public {
        (uint256 id, address share) = _indexPool(address(usdg), address(backing));
        address weth = address(backing);
        (, uint256 fair) = pools.quoteSwap(id, address(usdg), weth, 10_000e18, true);
        usdg.mint(MALLORY, 30_000e18);
        vm.startPrank(MALLORY);
        usdg.approve(address(pools), type(uint256).max);
        backing.approve(address(pools), type(uint256).max);
        uint256 bought = _swap(id, address(usdg), address(backing), 30_000e18);
        vm.stopPrank();

        usdg.mint(address(treasury), 10_000e18);
        (uint256 backed, uint256 fee) = treasury.back(
            address(usdg), 10_000e18, _route(_indexHop(share, address(backing))), 0, FAR
        );
        uint256 got = backed + fee;

        vm.startPrank(MALLORY);
        uint256 back1 = _swap(id, address(backing), address(usdg), bought / 2);
        uint256 back2 = _swap(id, address(backing), address(usdg), bought - bought / 2);
        vm.stopPrank();
        uint256 profit = back1 + back2 - 30_000e18;
        // The treasury got about 60% of the fair output; the attacker made most of the rest.
        assertLt(got, fair * 62 / 100, "loss over a third");
        assertGt(got, fair * 55 / 100, "the outflow floor bounds it");
        assertGt(profit, (fair - got) * 80 / 100, "attacker keeps most of it");
    }

    /// The same front-run pushed further leaves no room under the outflow floor: the
    /// manager's route reverts instead of filling at a worse price. A grief, not a theft.
    function testAttackFails_aDeeperFrontRunOnlyMakesTheRouteRevert() public {
        (uint256 id, address share) = _indexPool(address(usdg), address(backing));
        usdg.mint(MALLORY, 60_000e18);
        vm.startPrank(MALLORY);
        usdg.approve(address(pools), type(uint256).max);
        _swap(id, address(usdg), address(backing), 30_000e18);
        _swap(id, address(usdg), address(backing), 7_000e18);
        vm.stopPrank();
        usdg.mint(address(treasury), 10_000e18);
        TreasuryPoolsRoutes.Hop[] memory route = _route(_indexHop(share, address(backing)));
        vm.expectRevert(IndexPoolsState.OutflowLimit.selector);
        treasury.back(address(usdg), 10_000e18, route, 0, FAR);
    }

    /// Every open entry point called by a stranger right before the manager's `back`
    /// (`payProtocol`, `collectIndex`, `claimIndex`, `wrapEther`, an ETH gift, `redeem`)
    /// only adds to what the treasury holds; `back` still spends exactly its input.
    function testAttackFails_strangersOpenCallsCannotSteerOrBlockBack() public {
        (uint256 id, address share) = _indexPool(address(usdg), address(backing));
        // A stranger's swap leaves a usdg cut owed to the treasury.
        usdg.mint(MALLORY, 1000e18);
        vm.deal(MALLORY, 1 ether);
        vm.startPrank(MALLORY);
        usdg.approve(address(pools), type(uint256).max);
        _swap(id, address(usdg), address(backing), 1000e18);
        pools.payProtocol(address(usdg));
        treasury.collectIndex(id, _list(address(usdg), address(backing)));
        treasury.claimIndex(address(usdg));
        (bool ok,) = address(treasury).call{ value: 1 ether }("");
        assertTrue(ok);
        treasury.wrapEther();
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAmount.selector);
        treasury.redeem(address(usdg));
        vm.stopPrank();

        uint256 cut = usdg.balanceOf(address(treasury));
        assertGt(cut, 0, "cut paid here");
        uint256 gift = backing.balanceOf(address(treasury));
        assertEq(gift, 1 ether, "gift wrapped here");
        usdg.mint(address(treasury), 100e18);
        _mark();
        (uint256 backed, uint256 fee) = treasury.back(
            address(usdg), 100e18, _route(_indexHop(share, address(backing))), 1, FAR
        );
        // Only the hop's own output was split; the gift and the cut stay for the manager.
        assertEq(core.reserveCash(), reserveBefore + backed);
        assertEq(fee, core.economics().liquidityTeamFee(backed + fee));
        assertEq(backing.balanceOf(address(treasury)), gift);
        assertEq(usdg.balanceOf(address(treasury)), cut);
        assertEq(usdg.allowance(address(treasury), address(pools)), 0);
    }

    function _swap(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
        returns (uint256 out)
    {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, amount, true, 0);
        (, uint256[] memory outs) = pools.swap(steps, MALLORY, FAR);
        return outs[0];
    }
}

/// @dev Probes of `RemoteTreasury` and the Across adapter.
contract AuditTreasuryRemoteTest is RemoteWorld {
    address internal constant MALLORY = address(0xBAD);

    /// `AcrossAdapter.bridge` is open and spends the adapter's own balance, so anything left
    /// in the adapter (a mistaken transfer) is bridged by the first stranger to wherever they
    /// like (shown against the mock SpokePool). The treasury's own path never leaves anything
    /// there (`AdapterKeptFunds`), and Across refunds go to the depositor, the treasury.
    function testFinding_anyoneCanBridgeWhatIsLeftInTheAdapter() public {
        MockSpokePool spoke = new MockSpokePool();
        AcrossAdapter adapter = new AcrossAdapter(address(spoke));
        treasury.setAdapter(address(adapter), true);
        coin.mint(address(adapter), 5e18);
        coin.mint(address(treasury), 100e18);
        bytes memory data = abi.encode(address(coin), uint256(0), uint32(0), uint32(0));

        vm.prank(MALLORY);
        adapter.bridge(address(coin), 5e18, MALLORY, 1, MALLORY, data);
        assertEq(coin.balanceOf(address(adapter)), 0, "stray funds taken");
        assertEq(spoke.word(1), bytes32(uint256(uint160(MALLORY))), "to the stranger");

        // The treasury's own bridge is unaffected and still goes home only.
        treasury.bridge(address(adapter), address(coin), 100e18, 0, data, FAR);
        assertEq(spoke.word(1), bytes32(uint256(uint160(home))), "home only");
    }
}
