// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsRouter } from "../src/index/periphery/IndexPoolsRouter.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsRouterBase, PoolsRouterNoReceive } from "./IndexPoolsRouter.t.sol";

/// @notice Hook that transfers `amount` of `token` to `to` in `afterSwap`.
contract DonateInHook is IIndexPoolsHook {
    address public token;
    address public to;
    uint256 public amount;

    function configure(address token_, address to_, uint256 amount_) external {
        token = token_;
        to = to_;
        amount = amount_;
    }

    function beforeSwap(uint256, address, address, address) external { }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        if (amount == 0) return;
        SafeTransferLib.safeTransfer(token, to, amount);
    }
}

/// @notice Hook that attempts to reenter `target` with `payload` in both hook callbacks.
contract ReentrantHook is IIndexPoolsHook {
    address public target;
    bytes public payload;
    bool public beforeReentered;
    bool public beforeOk;
    bytes public beforeResult;
    bool public afterReentered;
    bool public afterOk;
    bytes public afterResult;

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
        beforeReentered = false;
        beforeOk = false;
        beforeResult = "";
        afterReentered = false;
        afterOk = false;
        afterResult = "";
    }

    function beforeSwap(uint256, address, address, address) external {
        if (target == address(0)) return;
        beforeReentered = true;
        (beforeOk, beforeResult) = target.call(payload);
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        if (target == address(0)) return;
        afterReentered = true;
        (afterOk, afterResult) = target.call(payload);
    }
}

/// @notice USDT-style token that reverts when changing a non-zero allowance to non-zero.
contract UsdtLikeToken is IndexToken {
    error NonZeroApprove();

    constructor(uint8 places_) IndexToken(places_) { }

    function approve(address spender, uint256 amount) public override returns (bool) {
        if (amount != 0) {
            if (allowance(msg.sender, spender) != 0) revert NonZeroApprove();
        }
        return super.approve(spender, amount);
    }
}

contract IndexPoolsRouterGapsTest is IndexPoolsRouterBase {
    function _ethOut() internal view returns (IndexPools.Step[] memory) {
        return _steps1(_step(idWethA, address(tokenA), address(weth), 1e18, true, 0));
    }

    // 1a
    function test_gap_ethOutZeroRecipient() public {
        IndexPools.Step[] memory s = _ethOut();
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidRecipient.selector);
        router.swap(s, address(tokenA), 1e18, address(0), 0, address(0), FAR);
        _assertR1R3();
    }

    // 1d
    function test_gap_ethOutPoolsRecipient() public {
        IndexPools.Step[] memory s = _ethOut();
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidRecipient.selector);
        router.swap(s, address(tokenA), 1e18, address(0), 0, address(pools), FAR);
        _assertR1R3();
    }

    // X2
    function test_gap_excessMsgValue() public {
        IndexPools.Step[] memory s =
            _steps1(_step(idWethA, address(weth), address(tokenA), 1 ether, true, 0));
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidValue.selector);
        router.swap{ value: 2 ether }(
            s, address(0), 1 ether, address(tokenA), 0, recipient, FAR
        );
        _assertR1R3();
    }

    // X3
    function test_gap_deadlineForwarded() public {
        vm.warp(1000);
        IndexPools.Step[] memory s =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        vm.prank(trader);
        vm.expectRevert(bytes4(keccak256("Expired()")));
        router.swap(s, address(tokenA), 1e18, address(tokenB), 0, recipient, 999);
        _assertR1R3();
    }

    // 25
    function test_gap_noPersistentStorageWrites() public {
        IndexPools.Step[] memory s =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        vm.record();
        vm.prank(trader);
        router.swap(s, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);
        (, bytes32[] memory writes) = vm.accesses(address(router));
        assertEq(writes.length, 0);
        _assertR1R3();
    }

    // X9: ETH out with a leg whose tokenOut is never a later tokenIn.
    function test_gap_ethOutForwardsOutputOnlyToken() public {
        IndexPools.Step[] memory s = _steps2(
            _step(idWethA, address(tokenA), address(weth), 1e18, true, 0),
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0)
        );
        (, uint256[] memory qOut) = router.quote(s);
        uint256 ethBefore = recipient.balance;
        vm.prank(trader);
        (, uint256 received) =
            router.swap(s, address(tokenA), 2e18, address(0), qOut[0], recipient, FAR);
        assertEq(received, qOut[0]);
        assertEq(recipient.balance - ethBefore, qOut[0]);
        assertEq(tokenB.balanceOf(recipient), qOut[1]);
        _assertR1R3();
    }

    // X10: ETH out with zero weth produced, recipient cannot receive ETH.
    function test_gap_ethOutZeroAmountSkipsEthSend() public {
        PoolsRouterNoReceive sink = new PoolsRouterNoReceive();
        IndexPools.Step[] memory s =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        (, uint256[] memory qOut) = router.quote(s);
        vm.prank(trader);
        (, uint256 received) =
            router.swap(s, address(tokenA), 1e18, address(0), 0, address(sink), FAR);
        assertEq(received, 0);
        assertEq(tokenB.balanceOf(address(sink)), qOut[0]);
        _assertR1R3();
    }

    // X18
    function test_gap_quoteNonAdjacentRepeatedPool() public {
        IndexPools.Step[] memory s = _steps3(
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0),
            _step(idBC, address(tokenB), address(tokenC), 1e18, true, 0),
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0)
        );
        vm.expectRevert(IndexPoolsRouter.RepeatedPool.selector);
        router.quote(s);
        _assertR1R3();
    }

    // 8: dust on router must not let pools pull more than maxIn.
    function test_gap_allowanceCapsPullAtMaxIn() public {
        tokenA.mint(address(router), 5e18);
        _snapshotBaseline();
        IndexPools.Step[] memory s =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 5e18, false, FAR));
        (uint256[] memory qIn,) = router.quote(s);
        vm.prank(trader);
        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        router.swap(s, address(tokenA), qIn[0] - 1, address(tokenB), 0, recipient, FAR);
        _assertR1R3();
    }

    // A1: honest arbitrage cycle with ETH out succeeds (amountIn == 0, full refund + profit).
    function test_gap_arbitrageCycleEthOutSucceeds() public {
        uint256 idCheapB = _createPairPoolWithUnits(
            address(tokenA), 1000, address(tokenB), 3000, address(0), 0
        );
        uint256 idCheapA = _createPairPoolWithUnits(
            address(tokenA), 3000, address(tokenB), 1000, address(0), 0
        );
        IndexPools.Step[] memory steps = _steps3(
            _step(idCheapB, address(tokenA), address(tokenB), 10e18, true, 0),
            _step(idCheapA, address(tokenB), address(tokenA), 25e18, true, 0),
            _step(idBWeth, address(tokenB), address(weth), 4e18, true, 0)
        );
        (, uint256[] memory qOut) = router.quote(steps);
        assertGt(qOut[1], 10e18);
        assertGt(qOut[0], 29e18);
        uint256 profitA = qOut[1] - 10e18;
        uint256 surplusB = qOut[0] - 29e18;
        uint256 traderABefore = tokenA.balanceOf(trader);
        uint256 recipEthBefore = recipient.balance;

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(tokenA), address(0), 0, qOut[2]
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) =
            router.swap(steps, address(tokenA), 10e18, address(0), qOut[2], recipient, FAR);

        assertEq(spent, 0);
        assertEq(received, qOut[2]);
        assertEq(tokenA.balanceOf(trader), traderABefore + profitA);
        assertEq(recipient.balance - recipEthBefore, qOut[2]);
        assertEq(tokenB.balanceOf(recipient), surplusB);
        _assertR1R3();
    }

    // A2: hook sending `spend + 1` of tokenIn to router mid-swap no longer reverts.
    function test_gap_hookSendsMoreThanSpendDoesNotUnderflow() public {
        DonateInHook hook = new DonateInHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        uint256 spend = 5e18;
        uint256 maxIn = 7e18;
        tokenA.mint(address(hook), spend + 1);
        hook.configure(address(tokenA), address(router), spend + 1);

        IndexPools.Step[] memory steps =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), spend, true, 0));
        (, uint256[] memory qOut) = router.quote(steps);
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(tokenA), address(tokenB), 0, qOut[0]
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) =
            router.swap(steps, address(tokenA), maxIn, address(tokenB), qOut[0], recipient, FAR);

        assertEq(spent, 0);
        assertEq(received, qOut[0]);
        assertEq(tokenA.balanceOf(trader), traderBefore + 1);
        assertEq(tokenB.balanceOf(recipient), qOut[0]);
        _assertR1R3();
    }

    // A3: hook donating part of the input reduces amountIn and never goes negative.
    function test_gap_hookDonatesPartialInputReducesAmountIn() public {
        DonateInHook hook = new DonateInHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        IndexPools.Step[] memory steps =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), 10e18, true, 0));

        // Partial donation: 3e18 donated out of 10e18 spent -> amountIn == 7e18.
        tokenA.mint(address(hook), 3e18);
        hook.configure(address(tokenA), address(router), 3e18);
        (, uint256[] memory qOut) = router.quote(steps);
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        (uint256 spent, uint256 received) =
            router.swap(steps, address(tokenA), 10e18, address(tokenB), qOut[0], recipient, FAR);
        assertEq(spent, 7e18);
        assertEq(received, qOut[0]);
        assertEq(tokenA.balanceOf(trader), traderBefore - 7e18);
        _assertR1R3();

        // Exact donation equal to spend -> amountIn == 0.
        tokenA.mint(address(hook), 10e18);
        hook.configure(address(tokenA), address(router), 10e18);
        (, qOut) = router.quote(steps);
        traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        (spent, received) = router.swap(
            steps, address(tokenA), 10e18, address(tokenB), qOut[0], recipient, FAR
        );
        assertEq(spent, 0);
        assertEq(received, qOut[0]);
        assertEq(tokenA.balanceOf(trader), traderBefore);
        _assertR1R3();
    }

    // B: output token starts charging 1% fee after pool start; measured at recipient.
    function test_gap_feeOnTransferOutputMeasuredAtRecipient() public {
        tokenB.setFee(100);
        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 10e18, true, 0));
        (, uint256[] memory qOut) = router.quote(steps);
        uint256 postFee = qOut[0] - qOut[0] * 100 / 10_000;
        assertLt(postFee, qOut[0]);

        // minOut == quote reverts Slippage because recipient receives less after fee.
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        router.swap(steps, address(tokenA), 10e18, address(tokenB), qOut[0], recipient, FAR);

        // minOut == postFee succeeds and reports the recipient's net received amount.
        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(tokenA), address(tokenB), 10e18, postFee
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), 10e18, address(tokenB), postFee, recipient, FAR
        );

        assertEq(spent, 10e18);
        assertEq(received, postFee);
        assertEq(tokenB.balanceOf(recipient), postFee);
        tokenB.setFee(0);
        _assertR1R3();
    }

    // USDT-style input token (reverts on non-zero to non-zero approve) works twice in a row.
    function test_gap_usdtStyleApproveWorksTwiceInARow() public {
        UsdtLikeToken usdt = new UsdtLikeToken(6);
        trackedTokens.push(address(usdt));
        baselineBalances.push(0);
        uint256 idUsdtB = _createPairPool(address(usdt), address(tokenB), 1000, address(0), 0);
        usdt.mint(trader, 100e6);
        vm.prank(trader);
        usdt.approve(address(router), type(uint256).max);

        IndexPools.Step[] memory steps =
            _steps1(_step(idUsdtB, address(usdt), address(tokenB), 2e18, false, FAR));

        // First exact-out swap with refund (pools leaves non-zero allowance before reset to 0).
        (uint256[] memory qIn,) = router.quote(steps);
        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(usdt), qIn[0] + 5e6, address(tokenB), 2e18, recipient, FAR
        );
        assertEq(spent, qIn[0]);
        assertEq(received, 2e18);
        _assertR1R3();

        // Second swap immediately after also works.
        (qIn,) = router.quote(steps);
        vm.prank(trader);
        (spent, received) = router.swap(
            steps, address(usdt), qIn[0] + 5e6, address(tokenB), 2e18, recipient, FAR
        );
        assertEq(spent, qIn[0]);
        assertEq(received, 2e18);
        _assertR1R3();

        // Pre-existing non-zero allowance still succeeds via safeApproveWithRetry.
        vm.prank(address(router));
        usdt.approve(address(pools), 1);
        (qIn,) = router.quote(steps);
        vm.prank(trader);
        (spent, received) = router.swap(
            steps, address(usdt), qIn[0] + 5e6, address(tokenB), 2e18, recipient, FAR
        );
        assertEq(spent, qIn[0]);
        assertEq(received, 2e18);
        _assertR1R3();
    }

    // `quote` passes with exactly MAX_STEPS distinct pools and reverts with MAX_STEPS + 1.
    function test_gap_quoteMaxStepsBoundary() public {
        uint256 maxSteps = pools.MAX_STEPS();
        uint256[] memory ids = new uint256[](maxSteps + 1);
        ids[0] = idAB;
        ids[1] = idAB2;
        for (uint256 i = 2; i <= maxSteps; i++) {
            ids[i] = _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        }

        IndexPools.Step[] memory exactMax = new IndexPools.Step[](maxSteps);
        for (uint256 i; i < maxSteps; i++) {
            exactMax[i] = _step(ids[i], address(tokenA), address(tokenB), 1e18, true, 0);
        }
        (uint256[] memory qIn, uint256[] memory qOut) = router.quote(exactMax);
        assertEq(qIn.length, maxSteps);
        assertEq(qOut.length, maxSteps);
        for (uint256 i; i < maxSteps; i++) {
            assertEq(qIn[i], 1e18);
            assertGt(qOut[i], 0);
        }

        IndexPools.Step[] memory overMax = new IndexPools.Step[](maxSteps + 1);
        for (uint256 i; i <= maxSteps; i++) {
            overMax[i] = _step(ids[i], address(tokenA), address(tokenB), 1e18, true, 0);
        }
        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(overMax);
        _assertR1R3();
    }

    // Reentry through token transfer callbacks (input pull and output push) is refused.
    function test_gap_reentryThroughTokenCallbackRefused() public {
        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        bytes memory reenterCall = abi.encodeCall(
            IndexPoolsRouter.swap,
            (steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR)
        );
        bytes memory expectedErr =
            abi.encodeWithSelector(ReentrancyGuardTransient.Reentrancy.selector);

        // Input token callback during `safeTransferFrom` (before `pools.swap` is entered).
        tokenA.mint(address(tokenA), 5e18);
        vm.prank(address(tokenA));
        tokenA.approve(address(router), type(uint256).max);
        tokenA.setReenter(address(router), reenterCall);
        vm.prank(trader);
        router.swap(steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);
        assertTrue(tokenA.reentered());
        assertFalse(tokenA.reenterOk());
        assertEq(tokenA.reenterResult(), expectedErr);
        _assertR1R3();

        // Output token callback during `pools` payout to `recipient`.
        tokenA.mint(address(tokenB), 5e18);
        vm.prank(address(tokenB));
        tokenA.approve(address(router), type(uint256).max);
        tokenB.setReenter(address(router), reenterCall);
        vm.prank(trader);
        router.swap(steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);
        assertTrue(tokenB.reentered());
        assertFalse(tokenB.reenterOk());
        assertEq(tokenB.reenterResult(), expectedErr);
        _assertR1R3();
    }

    // Reentry through `beforeSwap` and `afterSwap` hooks is refused with the guard's error.
    function test_gap_reentryThroughHookRefused() public {
        ReentrantHook hook = new ReentrantHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        tokenA.mint(address(hook), 5e18);
        vm.prank(address(hook));
        tokenA.approve(address(router), type(uint256).max);

        IndexPools.Step[] memory inner =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        bytes memory reenterCall = abi.encodeCall(
            IndexPoolsRouter.swap,
            (inner, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR)
        );
        hook.arm(address(router), reenterCall);

        IndexPools.Step[] memory outer =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), 1e18, true, 0));
        vm.prank(trader);
        router.swap(outer, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);

        bytes memory expectedErr =
            abi.encodeWithSelector(ReentrancyGuardTransient.Reentrancy.selector);
        assertTrue(hook.beforeReentered());
        assertFalse(hook.beforeOk());
        assertEq(hook.beforeResult(), expectedErr);
        assertTrue(hook.afterReentered());
        assertFalse(hook.afterOk());
        assertEq(hook.afterResult(), expectedErr);
        _assertR1R3();
    }

    // `tokenIn = weth` passed as an ERC-20 (not native ETH): exact-in, refund stays WETH.
    function test_gap_wethAsErc20Input() public {
        IndexPools.Step[] memory exactIn =
            _steps1(_step(idWethA, address(weth), address(tokenA), 2 ether, true, 0));
        (, uint256[] memory qOut) = router.quote(exactIn);
        uint256 wethBefore = weth.balanceOf(trader);
        uint256 ethBefore = trader.balance;

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(weth), address(tokenA), 2 ether, qOut[0]
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            exactIn, address(weth), 2 ether, address(tokenA), qOut[0], recipient, FAR
        );
        assertEq(spent, 2 ether);
        assertEq(received, qOut[0]);
        assertEq(weth.balanceOf(trader), wethBefore - 2 ether);
        assertEq(trader.balance, ethBefore);
        assertEq(tokenA.balanceOf(recipient), qOut[0]);
        _assertR1R3();

        // Exact-out with refund: leftover is refunded as WETH, not unwrapped to ETH.
        IndexPools.Step[] memory exactOut =
            _steps1(_step(idWethA, address(weth), address(tokenA), 3e18, false, FAR));
        (uint256[] memory qIn,) = router.quote(exactOut);
        wethBefore = weth.balanceOf(trader);
        ethBefore = trader.balance;

        vm.prank(trader);
        (spent, received) = router.swap(
            exactOut, address(weth), qIn[0] + 1 ether, address(tokenA), 3e18, recipient, FAR
        );
        assertEq(spent, qIn[0]);
        assertEq(received, 3e18);
        assertEq(weth.balanceOf(trader), wethBefore - qIn[0]);
        assertEq(trader.balance, ethBefore);
        _assertR1R3();

        // Passing msg.value with `tokenIn = weth` reverts UnexpectedValue.
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.UnexpectedValue.selector);
        router.swap{ value: 1 wei }(
            exactIn, address(weth), 2 ether, address(tokenA), 0, recipient, FAR
        );
        _assertR1R3();
    }

    // `ShareInput` refused for an unstarted pool's share and for an outer pool's share.
    function test_gap_shareInputUnstartedAndOuterPool() public {
        uint256 idUnstarted = _create(
            _pairSorted(address(tokenA), address(tokenD)), _equal(2), FEE, address(0), 0
        );
        address unstartedShare = pools.pool(idUnstarted).share;
        assertFalse(pools.pool(idUnstarted).started);
        assertEq(pools.idOf(unstartedShare), idUnstarted);
        trackedTokens.push(unstartedShare);
        baselineBalances.push(0);

        IndexPools.Step[] memory dummySteps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.ShareInput.selector);
        router.swap(dummySteps, unstartedShare, 1e18, address(tokenA), 0, recipient, FAR);
        _assertR1R3();

        // Outer pool holding `shareAB` and `tokenC`.
        address shareAB = pools.pool(idAB).share;
        uint256 idOuter = _createSharePool(shareAB, address(tokenC), 1e22, 1000e6);
        address outerShare = pools.pool(idOuter).share;
        assertEq(pools.idOf(outerShare), idOuter);
        trackedTokens.push(outerShare);
        baselineBalances.push(0);

        IndexShare(outerShare).transfer(trader, 1e20);
        vm.startPrank(trader);
        IndexShare(outerShare).approve(address(router), type(uint256).max);
        vm.expectRevert(IndexPoolsRouter.ShareInput.selector);
        router.swap(dummySteps, outerShare, 1e19, address(tokenC), 0, recipient, FAR);
        vm.stopPrank();
        _assertR1R3();
    }
}
