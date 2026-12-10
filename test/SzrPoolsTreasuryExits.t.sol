// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";

/// @dev Runs a list of calls in one transaction, passing any revert up unchanged.
contract CallRunner {
    struct Call {
        address target;
        bytes data;
    }

    function run(Call[] calldata calls) external {
        for (uint256 index; index < calls.length; index++) {
            (bool ok, bytes memory result) = calls[index].target.call(calls[index].data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(result, 32), mload(result))
                }
            }
        }
    }
}

/// @dev The treasury holding an outer pool's share: exits through both levels, deferred
/// exits, and the custodian flash guard armed by shares leaving the pool manager.
contract SzrPoolsTreasuryExitsTest is PoolsTreasuryWorld {
    uint256 internal constant Q128 = 1 << 128;

    uint256 internal idB;
    address internal shareB;
    uint256 internal idA;
    address internal shareA;
    address internal low;
    address internal high;

    function setUp() public override {
        super.setUp();
        (idB, shareB, idA, shareA) = _nested();
        (low, high) = _sorted(address(coin), address(usdg));
    }

    function _swap(uint256 id, address tokenIn, address tokenOut, uint256 amount) internal {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, amount, true, 0);
        pools.swap(steps, address(this), FAR);
    }

    function _feesOnB() internal {
        _swap(idB, address(coin), address(usdg), 1_000e18);
        _swap(idB, address(usdg), address(coin), 1_000e18);
    }

    function _feesOnA() internal {
        _swap(idA, shareB, address(backing), 1_000e18);
        _swap(idA, address(backing), shareB, 1_000e18);
    }

    function _feeTokensA() internal view returns (address[] memory) {
        return INestedIndexPools(address(pools)).feeTokens(idA);
    }

    /// (a) Exit the outer pool, then the inner one; fees earned before each exit are
    /// collected in full afterwards.
    function test_exitBothLevelsKeepsTheFeesEarnedBeforeEachExit() public {
        TestAsset(shareA).transfer(address(treasury), 100_000e18);
        _feesOnA();
        _feesOnB();
        address[] memory feeTokens = _feeTokensA();
        uint256[] memory earnedA = pools.earned(idA, address(treasury));
        assertGt(earnedA[0] + earnedA[1], 0, "outer fees");
        treasury.exitIndex(idA, 100_000e18, new uint256[](2), new address[](0), FAR);
        assertEq(TestAsset(shareA).balanceOf(address(treasury)), 0);
        assertGt(TestAsset(shareB).balanceOf(address(treasury)), 0, "inner shares paid");
        assertGt(backing.balanceOf(address(treasury)), 0, "plain token paid");
        uint256[] memory collectedA = treasury.collectIndex(idA, feeTokens);
        for (uint256 index; index < feeTokens.length; index++) {
            assertEq(collectedA[index], earnedA[index], "outer fees kept");
        }
        _feesOnB();
        uint256[] memory earnedB = pools.earned(idB, address(treasury));
        assertGt(earnedB[0], 0, "inner fees");
        uint256 held = TestAsset(shareB).balanceOf(address(treasury));
        uint256[] memory preview = pools.previewExit(idB, held);
        uint256 lowBefore = TestAsset(low).balanceOf(address(treasury));
        treasury.exitIndex(idB, held, new uint256[](2), new address[](0), FAR);
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
        assertEq(TestAsset(low).balanceOf(address(treasury)), lowBefore + preview[0]);
        uint256[] memory collectedB = treasury.collectIndex(idB, _list(low, high));
        assertEq(collectedB[0], earnedB[0], "inner fees kept");
        assertEq(collectedB[1], earnedB[1], "inner fees kept");
    }

    /// (b) Deferring the plain token: a stranger's claim pays the treasury.
    function test_exitDeferringThePlainTokenIsClaimedToTheTreasury() public {
        TestAsset(shareA).transfer(address(treasury), 100_000e18);
        uint256 held = backing.balanceOf(address(treasury));
        uint256 aliceHeld = backing.balanceOf(alice);
        treasury.exitIndex(idA, 100_000e18, new uint256[](2), _list(address(backing)), FAR);
        uint256 deferred = pools.deferred(address(treasury), address(backing));
        assertGt(deferred, 0);
        assertEq(backing.balanceOf(address(treasury)), held, "deferred, not paid");
        vm.prank(alice);
        assertEq(treasury.claimIndex(address(backing)), deferred);
        assertEq(backing.balanceOf(address(treasury)), held + deferred);
        assertEq(backing.balanceOf(alice), aliceHeld);
    }

    /// (b) Deferring the inner share is refused: deferred, the shares would sit in the pools
    /// contract counted by no one, and the inner pool's fees on them in that window would be
    /// credited to no one (`ShareDeferred`).
    function test_exitDeferringTheInnerShareReverts() public {
        TestAsset(shareA).transfer(address(treasury), 100_000e18);
        vm.expectRevert(IndexPoolsState.ShareDeferred.selector);
        treasury.exitIndex(idA, 100_000e18, new uint256[](2), _list(shareB), FAR);
        assertEq(pools.deferred(address(treasury), shareB), 0);
    }

    // ---------------------------------------------------------------- flash guard (c)

    function _runnerManager() internal returns (CallRunner runner, PoolKey memory key) {
        runner = new CallRunner();
        locker.nominateManager(address(runner));
        vm.prank(address(runner));
        locker.acceptManager();
        TestAsset(shareB).approve(address(provider), type(uint256).max);
        key = _v4Pool(address(coin), shareB);
        coin.mint(address(runner), 10_000e18);
        vm.startPrank(address(runner));
        coin.approve(address(swapper), type(uint256).max);
        coin.approve(address(pools), type(uint256).max);
        usdg.approve(address(pools), type(uint256).max);
        vm.stopPrank();
    }

    /// Calls in one transaction: the pool manager pays shares of B out (to the runner, which
    /// passes them to the treasury), B's fees rise, and the treasury sells the shares through
    /// A. With `pushBack`, the runner then puts its remaining shares back into the pool manager.
    function _calls(CallRunner runner, PoolKey memory key, bool pushBack)
        internal
        view
        returns (CallRunner.Call[] memory calls)
    {
        calls = new CallRunner.Call[](pushBack ? 5 : 4);
        bool zeroForOne = Currency.unwrap(key.currency0) == address(coin);
        calls[0] = CallRunner.Call(
            address(swapper),
            abi.encodeCall(
                PoolSwapTest.swap,
                (
                    key,
                    IPoolManager.SwapParams(
                        zeroForOne,
                        -int256(200e18),
                        zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                    ),
                    PoolSwapTest.TestSettings(false, false),
                    ""
                )
            )
        );
        calls[1] = CallRunner.Call(
            shareB, abi.encodeCall(ERC20.transfer, (address(treasury), 100e18))
        );
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(idB, address(coin), address(usdg), 1_000e18, true, 0);
        calls[2] = CallRunner.Call(
            address(pools), abi.encodeCall(IndexPools.swap, (steps, address(runner), FAR))
        );
        calls[3] = CallRunner.Call(
            address(treasury),
            abi.encodeCall(
                treasury.back,
                (shareB, 100e18, _route(_indexHop(shareA, address(backing))), 1, FAR)
            )
        );
        if (pushBack) {
            calls[4] = CallRunner.Call(
                shareB, abi.encodeCall(ERC20.transfer, (address(manager), 10e18))
            );
        }
    }

    /// The guard is armed for the pool manager (shares of B left it, then B's fees rose), and
    /// the treasury's route still succeeds because nothing returns to the pool manager.
    function test_aRouteAfterSharesLeftThePoolManagerAndFeesRoseSucceeds() public {
        (CallRunner runner, PoolKey memory key) = _runnerManager();
        uint256 reserve = core.reserveCash();
        runner.run(_calls(runner, key, false));
        assertGt(core.reserveCash(), reserve, "the sale was backed");
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
    }

    /// Pushing those shares back into the pool manager in the same transaction is refused by
    /// the guard (the treasury cannot do it itself: a share into a v4 hop is `ShareInput`).
    /// Without that step the same transaction goes through; nothing is stuck.
    function test_pushingTheSharesBackIntoThePoolManagerRevertsAndARetryWithoutItWorks()
        public
    {
        (CallRunner runner, PoolKey memory key) = _runnerManager();
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        runner.run(_calls(runner, key, true));
        runner.run(_calls(runner, key, false));
        assertEq(TestAsset(shareB).balanceOf(address(treasury)), 0);
        // The treasury's own route that would hand shares to the pool manager never gets
        // that far.
        TestAsset(shareB).transfer(address(treasury), 10e18);
        vm.prank(address(runner));
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.back(shareB, 10e18, _route(_v4Hop(key, address(coin))), 0, FAR);
    }
}
