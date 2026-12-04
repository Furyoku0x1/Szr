// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { WETH } from "solady/tokens/WETH.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { DeployIndexRouter } from "../script/DeployIndexRouter.s.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexRouter } from "../src/index/IndexRouter.sol";
import { IndexToken, IndexWorld, MockIndexHook } from "./utils/IndexWorld.sol";

/// @notice Caller without `receive()` or `fallback()`, used to verify exact-maxIn ETH swaps do
/// not attempt a zero-wei refund.
contract NoReceiveCaller {
    function callSwapExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapExactOut{ value: msg.value }(
            tokenIn, hops, amountOut, maxIn, recipient, deadline
        );
    }

    function callSwapSplitExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Route[] calldata routes,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapSplitExactOut{ value: msg.value }(
            tokenIn, routes, maxIn, recipient, deadline
        );
    }
}

/// @notice Records the recipient's balance at the moment an ETH refund arrives, to verify that
/// `swapExactOut` finishes paying `recipient` before refunding `msg.sender`.
contract RefundOrderSpy {
    address public observedRecipient;
    address public observedToken;
    uint256 public recipientBalanceAtRefund;
    uint256 public refundCount;
    uint256 public lastRefund;

    function watch(address recipient_, address token_) external {
        observedRecipient = recipient_;
        observedToken = token_;
        recipientBalanceAtRefund = 0;
        refundCount = 0;
        lastRefund = 0;
    }

    function callSwapExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapExactOut{ value: msg.value }(
            tokenIn, hops, amountOut, maxIn, recipient, deadline
        );
    }

    function callSwapSplitExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Route[] calldata routes,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapSplitExactOut{ value: msg.value }(
            tokenIn, routes, maxIn, recipient, deadline
        );
    }

    receive() external payable {
        refundCount++;
        lastRefund = msg.value;
        if (observedToken == address(0)) {
            recipientBalanceAtRefund = observedRecipient.balance;
            return;
        }
        recipientBalanceAtRefund = ERC20(observedToken).balanceOf(observedRecipient);
    }
}

/// @notice Malicious ETH receiver / caller that attempts to reenter `IndexRouter` on `receive()`.
contract EthReenterer {
    address public target;
    bytes public payload;
    bool public reentered;
    bool public reenterOk;
    bytes public reenterResult;

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
        reentered = false;
        reenterOk = false;
        reenterResult = "";
    }

    function callSwapExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Hop[] calldata hops,
        uint256 amountOut,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapExactOut{ value: msg.value }(
            tokenIn, hops, amountOut, maxIn, recipient, deadline
        );
    }

    function callSwapSplitExactOut(
        IndexRouter router,
        address tokenIn,
        IndexRouter.Route[] calldata routes,
        uint256 maxIn,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256) {
        return router.swapSplitExactOut{ value: msg.value }(
            tokenIn, routes, maxIn, recipient, deadline
        );
    }

    receive() external payable {
        if (reentered) return;
        if (target == address(0)) return;
        reentered = true;
        (reenterOk, reenterResult) = target.call(payload);
    }
}

abstract contract IndexRouterBase is IndexWorld {
    WETH internal weth;
    IndexRouter internal router;

    IndexToken internal tokenA;
    IndexToken internal tokenB;
    IndexToken internal tokenC;
    IndexToken internal tokenD;

    IndexPool internal poolWethA;
    IndexPool internal poolAB;
    IndexPool internal poolBC;
    IndexPool internal poolCD;

    address internal trader = makeAddr("trader");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        weth = new WETH();
        router = new IndexRouter(factory, address(weth));

        tokenA = new IndexToken(18);
        tokenB = new IndexToken(18);
        tokenC = new IndexToken(6);
        tokenD = new IndexToken(18);

        poolWethA = _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        poolAB = _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        poolBC = _createPairPool(address(tokenB), address(tokenC), 1000, address(0), 0);
        poolCD = _createPairPool(address(tokenC), address(tokenD), 1000, address(0), 0);

        _fundTrader();
    }

    function _fundTrader() internal {
        tokenA.mint(trader, 100e18);
        tokenB.mint(trader, 100e18);
        tokenC.mint(trader, 100e6);
        tokenD.mint(trader, 100e18);
        vm.deal(trader, 100 ether);
        vm.startPrank(trader);
        weth.deposit{ value: 20 ether }();
        weth.approve(address(router), type(uint256).max);
        tokenA.approve(address(router), type(uint256).max);
        tokenB.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        tokenD.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function _createPairPool(
        address first,
        address second,
        uint256 units,
        address hook,
        uint32 hookGas
    ) internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        if (first < second) {
            list[0] = first;
            list[1] = second;
        } else {
            list[0] = second;
            list[1] = first;
        }
        pool = _create(list, _equal(2), FEE, hook, hookGas);
        uint256[] memory amounts = new uint256[](2);
        for (uint256 index; index < 2; index++) {
            uint256 raw = units * 10 ** ERC20(list[index]).decimals();
            amounts[index] = raw;
            _mintOrWrap(list[index], address(this), raw);
            ERC20(list[index]).approve(address(pool), type(uint256).max);
        }
        pool.start(amounts, 1e24, FAR);
    }

    function _mintOrWrap(address token, address to, uint256 amount) internal {
        if (token == address(weth)) {
            vm.deal(to, to.balance + amount);
            vm.prank(to);
            weth.deposit{ value: amount }();
            return;
        }
        IndexToken(token).mint(to, amount);
    }

    function _hops1(IndexPool p0, address out0)
        internal
        pure
        returns (IndexRouter.Hop[] memory)
    {
        IndexRouter.Hop[] memory hops = new IndexRouter.Hop[](1);
        hops[0] = IndexRouter.Hop(address(p0), out0);
        return hops;
    }

    function _hops2(IndexPool p0, address out0, IndexPool p1, address out1)
        internal
        pure
        returns (IndexRouter.Hop[] memory)
    {
        IndexRouter.Hop[] memory hops = new IndexRouter.Hop[](2);
        hops[0] = IndexRouter.Hop(address(p0), out0);
        hops[1] = IndexRouter.Hop(address(p1), out1);
        return hops;
    }

    function _hops3(
        IndexPool p0,
        address out0,
        IndexPool p1,
        address out1,
        IndexPool p2,
        address out2
    ) internal pure returns (IndexRouter.Hop[] memory) {
        IndexRouter.Hop[] memory hops = new IndexRouter.Hop[](3);
        hops[0] = IndexRouter.Hop(address(p0), out0);
        hops[1] = IndexRouter.Hop(address(p1), out1);
        hops[2] = IndexRouter.Hop(address(p2), out2);
        return hops;
    }

    function _hops4(
        IndexPool p0,
        address out0,
        IndexPool p1,
        address out1,
        IndexPool p2,
        address out2,
        IndexPool p3,
        address out3
    ) internal pure returns (IndexRouter.Hop[] memory) {
        IndexRouter.Hop[] memory hops = new IndexRouter.Hop[](4);
        hops[0] = IndexRouter.Hop(address(p0), out0);
        hops[1] = IndexRouter.Hop(address(p1), out1);
        hops[2] = IndexRouter.Hop(address(p2), out2);
        hops[3] = IndexRouter.Hop(address(p3), out3);
        return hops;
    }

    function _routes2(
        IndexRouter.Hop[] memory h0,
        uint256 a0,
        IndexRouter.Hop[] memory h1,
        uint256 a1
    ) internal pure returns (IndexRouter.Route[] memory routes) {
        routes = new IndexRouter.Route[](2);
        routes[0] = IndexRouter.Route(h0, a0);
        routes[1] = IndexRouter.Route(h1, a1);
    }

    function _assertRouterClean() internal view {
        assertEq(address(router).balance, 0, "router eth");
        address[5] memory tokens =
            [address(weth), address(tokenA), address(tokenB), address(tokenC), address(tokenD)];
        address[4] memory pools =
            [address(poolWethA), address(poolAB), address(poolBC), address(poolCD)];
        for (uint256 index; index < tokens.length; index++) {
            assertEq(ERC20(tokens[index]).balanceOf(address(router)), 0, "router bal");
            for (uint256 at; at < pools.length; at++) {
                assertEq(
                    ERC20(tokens[index]).allowance(address(router), pools[at]),
                    0,
                    "router allowance"
                );
            }
        }
    }
}

contract IndexRouterTest is IndexRouterBase {
    // 1. Constructor rejects zero factory or zero weth.
    function test_constructorRejectsZeroAddresses() public {
        vm.expectRevert(IndexRouter.ZeroAddress.selector);
        new IndexRouter(IndexPoolFactory(address(0)), address(weth));
        vm.expectRevert(IndexRouter.ZeroAddress.selector);
        new IndexRouter(factory, address(0));
    }

    // 2. Direct ETH send to router from non-WETH reverts NotWeth().
    function test_directEthSendRevertsNotWeth() public {
        vm.deal(trader, 1 ether);
        vm.prank(trader);
        (bool ok, bytes memory data) = address(router).call{ value: 1 ether }("");
        assertFalse(ok);
        assertEq(data, abi.encodeWithSelector(IndexRouter.NotWeth.selector));
    }

    // 3. Single-hop swapExactIn (ERC-20 -> ERC-20).
    function test_swapExactInSingleHopErc20() public {
        IndexRouter.Hop[] memory hops = _hops1(poolAB, address(tokenB));
        uint256 amountIn = 10e18;
        uint256 quoted = router.quoteExactIn(address(tokenA), hops, amountIn);
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexRouter.Swapped(
            trader, address(tokenA), address(tokenB), amountIn, quoted, recipient
        );
        vm.prank(trader);
        uint256 amountOut =
            router.swapExactIn(address(tokenA), hops, amountIn, quoted, recipient, FAR);

        assertEq(amountOut, quoted);
        assertEq(tokenA.balanceOf(trader), traderBefore - amountIn);
        assertEq(tokenB.balanceOf(recipient), quoted);
        _assertRouterClean();
    }

    // 4. Multi-hop swapExactIn (2-hop, 3-hop, and 4-hop).
    function test_swapExactInMultiHopErc20() public {
        IndexRouter.Hop[] memory hops2 =
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC));
        uint256 quote2 = router.quoteExactIn(address(tokenA), hops2, 10e18);
        vm.prank(trader);
        uint256 out2 = router.swapExactIn(address(tokenA), hops2, 10e18, quote2, recipient, FAR);
        assertEq(out2, quote2);
        assertEq(tokenC.balanceOf(recipient), quote2);
        _assertRouterClean();

        IndexRouter.Hop[] memory hops3 =
            _hops3(poolAB, address(tokenB), poolBC, address(tokenC), poolCD, address(tokenD));
        uint256 quote3 = router.quoteExactIn(address(tokenA), hops3, 5e18);
        vm.prank(trader);
        uint256 out3 = router.swapExactIn(address(tokenA), hops3, 5e18, quote3, recipient, FAR);
        assertEq(out3, quote3);
        assertEq(tokenD.balanceOf(recipient), quote3);
        _assertRouterClean();

        IndexRouter.Hop[] memory hops4 = _hops4(
            poolWethA,
            address(tokenA),
            poolAB,
            address(tokenB),
            poolBC,
            address(tokenC),
            poolCD,
            address(tokenD)
        );
        uint256 quote4 = router.quoteExactIn(address(weth), hops4, 2e18);
        uint256 recipientBefore = tokenD.balanceOf(recipient);
        vm.prank(trader);
        uint256 out4 = router.swapExactIn(address(weth), hops4, 2e18, quote4, recipient, FAR);
        assertEq(out4, quote4);
        assertEq(tokenD.balanceOf(recipient) - recipientBefore, quote4);
        _assertRouterClean();
    }

    // 5a. Native ETH -> ERC-20 and ERC-20 -> Native ETH via swapExactIn (single-hop).
    function test_swapExactInNativeEthSingleHop() public {
        IndexRouter.Hop[] memory hopsEthA = _hops1(poolWethA, address(tokenA));
        uint256 quoteA = router.quoteExactIn(address(0), hopsEthA, 5 ether);
        uint256 traderEthBefore = trader.balance;
        vm.prank(trader);
        uint256 outA = router.swapExactIn{ value: 5 ether }(
            address(0), hopsEthA, 5 ether, quoteA, recipient, FAR
        );
        assertEq(outA, quoteA);
        assertEq(trader.balance, traderEthBefore - 5 ether);
        assertEq(tokenA.balanceOf(recipient), quoteA);
        _assertRouterClean();

        IndexRouter.Hop[] memory hopsAEth = _hops1(poolWethA, address(0));
        uint256 quoteEth = router.quoteExactIn(address(tokenA), hopsAEth, 5e18);
        uint256 recipientEthBefore = recipient.balance;
        vm.prank(trader);
        uint256 outEth =
            router.swapExactIn(address(tokenA), hopsAEth, 5e18, quoteEth, recipient, FAR);
        assertEq(outEth, quoteEth);
        assertEq(recipient.balance, recipientEthBefore + quoteEth);
        _assertRouterClean();
    }

    // 5b. Native ETH -> ERC-20 and ERC-20 -> Native ETH via swapExactIn (multi-hop).
    function test_swapExactInNativeEthMultiHop() public {
        IndexRouter.Hop[] memory hopsEthB =
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB));
        uint256 quoteB = router.quoteExactIn(address(0), hopsEthB, 3 ether);
        vm.prank(trader);
        uint256 outB = router.swapExactIn{ value: 3 ether }(
            address(0), hopsEthB, 3 ether, quoteB, recipient, FAR
        );
        assertEq(outB, quoteB);
        assertEq(tokenB.balanceOf(recipient), quoteB);
        _assertRouterClean();

        IndexRouter.Hop[] memory hopsBEth =
            _hops2(poolAB, address(tokenA), poolWethA, address(0));
        uint256 quoteEth2 = router.quoteExactIn(address(tokenB), hopsBEth, 3e18);
        uint256 recipientEthBefore = recipient.balance;
        vm.prank(trader);
        uint256 outEth2 =
            router.swapExactIn(address(tokenB), hopsBEth, 3e18, quoteEth2, recipient, FAR);
        assertEq(outEth2, quoteEth2);
        assertEq(recipient.balance, recipientEthBefore + quoteEth2);
        _assertRouterClean();
    }

    // 5b. Wrong msg.value reverts InvalidValue / UnexpectedValue.
    function test_swapExactInWrongMsgValueReverts() public {
        IndexRouter.Hop[] memory hopsEthA = _hops1(poolWethA, address(tokenA));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidValue.selector);
        router.swapExactIn{ value: 4 ether }(address(0), hopsEthA, 5 ether, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidValue.selector);
        router.swapExactIn{ value: 6 ether }(address(0), hopsEthA, 5 ether, 0, recipient, FAR);

        IndexRouter.Hop[] memory hopsAB = _hops1(poolAB, address(tokenB));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnexpectedValue.selector);
        router.swapExactIn{ value: 1 wei }(address(tokenA), hopsAB, 5e18, 0, recipient, FAR);
    }

    // 6. Single-hop and multi-hop swapExactOut (ERC-20 -> ERC-20).
    function test_swapExactOutSingleAndMultiHopErc20() public {
        // Single-hop
        IndexRouter.Hop[] memory hops1 = _hops1(poolAB, address(tokenB));
        uint256 target1 = 8e18;
        uint256 quote1 = router.quoteExactOut(address(tokenA), hops1, target1);
        uint256 maxIn1 = quote1 + 5e18;
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexRouter.Swapped(
            trader, address(tokenA), address(tokenB), quote1, target1, recipient
        );
        vm.prank(trader);
        uint256 spent1 =
            router.swapExactOut(address(tokenA), hops1, target1, maxIn1, recipient, FAR);

        assertEq(spent1, quote1);
        assertEq(tokenA.balanceOf(trader), traderBefore - quote1);
        assertEq(tokenB.balanceOf(recipient), target1);
        _assertRouterClean();

        // Multi-hop (3-hop: A -> B -> C -> D)
        IndexRouter.Hop[] memory hops3 =
            _hops3(poolAB, address(tokenB), poolBC, address(tokenC), poolCD, address(tokenD));
        uint256 target3 = 4e18;
        uint256 quote3 = router.quoteExactOut(address(tokenA), hops3, target3);
        uint256 maxIn3 = quote3 + 5e18;
        traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        uint256 spent3 =
            router.swapExactOut(address(tokenA), hops3, target3, maxIn3, recipient, FAR);

        assertEq(spent3, quote3);
        assertEq(tokenA.balanceOf(trader), traderBefore - quote3);
        assertEq(tokenD.balanceOf(recipient), target3);
        _assertRouterClean();
    }

    // 7a. Native ETH -> ERC-20 and ERC-20 -> Native ETH via swapExactOut (single-hop).
    function test_swapExactOutNativeEthSingleHop() public {
        IndexRouter.Hop[] memory hopsEthA = _hops1(poolWethA, address(tokenA));
        uint256 targetA = 4e18;
        uint256 quoteA = router.quoteExactOut(address(0), hopsEthA, targetA);
        uint256 maxEth = quoteA + 2 ether;
        uint256 traderEthBefore = trader.balance;

        vm.prank(trader);
        uint256 spentA = router.swapExactOut{ value: maxEth }(
            address(0), hopsEthA, targetA, maxEth, recipient, FAR
        );
        assertEq(spentA, quoteA);
        assertEq(trader.balance, traderEthBefore - quoteA);
        assertEq(tokenA.balanceOf(recipient), targetA);
        _assertRouterClean();

        IndexRouter.Hop[] memory hopsAEth = _hops1(poolWethA, address(0));
        uint256 targetEth = 3 ether;
        uint256 quoteInA = router.quoteExactOut(address(tokenA), hopsAEth, targetEth);
        uint256 traderABefore = tokenA.balanceOf(trader);
        uint256 recipientEthBefore = recipient.balance;

        vm.prank(trader);
        uint256 spentInA = router.swapExactOut(
            address(tokenA), hopsAEth, targetEth, quoteInA + 2e18, recipient, FAR
        );
        assertEq(spentInA, quoteInA);
        assertEq(tokenA.balanceOf(trader), traderABefore - quoteInA);
        assertEq(recipient.balance, recipientEthBefore + targetEth);
        _assertRouterClean();
    }

    // 7b. Native ETH -> ERC-20 and ERC-20 -> Native ETH via swapExactOut (multi-hop).
    function test_swapExactOutNativeEthMultiHop() public {
        IndexRouter.Hop[] memory hopsEthB =
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB));
        uint256 targetB = 2e18;
        uint256 quoteEthB = router.quoteExactOut(address(0), hopsEthB, targetB);
        uint256 maxEth = quoteEthB + 3 ether;
        uint256 traderEthBefore = trader.balance;

        vm.prank(trader);
        uint256 spentEthB = router.swapExactOut{ value: maxEth }(
            address(0), hopsEthB, targetB, maxEth, recipient, FAR
        );
        assertEq(spentEthB, quoteEthB);
        assertEq(trader.balance, traderEthBefore - quoteEthB);
        assertEq(tokenB.balanceOf(recipient), targetB);
        _assertRouterClean();

        IndexRouter.Hop[] memory hopsBEth =
            _hops2(poolAB, address(tokenA), poolWethA, address(0));
        uint256 targetEth2 = 2 ether;
        uint256 quoteInB = router.quoteExactOut(address(tokenB), hopsBEth, targetEth2);
        uint256 traderBBefore = tokenB.balanceOf(trader);
        uint256 recipientEthBefore = recipient.balance;

        vm.prank(trader);
        uint256 spentInB = router.swapExactOut(
            address(tokenB), hopsBEth, targetEth2, quoteInB + 2e18, recipient, FAR
        );
        assertEq(spentInB, quoteInB);
        assertEq(tokenB.balanceOf(trader), traderBBefore - quoteInB);
        assertEq(recipient.balance, recipientEthBefore + targetEth2);
        _assertRouterClean();
    }

    function test_swapExactOutWrongMsgValueReverts() public {
        IndexRouter.Hop[] memory hopsEthA = _hops1(poolWethA, address(tokenA));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidValue.selector);
        router.swapExactOut{ value: 1 ether }(
            address(0), hopsEthA, 1e18, 2 ether, recipient, FAR
        );

        IndexRouter.Hop[] memory hopsAB = _hops1(poolAB, address(tokenB));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnexpectedValue.selector);
        router.swapExactOut{ value: 1 wei }(address(tokenA), hopsAB, 1e18, 2e18, recipient, FAR);
    }

    // 8a. Validation reverts: path length and unknown pool.
    function test_validationRevertsPathAndPool() public {
        IndexRouter.Hop[] memory empty = new IndexRouter.Hop[](0);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactIn(address(tokenA), empty, 1e18, 0, recipient, FAR);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactIn(address(tokenA), empty, 1e18);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactOut(address(tokenA), empty, 1e18);

        IndexRouter.Hop[] memory tooLong = new IndexRouter.Hop[](5);
        for (uint256 index; index < 5; index++) {
            tooLong[index] = IndexRouter.Hop(address(poolAB), address(tokenB));
        }
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactIn(address(tokenA), tooLong, 1e18, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactOut(address(tokenA), tooLong, 1e18, 10e18, recipient, FAR);

        // Unverified / fake pool (both single-hop and as second hop after a valid pool).
        IndexRouter.Hop[] memory fake1 = _hops1(IndexPool(makeAddr("fake")), address(tokenB));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnknownPool.selector);
        router.swapExactIn(address(tokenA), fake1, 1e18, 0, recipient, FAR);

        vm.expectRevert(IndexRouter.UnknownPool.selector);
        router.quoteExactIn(address(tokenA), fake1, 1e18);

        vm.expectRevert(IndexRouter.UnknownPool.selector);
        router.quoteExactOut(address(tokenA), fake1, 1e18);

        IndexRouter.Hop[] memory fake2 =
            _hops2(poolAB, address(tokenB), IndexPool(makeAddr("fake2")), address(tokenC));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnknownPool.selector);
        router.swapExactOut(address(tokenA), fake2, 1e6, 10e18, recipient, FAR);
    }

    // 8b. Validation reverts: intermediate address(0), recipient, zero amount, expired deadline.
    function test_validationRevertsTokenRecipientAmountDeadline() public {
        // Intermediate address(0) tokenOut
        IndexRouter.Hop[] memory badMid = _hops2(poolWethA, address(0), poolAB, address(tokenB));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.swapExactIn(address(tokenA), badMid, 1e18, 0, recipient, FAR);

        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.quoteExactIn(address(tokenA), badMid, 1e18);

        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.quoteExactOut(address(tokenA), badMid, 1e18);

        IndexRouter.Hop[] memory hops = _hops1(poolAB, address(tokenB));
        // Zero and self recipient
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidRecipient.selector);
        router.swapExactIn(address(tokenA), hops, 1e18, 0, address(0), FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidRecipient.selector);
        router.swapExactOut(address(tokenA), hops, 1e18, 2e18, address(router), FAR);

        // Zero amount
        vm.prank(trader);
        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.swapExactIn(address(tokenA), hops, 0, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.swapExactOut(address(tokenA), hops, 0, 2e18, recipient, FAR);

        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.quoteExactIn(address(tokenA), hops, 0);

        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.quoteExactOut(address(tokenA), hops, 0);

        // Expired deadline
        vm.warp(1000);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Expired.selector);
        router.swapExactIn(address(tokenA), hops, 1e18, 0, recipient, 999);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.Expired.selector);
        router.swapExactOut(address(tokenA), hops, 1e18, 2e18, recipient, 999);
    }

    // 8c. Validation reverts: slippage on swapExactIn and swapExactOut (single & multi-hop).
    function test_validationRevertsSlippage() public {
        IndexRouter.Hop[] memory hops1 = _hops1(poolAB, address(tokenB));
        uint256 qIn1 = router.quoteExactIn(address(tokenA), hops1, 5e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapExactIn(address(tokenA), hops1, 5e18, qIn1 + 1, recipient, FAR);

        uint256 qOut1 = router.quoteExactOut(address(tokenA), hops1, 5e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapExactOut(address(tokenA), hops1, 5e18, qOut1 - 1, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapExactOut(address(tokenA), hops1, 5e18, 0, recipient, FAR);

        IndexRouter.Hop[] memory hops2 =
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC));
        uint256 qIn2 = router.quoteExactIn(address(tokenA), hops2, 5e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapExactIn(address(tokenA), hops2, 5e18, qIn2 + 1, recipient, FAR);

        uint256 qOut2 = router.quoteExactOut(address(tokenA), hops2, 5e6);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapExactOut(address(tokenA), hops2, 5e6, qOut2 - 1, recipient, FAR);
    }

    // 8d. Validation reverts: fee-on-transfer token input reverts TransferMismatch().
    function test_validationRevertsFeeOnTransferInput() public {
        tokenA.setFee(100); // 1% fee on transfer
        IndexRouter.Hop[] memory hops = _hops1(poolAB, address(tokenB));

        vm.prank(trader);
        vm.expectRevert(IndexRouter.TransferMismatch.selector);
        router.swapExactIn(address(tokenA), hops, 5e18, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.TransferMismatch.selector);
        router.swapExactOut(address(tokenA), hops, 1e18, 5e18, recipient, FAR);
    }

    // 9. Hooked pool single-hop swapExactOut when beforeSwap moves price cheaper or pricier.
    function test_hookedSingleHopSwapExactOut() public {
        MockIndexHook hook = new MockIndexHook();
        IndexPool hookedPool =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        hook.setPool(hookedPool);
        tokenA.mint(address(hook), 500e18);
        tokenB.mint(address(hook), 500e18);
        hook.setMode(MockIndexHook.Mode.Honest);

        IndexRouter.Hop[] memory hops = _hops1(hookedPool, address(tokenB));
        uint256 targetOut = 10e18;

        // Case A: Hook swaps tokenB -> tokenA in beforeSwap, making tokenB cheaper.
        // Choose maxIn strictly below the stale pre-swap quote so success proves single-hop
        // skips pre-quoting and lets beforeSwap improve the price.
        uint256 staleQuote = router.quoteExactOut(address(tokenA), hops, targetOut);
        hook.setAction(address(tokenB), address(tokenA), 100e18);
        uint256 maxIn = staleQuote - 1;
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        uint256 spentCheaper =
            router.swapExactOut(address(tokenA), hops, targetOut, maxIn, recipient, FAR);

        assertLt(spentCheaper, maxIn);
        assertEq(tokenA.balanceOf(trader), traderBefore - spentCheaper);
        assertEq(tokenB.balanceOf(recipient), targetOut);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(hookedPool)), 0);

        // Case B: Hook swaps tokenA -> tokenB in beforeSwap, making tokenB slightly pricier
        // but still within maxIn.
        uint256 preQuote = router.quoteExactOut(address(tokenA), hops, targetOut);
        hook.setAction(address(tokenA), address(tokenB), 50e18);
        uint256 generousMax = preQuote + 5e18;
        traderBefore = tokenA.balanceOf(trader);
        uint256 recipientBefore = tokenB.balanceOf(recipient);

        vm.prank(trader);
        uint256 spentPricier =
            router.swapExactOut(address(tokenA), hops, targetOut, generousMax, recipient, FAR);

        assertGt(spentPricier, preQuote);
        assertLt(spentPricier, generousMax);
        assertEq(tokenA.balanceOf(trader), traderBefore - spentPricier);
        assertEq(tokenB.balanceOf(recipient) - recipientBefore, targetOut);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(hookedPool)), 0);
    }

    // 10. Multi-hop swapExactOut where an intermediate hooked pool improves price, refunding
    // surplus intermediate token to msg.sender and leaving zero balance on router.
    function test_hookedMultiHopSwapExactOutRefundsIntermediateSurplus() public {
        MockIndexHook hook = new MockIndexHook();
        IndexPool hookedBC =
            _createPairPool(address(tokenB), address(tokenC), 1000, address(hook), 1_000_000);
        hook.setPool(hookedBC);
        tokenB.mint(address(hook), 500e18);
        tokenC.mint(address(hook), 500e6);
        hook.setMode(MockIndexHook.Mode.Honest);
        // Hook adds tokenC and removes tokenB in beforeSwap, making tokenC cheaper in tokenB.
        hook.setAction(address(tokenC), address(tokenB), 100e6);

        IndexRouter.Hop[] memory hops =
            _hops2(poolAB, address(tokenB), hookedBC, address(tokenC));
        uint256 targetC = 10e6;
        uint256 quotedA = router.quoteExactOut(address(tokenA), hops, targetC);
        uint256 maxInA = quotedA + 2e18;

        uint256 traderABefore = tokenA.balanceOf(trader);
        uint256 traderBBefore = tokenB.balanceOf(trader);
        uint256 recipientCBefore = tokenC.balanceOf(recipient);

        vm.prank(trader);
        uint256 spentA =
            router.swapExactOut(address(tokenA), hops, targetC, maxInA, recipient, FAR);

        assertEq(spentA, quotedA);
        assertEq(tokenA.balanceOf(trader), traderABefore - spentA);
        assertGt(tokenB.balanceOf(trader), traderBBefore);
        assertEq(tokenC.balanceOf(recipient) - recipientCBefore, targetC);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenC.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(poolAB)), 0);
        assertEq(tokenB.allowance(address(router), address(hookedBC)), 0);
    }

    // 11. Reentrancy: malicious token attempting to reenter swapExactIn or swapExactOut fails.
    function test_reentrancyBlocked() public {
        IndexRouter.Hop[] memory hops = _hops1(poolAB, address(tokenB));
        bytes memory reenterIn = abi.encodeCall(
            IndexRouter.swapExactIn, (address(tokenA), hops, 1e18, 0, recipient, FAR)
        );
        bytes memory reenterOut = abi.encodeCall(
            IndexRouter.swapExactOut, (address(tokenA), hops, 1e18, 2e18, recipient, FAR)
        );

        // Reenter swapExactIn during swapExactIn
        tokenA.setReenter(address(router), reenterIn);
        vm.prank(trader);
        router.swapExactIn(address(tokenA), hops, 2e18, 0, recipient, FAR);
        assertTrue(tokenA.reentered());
        assertFalse(tokenA.reenterOk());
        assertEq(
            tokenA.reenterResult(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Reenter swapExactOut during swapExactIn
        tokenA.setReenter(address(router), reenterOut);
        vm.prank(trader);
        router.swapExactIn(address(tokenA), hops, 2e18, 0, recipient, FAR);
        assertFalse(tokenA.reenterOk());
        assertEq(
            tokenA.reenterResult(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Reenter swapExactOut during swapExactOut
        tokenA.setReenter(address(router), reenterOut);
        vm.prank(trader);
        router.swapExactOut(address(tokenA), hops, 1e18, 3e18, recipient, FAR);
        assertFalse(tokenA.reenterOk());
        assertEq(
            tokenA.reenterResult(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Reenter swapExactIn during swapExactOut
        tokenA.setReenter(address(router), reenterIn);
        vm.prank(trader);
        router.swapExactOut(address(tokenA), hops, 1e18, 3e18, recipient, FAR);
        assertFalse(tokenA.reenterOk());
        assertEq(
            tokenA.reenterResult(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );
    }

    // 12. Deploy script test: deploys and wires immutables, rejects non-contract factory or weth.
    function test_deployIndexRouterScript() public {
        DeployIndexRouter script =
            DeployIndexRouter(deployCode("DeployIndexRouter.s.sol:DeployIndexRouter"));
        IndexRouter deployed = script.run(factory, address(weth));
        assertEq(address(deployed.factory()), address(factory));
        assertEq(deployed.weth(), address(weth));

        address eoa = makeAddr("eoa");
        vm.expectRevert(DeployIndexRouter.MissingFactory.selector);
        script.run(IndexPoolFactory(eoa), address(weth));

        vm.expectRevert(DeployIndexRouter.MissingFactory.selector);
        script.run(IndexPoolFactory(address(0)), address(weth));

        vm.expectRevert(DeployIndexRouter.MissingWeth.selector);
        script.run(factory, eoa);

        vm.expectRevert(DeployIndexRouter.MissingWeth.selector);
        script.run(factory, address(0));
    }

    // 13. recipient == weth reverts InvalidRecipient() on both swapExactIn and swapExactOut.
    function test_recipientWethRevertsInvalidRecipient() public {
        IndexRouter.Hop[] memory hops = _hops1(poolWethA, address(0));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidRecipient.selector);
        router.swapExactIn(address(tokenA), hops, 1e18, 0, address(weth), FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidRecipient.selector);
        router.swapExactOut(address(tokenA), hops, 1 ether, 2e18, address(weth), FAR);
    }

    // 14. Duplicate pool in hops reverts InvalidPath() across swaps and quotes.
    function test_duplicatePoolRevertsInvalidPath() public {
        IndexRouter.Hop[] memory adjacent =
            _hops2(poolAB, address(tokenB), poolAB, address(tokenA));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactIn(address(tokenA), adjacent, 1e18, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactOut(address(tokenA), adjacent, 1e18, 5e18, recipient, FAR);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactIn(address(tokenA), adjacent, 1e18);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactOut(address(tokenA), adjacent, 1e18);

        // Non-adjacent duplicate (poolAB -> poolBC -> poolAB).
        IndexRouter.Hop[] memory nonAdjacent =
            _hops3(poolAB, address(tokenB), poolBC, address(tokenC), poolAB, address(tokenA));
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactIn(address(tokenA), nonAdjacent, 1e18, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapExactOut(address(tokenA), nonAdjacent, 1e18, 5e18, recipient, FAR);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactIn(address(tokenA), nonAdjacent, 1e18);

        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteExactOut(address(tokenA), nonAdjacent, 1e18);
    }

    // 15. ETH -> intermediate token -> ETH for both swapExactIn and swapExactOut.
    function test_ethToTokenToEthRoundTrip() public {
        IndexPool poolWethA2 =
            _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        IndexRouter.Hop[] memory hops =
            _hops2(poolWethA, address(tokenA), poolWethA2, address(0));

        // swapExactIn
        uint256 amountIn = 4 ether;
        uint256 quoteOut = router.quoteExactIn(address(0), hops, amountIn);
        uint256 traderBefore = trader.balance;
        uint256 recipientBefore = recipient.balance;
        vm.prank(trader);
        uint256 out = router.swapExactIn{ value: amountIn }(
            address(0), hops, amountIn, quoteOut, recipient, FAR
        );
        assertEq(out, quoteOut);
        assertEq(trader.balance, traderBefore - amountIn);
        assertEq(recipient.balance, recipientBefore + quoteOut);
        assertEq(address(router).balance, 0);
        assertEq(weth.balanceOf(address(router)), 0);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(weth.allowance(address(router), address(poolWethA)), 0);
        assertEq(tokenA.allowance(address(router), address(poolWethA2)), 0);

        // swapExactOut with excess ETH refunded
        uint256 targetOut = 2 ether;
        uint256 quoteIn = router.quoteExactOut(address(0), hops, targetOut);
        uint256 maxEth = quoteIn + 2 ether;
        traderBefore = trader.balance;
        recipientBefore = recipient.balance;
        vm.prank(trader);
        uint256 spent = router.swapExactOut{ value: maxEth }(
            address(0), hops, targetOut, maxEth, recipient, FAR
        );
        assertEq(spent, quoteIn);
        assertEq(trader.balance, traderBefore - quoteIn);
        assertEq(recipient.balance, recipientBefore + targetOut);
        assertEq(address(router).balance, 0);
        assertEq(weth.balanceOf(address(router)), 0);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(weth.allowance(address(router), address(poolWethA)), 0);
        assertEq(tokenA.allowance(address(router), address(poolWethA2)), 0);
    }

    // 16. swapExactOut with exact maxIn == amountIn succeeds from a contract without receive().
    function test_swapExactOutExactMaxInFromNoReceiveContract() public {
        NoReceiveCaller caller = new NoReceiveCaller();
        IndexRouter.Hop[] memory hops = _hops1(poolWethA, address(tokenA));
        uint256 targetOut = 3e18;
        uint256 exactIn = router.quoteExactOut(address(0), hops, targetOut);

        vm.deal(address(caller), exactIn + 1 ether);
        uint256 spent = caller.callSwapExactOut{ value: exactIn }(
            router, address(0), hops, targetOut, exactIn, recipient, FAR
        );
        assertEq(spent, exactIn);
        assertEq(tokenA.balanceOf(recipient), targetOut);
        _assertRouterClean();

        // Confirm that a non-zero refund from the same contract reverts ETHTransferFailed.
        uint256 nextIn = router.quoteExactOut(address(0), hops, targetOut);
        vm.deal(address(caller), nextIn + 1 ether);
        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        caller.callSwapExactOut{ value: nextIn + 1 ether }(
            router, address(0), hops, targetOut, nextIn + 1 ether, recipient, FAR
        );
    }

    // 17a. Hooked hop 0 in multi-hop ERC-20 swapExactOut (improves below stale quote & worsens
    // within maxIn).
    function test_hookedHop0MultiHopSwapExactOutErc20() public {
        MockIndexHook hook = new MockIndexHook();
        IndexPool hookedAB =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        hook.setPool(hookedAB);
        tokenA.mint(address(hook), 500e18);
        tokenB.mint(address(hook), 500e18);
        hook.setMode(MockIndexHook.Mode.Honest);

        IndexRouter.Hop[] memory hops =
            _hops2(hookedAB, address(tokenB), poolBC, address(tokenC));
        uint256 targetC = 10e6;

        // Improves price below stale pre-swap quote.
        uint256 staleQuote = router.quoteExactOut(address(tokenA), hops, targetC);
        hook.setAction(address(tokenB), address(tokenA), 100e18);
        uint256 tightMax = staleQuote - 1;
        uint256 traderBefore = tokenA.balanceOf(trader);
        vm.prank(trader);
        uint256 spentCheaper =
            router.swapExactOut(address(tokenA), hops, targetC, tightMax, recipient, FAR);
        assertLt(spentCheaper, tightMax);
        assertEq(tokenA.balanceOf(trader), traderBefore - spentCheaper);
        assertEq(tokenC.balanceOf(recipient), targetC);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(hookedAB)), 0);

        // Worsens price slightly within maxIn.
        uint256 preQuote = router.quoteExactOut(address(tokenA), hops, targetC);
        hook.setAction(address(tokenA), address(tokenB), 50e18);
        uint256 generousMax = preQuote + 5e18;
        traderBefore = tokenA.balanceOf(trader);
        uint256 recipientBefore = tokenC.balanceOf(recipient);
        vm.prank(trader);
        uint256 spentPricier =
            router.swapExactOut(address(tokenA), hops, targetC, generousMax, recipient, FAR);
        assertGt(spentPricier, preQuote);
        assertLt(spentPricier, generousMax);
        assertEq(tokenA.balanceOf(trader), traderBefore - spentPricier);
        assertEq(tokenC.balanceOf(recipient) - recipientBefore, targetC);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(hookedAB)), 0);
    }

    // 17b. Hooked hop 0 in multi-hop native ETH swapExactOut (improves below stale quote &
    // worsens within maxIn) and verifies ETH refund arrives AFTER recipient is paid.
    function test_hookedHop0MultiHopSwapExactOutEthAndRefundOrder() public {
        MockIndexHook hook = new MockIndexHook();
        IndexPool hookedWethA =
            _createPairPool(address(weth), address(tokenA), 1000, address(hook), 1_000_000);
        IndexPool poolAWeth2 =
            _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        hook.setPool(hookedWethA);
        _mintOrWrap(address(weth), address(hook), 500 ether);
        tokenA.mint(address(hook), 500e18);
        hook.setMode(MockIndexHook.Mode.Honest);

        RefundOrderSpy spy = new RefundOrderSpy();
        IndexRouter.Hop[] memory hops =
            _hops2(hookedWethA, address(tokenA), poolAWeth2, address(0));
        uint256 targetEth = 5 ether;

        // Improves price below stale quote; spy checks recipient ETH balance during refund.
        uint256 staleQuote = router.quoteExactOut(address(0), hops, targetEth);
        hook.setAction(address(tokenA), address(weth), 100e18);
        uint256 tightMax = staleQuote - 1;
        uint256 recipientBefore = recipient.balance;
        spy.watch(recipient, address(0));
        vm.deal(address(spy), tightMax);
        uint256 spentCheaper = spy.callSwapExactOut{ value: tightMax }(
            router, address(0), hops, targetEth, tightMax, recipient, FAR
        );
        assertLt(spentCheaper, tightMax);
        assertEq(spy.refundCount(), 1);
        assertEq(spy.lastRefund(), tightMax - spentCheaper);
        assertEq(spy.recipientBalanceAtRefund(), recipientBefore + targetEth);
        assertEq(address(router).balance, 0);
        assertEq(weth.balanceOf(address(router)), 0);

        // Worsens price within maxIn; spy checks recipient ETH balance during refund.
        uint256 preQuote = router.quoteExactOut(address(0), hops, targetEth);
        hook.setAction(address(weth), address(tokenA), 50 ether);
        uint256 generousMax = preQuote + 5 ether;
        recipientBefore = recipient.balance;
        spy.watch(recipient, address(0));
        vm.deal(address(spy), generousMax);
        uint256 spentPricier = spy.callSwapExactOut{ value: generousMax }(
            router, address(0), hops, targetEth, generousMax, recipient, FAR
        );
        assertGt(spentPricier, preQuote);
        assertLt(spentPricier, generousMax);
        assertEq(spy.refundCount(), 1);
        assertEq(spy.lastRefund(), generousMax - spentPricier);
        assertEq(spy.recipientBalanceAtRefund(), recipientBefore + targetEth);
        assertEq(address(router).balance, 0);
        assertEq(weth.balanceOf(address(router)), 0);
    }

    // 18. Reentrancy via ETH receive() callback on _unwrapTo (recipient) and _refund (caller).
    function test_reentrancyBlockedOnEthCallbacks() public {
        EthReenterer attacker = new EthReenterer();
        IndexRouter.Hop[] memory hopsAB = _hops1(poolAB, address(tokenB));
        bytes memory reenterIn = abi.encodeCall(
            IndexRouter.swapExactIn, (address(tokenA), hopsAB, 1e18, 0, recipient, FAR)
        );
        bytes memory reenterOut = abi.encodeCall(
            IndexRouter.swapExactOut, (address(tokenA), hopsAB, 1e18, 2e18, recipient, FAR)
        );

        // Malicious recipient during swapExactIn _unwrapTo
        IndexRouter.Hop[] memory hopsAEth = _hops1(poolWethA, address(0));
        attacker.arm(address(router), reenterIn);
        vm.prank(trader);
        router.swapExactIn(address(tokenA), hopsAEth, 2e18, 0, address(attacker), FAR);
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Malicious recipient during swapExactOut _unwrapTo
        attacker.arm(address(router), reenterOut);
        vm.prank(trader);
        router.swapExactOut(address(tokenA), hopsAEth, 1 ether, 3e18, address(attacker), FAR);
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Malicious caller during swapExactOut ETH _refund
        IndexRouter.Hop[] memory hopsEthA = _hops1(poolWethA, address(tokenA));
        uint256 quoteIn = router.quoteExactOut(address(0), hopsEthA, 1e18);
        uint256 maxEth = quoteIn + 1 ether;
        attacker.arm(address(router), reenterIn);
        vm.deal(address(attacker), maxEth);
        attacker.callSwapExactOut{ value: maxEth }(
            router, address(0), hopsEthA, 1e18, maxEth, recipient, FAR
        );
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );
    }

    // 19. Pre-existing dust token balances on router do not break swaps or get drained/miscounted.
    function test_preExistingDustBalancePreserved() public {
        uint256 dustA = 12_345;
        uint256 dustB = 67_890;
        uint256 dustC = 543;
        tokenA.mint(address(router), dustA);
        tokenB.mint(address(router), dustB);
        tokenC.mint(address(router), dustC);

        IndexRouter.Hop[] memory hops2 =
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC));
        uint256 quoteIn = router.quoteExactIn(address(tokenA), hops2, 5e18);
        vm.prank(trader);
        uint256 out = router.swapExactIn(address(tokenA), hops2, 5e18, quoteIn, recipient, FAR);
        assertEq(out, quoteIn);
        assertEq(tokenA.balanceOf(address(router)), dustA);
        assertEq(tokenB.balanceOf(address(router)), dustB);
        assertEq(tokenC.balanceOf(address(router)), dustC);

        uint256 targetC = 3e6;
        uint256 quoteOut = router.quoteExactOut(address(tokenA), hops2, targetC);
        uint256 traderBefore = tokenA.balanceOf(trader);
        vm.prank(trader);
        uint256 spent = router.swapExactOut(
            address(tokenA), hops2, targetC, quoteOut + 2e18, recipient, FAR
        );
        assertEq(spent, quoteOut);
        assertEq(tokenA.balanceOf(trader), traderBefore - quoteOut);
        assertEq(tokenA.balanceOf(address(router)), dustA);
        assertEq(tokenB.balanceOf(address(router)), dustB);
        assertEq(tokenC.balanceOf(address(router)), dustC);
    }

    // 20. Degenerate single-hop ETH -> WETH / WETH -> ETH / ETH -> ETH revert SameToken().
    function test_degenerateEthWethSwapsRevertSameToken() public {
        IndexRouter.Hop[] memory toWeth = _hops1(poolWethA, address(weth));
        IndexRouter.Hop[] memory toEth = _hops1(poolWethA, address(0));

        // ETH -> WETH
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactIn{ value: 1 ether }(address(0), toWeth, 1 ether, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactOut{ value: 2 ether }(
            address(0), toWeth, 1 ether, 2 ether, recipient, FAR
        );
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactIn(address(0), toWeth, 1 ether);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactOut(address(0), toWeth, 1 ether);

        // WETH -> ETH
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactIn(address(weth), toEth, 1 ether, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactOut(address(weth), toEth, 1 ether, 2 ether, recipient, FAR);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactIn(address(weth), toEth, 1 ether);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactOut(address(weth), toEth, 1 ether);

        // ETH -> ETH
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactIn{ value: 1 ether }(address(0), toEth, 1 ether, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.swapExactOut{ value: 2 ether }(
            address(0), toEth, 1 ether, 2 ether, recipient, FAR
        );
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactIn(address(0), toEth, 1 ether);
        vm.expectRevert(IndexPool.SameToken.selector);
        router.quoteExactOut(address(0), toEth, 1 ether);
    }
}

contract IndexRouterSplitTest is IndexRouterBase {
    // 21. Split-route swapSplitExactIn & quoteSplitExactIn (2-route parallel split outperforming
    // a single pool on a large trade, quote parity, Swapped event, zero retained balances).
    function test_swapSplitExactInParallelAndOutperformsSinglePool() public {
        IndexPool poolAC =
            _createPairPool(address(tokenA), address(tokenC), 1000, address(0), 0);
        tokenA.mint(trader, 300e18);

        IndexRouter.Route[] memory routes = _routes2(
            _hops1(poolAC, address(tokenC)),
            100e18,
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC)),
            100e18
        );
        uint256 splitQuote = router.quoteSplitExactIn(address(tokenA), routes);
        uint256 singleQuote =
            router.quoteExactIn(address(tokenA), _hops1(poolAC, address(tokenC)), 200e18);
        assertGt(splitQuote, singleQuote);

        uint256 traderBefore = tokenA.balanceOf(trader);
        vm.expectEmit(true, true, true, true, address(router));
        emit IndexRouter.Swapped(
            trader, address(tokenA), address(tokenC), 200e18, splitQuote, recipient
        );
        vm.prank(trader);
        uint256 out =
            router.swapSplitExactIn(address(tokenA), routes, splitQuote, recipient, FAR);

        assertEq(out, splitQuote);
        assertEq(tokenA.balanceOf(trader), traderBefore - 200e18);
        assertEq(tokenC.balanceOf(recipient), splitQuote);
        assertEq(tokenA.allowance(address(router), address(poolAC)), 0);
        _assertRouterClean();
    }

    // 22a. Split-route swapSplitExactIn with native ETH in and native ETH out.
    function test_swapSplitExactInNativeEth() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);

        IndexRouter.Route[] memory ethToB = _routes2(
            _hops1(poolWethB, address(tokenB)),
            3 ether,
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB)),
            3 ether
        );
        uint256 quoteB = router.quoteSplitExactIn(address(0), ethToB);
        uint256 traderEthBefore = trader.balance;
        vm.prank(trader);
        uint256 outB = router.swapSplitExactIn{ value: 6 ether }(
            address(0), ethToB, quoteB, recipient, FAR
        );
        assertEq(outB, quoteB);
        assertEq(trader.balance, traderEthBefore - 6 ether);
        assertEq(tokenB.balanceOf(recipient), quoteB);
        assertEq(weth.allowance(address(router), address(poolWethB)), 0);
        _assertRouterClean();

        IndexRouter.Route[] memory bToEth = _routes2(
            _hops1(poolWethB, address(0)),
            3e18,
            _hops2(poolAB, address(tokenA), poolWethA, address(0)),
            3e18
        );
        uint256 quoteEth = router.quoteSplitExactIn(address(tokenB), bToEth);
        uint256 recipientEthBefore = recipient.balance;
        vm.prank(trader);
        uint256 outEth =
            router.swapSplitExactIn(address(tokenB), bToEth, quoteEth, recipient, FAR);
        assertEq(outEth, quoteEth);
        assertEq(recipient.balance, recipientEthBefore + quoteEth);
        assertEq(tokenB.allowance(address(router), address(poolWethB)), 0);
        _assertRouterClean();
    }

    // 22b. Split-route swapSplitExactIn ETH -> token -> ETH across 4 distinct pools.
    function test_swapSplitExactInEthRoundTrip() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        IndexPool poolWethA2 =
            _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        IndexPool poolWethB2 =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        IndexRouter.Route[] memory ethRound = _routes2(
            _hops2(poolWethA, address(tokenA), poolWethA2, address(0)),
            2 ether,
            _hops2(poolWethB, address(tokenB), poolWethB2, address(0)),
            2 ether
        );
        uint256 quoteRound = router.quoteSplitExactIn(address(0), ethRound);
        uint256 recipientEthBefore = recipient.balance;
        vm.prank(trader);
        uint256 outRound = router.swapSplitExactIn{ value: 4 ether }(
            address(0), ethRound, quoteRound, recipient, FAR
        );
        assertEq(outRound, quoteRound);
        assertEq(recipient.balance, recipientEthBefore + quoteRound);
        assertEq(tokenA.allowance(address(router), address(poolWethA2)), 0);
        assertEq(tokenB.allowance(address(router), address(poolWethB2)), 0);
        _assertRouterClean();
    }

    // 23. Split-route swapSplitExactOut & quoteSplitExactOut (ERC-20 parallel split).
    function test_swapSplitExactOutErc20() public {
        IndexPool poolAC =
            _createPairPool(address(tokenA), address(tokenC), 1000, address(0), 0);
        IndexRouter.Route[] memory routes = _routes2(
            _hops1(poolAC, address(tokenC)),
            5e6,
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC)),
            5e6
        );
        uint256 quoteIn = router.quoteSplitExactOut(address(tokenA), routes);
        uint256 maxIn = quoteIn + 5e18;
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexRouter.Swapped(
            trader, address(tokenA), address(tokenC), quoteIn, 10e6, recipient
        );
        vm.prank(trader);
        uint256 spent = router.swapSplitExactOut(address(tokenA), routes, maxIn, recipient, FAR);

        assertEq(spent, quoteIn);
        assertEq(tokenA.balanceOf(trader), traderBefore - quoteIn);
        assertEq(tokenC.balanceOf(recipient), 10e6);
        assertEq(tokenA.allowance(address(router), address(poolAC)), 0);
        _assertRouterClean();
    }

    // 24a. Split-route swapSplitExactOut with native ETH in and native ETH out.
    function test_swapSplitExactOutNativeEth() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        RefundOrderSpy spy = new RefundOrderSpy();

        // ETH -> tokenB split with excess ETH refunded strictly after recipient receives tokenB.
        IndexRouter.Route[] memory ethToB = _routes2(
            _hops1(poolWethB, address(tokenB)),
            3e18,
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB)),
            3e18
        );
        uint256 quoteIn = router.quoteSplitExactOut(address(0), ethToB);
        uint256 maxEth = quoteIn + 2 ether;
        spy.watch(recipient, address(tokenB));
        vm.deal(address(spy), maxEth);
        uint256 spent = spy.callSwapSplitExactOut{ value: maxEth }(
            router, address(0), ethToB, maxEth, recipient, FAR
        );
        assertEq(spent, quoteIn);
        assertEq(spy.refundCount(), 1);
        assertEq(spy.lastRefund(), 2 ether);
        assertEq(spy.recipientBalanceAtRefund(), 6e18);
        _assertRouterClean();

        // tokenB -> ETH split
        IndexRouter.Route[] memory bToEth = _routes2(
            _hops1(poolWethB, address(0)),
            2 ether,
            _hops2(poolAB, address(tokenA), poolWethA, address(0)),
            2 ether
        );
        uint256 quoteB = router.quoteSplitExactOut(address(tokenB), bToEth);
        uint256 traderBefore = tokenB.balanceOf(trader);
        uint256 recipientEthBefore = recipient.balance;
        vm.prank(trader);
        uint256 spentB =
            router.swapSplitExactOut(address(tokenB), bToEth, quoteB + 3e18, recipient, FAR);
        assertEq(spentB, quoteB);
        assertEq(tokenB.balanceOf(trader), traderBefore - quoteB);
        assertEq(recipient.balance, recipientEthBefore + 4 ether);
        _assertRouterClean();
    }

    // 24b. Split-route swapSplitExactOut ETH -> token -> ETH verifying CEI refund ordering.
    function test_swapSplitExactOutEthRoundTripCei() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        IndexPool poolWethA2 =
            _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        IndexPool poolWethB2 =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        RefundOrderSpy spy = new RefundOrderSpy();
        IndexRouter.Route[] memory ethRound = _routes2(
            _hops2(poolWethA, address(tokenA), poolWethA2, address(0)),
            2 ether,
            _hops2(poolWethB, address(tokenB), poolWethB2, address(0)),
            2 ether
        );
        uint256 quoteRound = router.quoteSplitExactOut(address(0), ethRound);
        uint256 maxEth = quoteRound + 2 ether;
        uint256 recipientEthBefore = recipient.balance;
        spy.watch(recipient, address(0));
        vm.deal(address(spy), maxEth);
        uint256 spentRound = spy.callSwapSplitExactOut{ value: maxEth }(
            router, address(0), ethRound, maxEth, recipient, FAR
        );
        assertEq(spentRound, quoteRound);
        assertEq(spy.refundCount(), 1);
        assertEq(spy.lastRefund(), 2 ether);
        assertEq(spy.recipientBalanceAtRefund(), recipientEthBefore + 4 ether);
        _assertRouterClean();
    }

    // 25a. Split-route validation reverts: routes length, zero leg amount, mismatched tokenOut.
    function test_splitValidationRevertsStructure() public {
        IndexRouter.Route[] memory empty = new IndexRouter.Route[](0);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), empty, 0, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactIn(address(tokenA), empty);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactOut(address(tokenA), empty);

        IndexRouter.Route[] memory tooMany = new IndexRouter.Route[](5);
        for (uint256 index; index < 5; index++) {
            tooMany[index] = IndexRouter.Route(_hops1(poolAB, address(tokenB)), 1e18);
        }
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), tooMany, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactOut(address(tokenA), tooMany, 10e18, recipient, FAR);

        IndexRouter.Route[] memory zeroLeg = _routes2(
            _hops1(poolAB, address(tokenB)), 1e18, _hops1(poolBC, address(tokenB)), 0
        );
        vm.prank(trader);
        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.swapSplitExactIn(address(tokenA), zeroLeg, 0, recipient, FAR);
        vm.expectRevert(IndexRouter.ZeroAmount.selector);
        router.quoteSplitExactOut(address(tokenA), zeroLeg);

        IndexRouter.Route[] memory mismatch = _routes2(
            _hops1(poolAB, address(tokenB)),
            1e18,
            _hops2(poolWethA, address(weth), poolBC, address(tokenC)),
            1e18
        );
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.swapSplitExactIn(address(tokenA), mismatch, 0, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.quoteSplitExactIn(address(tokenA), mismatch);

        IndexPool poolWethA2 =
            _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        IndexRouter.Route[] memory ethVsWeth = _routes2(
            _hops1(poolWethA, address(0)), 1e18, _hops1(poolWethA2, address(weth)), 1e18
        );
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.quoteSplitExactOut(address(tokenA), ethVsWeth);
    }

    // 25b. Split-route validation reverts: duplicate pool across legs and unverified pool.
    function test_splitValidationRevertsDuplicateAndFakePool() public {
        IndexRouter.Route[] memory dupAcross = _routes2(
            _hops1(poolAB, address(tokenB)), 1e18, _hops1(poolAB, address(tokenB)), 1e18
        );
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), dupAcross, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactOut(address(tokenA), dupAcross, 5e18, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactIn(address(tokenA), dupAcross);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactOut(address(tokenA), dupAcross);

        IndexRouter.Route[] memory fakeLeg = _routes2(
            _hops1(poolAB, address(tokenB)),
            1e18,
            _hops1(IndexPool(makeAddr("fakeSplit")), address(tokenB)),
            1e18
        );
        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnknownPool.selector);
        router.swapSplitExactIn(address(tokenA), fakeLeg, 0, recipient, FAR);
    }

    // 25b. Split-route validation reverts: aggregate slippage, budget exhaustion, wrong msg.value.
    function test_splitValidationRevertsSlippageAndValue() public {
        IndexPool poolAC =
            _createPairPool(address(tokenA), address(tokenC), 1000, address(0), 0);
        IndexRouter.Route[] memory routesIn = _routes2(
            _hops1(poolAC, address(tokenC)),
            5e18,
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC)),
            5e18
        );
        uint256 qIn = router.quoteSplitExactIn(address(tokenA), routesIn);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapSplitExactIn(address(tokenA), routesIn, qIn + 1, recipient, FAR);

        IndexRouter.Route[] memory routesOut = _routes2(
            _hops1(poolAC, address(tokenC)),
            5e6,
            _hops2(poolAB, address(tokenB), poolBC, address(tokenC)),
            5e6
        );
        uint256 qOut = router.quoteSplitExactOut(address(tokenA), routesOut);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapSplitExactOut(address(tokenA), routesOut, qOut - 1, recipient, FAR);

        // Exact leg-0 cost exhausts remaining budget to 0 before leg 1 starts.
        uint256 leg0Cost =
            router.quoteExactOut(address(tokenA), _hops1(poolAC, address(tokenC)), 5e6);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapSplitExactOut(address(tokenA), routesOut, leg0Cost, recipient, FAR);

        // Wrong msg.value on ETH and ERC-20 split swaps
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        IndexRouter.Route[] memory ethRoutes = _routes2(
            _hops1(poolWethB, address(tokenB)),
            2 ether,
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB)),
            2 ether
        );
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidValue.selector);
        router.swapSplitExactIn{ value: 3 ether }(address(0), ethRoutes, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidValue.selector);
        router.swapSplitExactOut{ value: 1 ether }(
            address(0), ethRoutes, 5 ether, recipient, FAR
        );

        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnexpectedValue.selector);
        router.swapSplitExactIn{ value: 1 wei }(address(tokenA), routesIn, 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexRouter.UnexpectedValue.selector);
        router.swapSplitExactOut{ value: 1 wei }(
            address(tokenA), routesOut, qOut, recipient, FAR
        );
    }

    // 26. Hooked pools inside swapSplitExactOut legs: leg 0 improves below stale quote, and
    // leg 1's intermediate hooked pool refunds surplus while keeping remaining exact.
    function test_swapSplitExactOutHookedLegs() public {
        MockIndexHook hook0 = new MockIndexHook();
        IndexPool hookedAC =
            _createPairPool(address(tokenA), address(tokenC), 1000, address(hook0), 1_000_000);
        hook0.setPool(hookedAC);
        tokenA.mint(address(hook0), 500e18);
        tokenC.mint(address(hook0), 500e6);
        hook0.setMode(MockIndexHook.Mode.Honest);
        hook0.setAction(address(tokenC), address(tokenA), 100e6);

        MockIndexHook hook1 = new MockIndexHook();
        IndexPool hookedBC =
            _createPairPool(address(tokenB), address(tokenC), 1000, address(hook1), 1_000_000);
        hook1.setPool(hookedBC);
        tokenB.mint(address(hook1), 500e18);
        tokenC.mint(address(hook1), 500e6);
        hook1.setMode(MockIndexHook.Mode.Honest);
        hook1.setAction(address(tokenC), address(tokenB), 100e6);

        IndexRouter.Route[] memory routes = _routes2(
            _hops1(hookedAC, address(tokenC)),
            5e6,
            _hops2(poolAB, address(tokenB), hookedBC, address(tokenC)),
            5e6
        );
        uint256 staleQuote = router.quoteSplitExactOut(address(tokenA), routes);
        uint256 tightMax = staleQuote - 1;
        uint256 traderABefore = tokenA.balanceOf(trader);
        uint256 traderBBefore = tokenB.balanceOf(trader);

        vm.prank(trader);
        uint256 spent =
            router.swapSplitExactOut(address(tokenA), routes, tightMax, recipient, FAR);

        assertLt(spent, tightMax);
        assertEq(tokenA.balanceOf(trader), traderABefore - spent);
        assertGt(tokenB.balanceOf(trader), traderBBefore);
        assertEq(tokenC.balanceOf(recipient), 10e6);
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenC.balanceOf(address(router)), 0);
        assertEq(tokenA.allowance(address(router), address(hookedAC)), 0);
        assertEq(tokenB.allowance(address(router), address(hookedBC)), 0);
        _assertRouterClean();
    }

    // 27a. swapSplitExactOut with exact maxIn == amountIn succeeds from NoReceiveCaller.
    function test_swapSplitExactOutNoReceiveCaller() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        NoReceiveCaller caller = new NoReceiveCaller();
        IndexRouter.Route[] memory ethToB = _routes2(
            _hops1(poolWethB, address(tokenB)),
            3e18,
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB)),
            3e18
        );
        uint256 exactIn = router.quoteSplitExactOut(address(0), ethToB);
        vm.deal(address(caller), exactIn);
        uint256 spent = caller.callSwapSplitExactOut{ value: exactIn }(
            router, address(0), ethToB, exactIn, recipient, FAR
        );
        assertEq(spent, exactIn);
        assertEq(tokenB.balanceOf(recipient), 6e18);
        _assertRouterClean();

        uint256 nextIn = router.quoteSplitExactOut(address(0), ethToB);
        vm.deal(address(caller), nextIn + 1 ether);
        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        caller.callSwapSplitExactOut{ value: nextIn + 1 ether }(
            router, address(0), ethToB, nextIn + 1 ether, recipient, FAR
        );
    }

    // 27b. Split-route reentrancy via ETH receive() on _unwrapTo and _refund is blocked.
    function test_swapSplitReentrancyOnEthCallbacks() public {
        IndexPool poolWethB =
            _createPairPool(address(weth), address(tokenB), 1000, address(0), 0);
        EthReenterer attacker = new EthReenterer();
        IndexRouter.Route[] memory dummy = _routes2(
            _hops1(poolWethB, address(tokenB)),
            1 ether,
            _hops1(poolWethA, address(tokenB)),
            1 ether
        );
        bytes memory reenterIn = abi.encodeCall(
            IndexRouter.swapSplitExactIn, (address(tokenA), dummy, 0, recipient, FAR)
        );
        bytes memory reenterOut = abi.encodeCall(
            IndexRouter.swapSplitExactOut, (address(tokenA), dummy, 2e18, recipient, FAR)
        );

        // Recipient callback on swapSplitExactIn _unwrapTo
        IndexRouter.Route[] memory bToEth = _routes2(
            _hops1(poolWethB, address(0)),
            2e18,
            _hops2(poolAB, address(tokenA), poolWethA, address(0)),
            2e18
        );
        attacker.arm(address(router), reenterIn);
        vm.prank(trader);
        router.swapSplitExactIn(address(tokenB), bToEth, 0, address(attacker), FAR);
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Recipient callback on swapSplitExactOut _unwrapTo
        attacker.arm(address(router), reenterOut);
        vm.prank(trader);
        router.swapSplitExactOut(address(tokenB), bToEth, 10e18, address(attacker), FAR);
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );

        // Caller callback on swapSplitExactOut ETH _refund
        IndexRouter.Route[] memory ethToB = _routes2(
            _hops1(poolWethB, address(tokenB)),
            1e18,
            _hops2(poolWethA, address(tokenA), poolAB, address(tokenB)),
            1e18
        );
        uint256 quoteIn = router.quoteSplitExactOut(address(0), ethToB);
        uint256 maxEth = quoteIn + 1 ether;
        attacker.arm(address(router), reenterIn);
        vm.deal(address(attacker), maxEth);
        attacker.callSwapSplitExactOut{ value: maxEth }(
            router, address(0), ethToB, maxEth, recipient, FAR
        );
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector)
        );
    }

    // 28a. MAX_ROUTES == 4 parallel routes succeed on both swapSplitExactIn and swapSplitExactOut.
    function test_swapSplitMaxRoutesSucceeds() public {
        IndexPool poolAB2 =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        IndexPool poolAB3 =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        IndexPool poolAB4 =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);

        IndexRouter.Route[] memory routes = new IndexRouter.Route[](4);
        routes[0] = IndexRouter.Route(_hops1(poolAB, address(tokenB)), 2e18);
        routes[1] = IndexRouter.Route(_hops1(poolAB2, address(tokenB)), 2e18);
        routes[2] = IndexRouter.Route(_hops1(poolAB3, address(tokenB)), 2e18);
        routes[3] = IndexRouter.Route(_hops1(poolAB4, address(tokenB)), 2e18);

        uint256 quoteOut = router.quoteSplitExactIn(address(tokenA), routes);
        vm.prank(trader);
        uint256 out = router.swapSplitExactIn(address(tokenA), routes, quoteOut, recipient, FAR);
        assertEq(out, quoteOut);
        assertEq(tokenB.balanceOf(recipient), quoteOut);

        uint256 quoteIn = router.quoteSplitExactOut(address(tokenA), routes);
        uint256 traderBefore = tokenA.balanceOf(trader);
        vm.prank(trader);
        uint256 spent =
            router.swapSplitExactOut(address(tokenA), routes, quoteIn + 2e18, recipient, FAR);
        assertEq(spent, quoteIn);
        assertEq(tokenA.balanceOf(trader), traderBefore - quoteIn);
        assertEq(tokenB.balanceOf(recipient), quoteOut + 8e18);
        assertEq(tokenA.allowance(address(router), address(poolAB2)), 0);
        assertEq(tokenA.allowance(address(router), address(poolAB3)), 0);
        assertEq(tokenA.allowance(address(router), address(poolAB4)), 0);
        _assertRouterClean();
    }

    // 28b. Split validation boundaries: duplicate pool inside a single leg, empty / >MAX_HOPS
    // leg hops, intermediate address(0) inside a leg, and maxIn == 0 on swapSplitExactOut.
    function test_splitValidationBoundaryReverts() public {
        // Duplicate pool within a single leg
        IndexRouter.Route[] memory dupInLeg = new IndexRouter.Route[](1);
        dupInLeg[0] =
            IndexRouter.Route(_hops2(poolAB, address(tokenB), poolAB, address(tokenA)), 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), dupInLeg, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactOut(address(tokenA), dupInLeg, 5e18, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactIn(address(tokenA), dupInLeg);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactOut(address(tokenA), dupInLeg);

        // Empty hops inside a leg
        IndexRouter.Route[] memory emptyHops = new IndexRouter.Route[](1);
        emptyHops[0] = IndexRouter.Route(new IndexRouter.Hop[](0), 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), emptyHops, 0, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.quoteSplitExactOut(address(tokenA), emptyHops);

        // hops.length > MAX_HOPS inside a leg
        IndexRouter.Hop[] memory longHops = new IndexRouter.Hop[](5);
        for (uint256 index; index < 5; index++) {
            longHops[index] = IndexRouter.Hop(address(poolAB), address(tokenB));
        }
        IndexRouter.Route[] memory tooLongLeg = new IndexRouter.Route[](1);
        tooLongLeg[0] = IndexRouter.Route(longHops, 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactIn(address(tokenA), tooLongLeg, 0, recipient, FAR);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidPath.selector);
        router.swapSplitExactOut(address(tokenA), tooLongLeg, 10e18, recipient, FAR);

        // Intermediate address(0) tokenOut inside a leg
        IndexRouter.Route[] memory badMid = new IndexRouter.Route[](1);
        badMid[0] =
            IndexRouter.Route(_hops2(poolWethA, address(0), poolAB, address(tokenB)), 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.swapSplitExactIn(address(tokenA), badMid, 0, recipient, FAR);
        vm.expectRevert(IndexRouter.InvalidToken.selector);
        router.quoteSplitExactOut(address(tokenA), badMid);

        // maxIn == 0 on swapSplitExactOut (ERC-20 and ETH)
        IndexRouter.Route[] memory valid = new IndexRouter.Route[](1);
        valid[0] = IndexRouter.Route(_hops1(poolAB, address(tokenB)), 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapSplitExactOut(address(tokenA), valid, 0, recipient, FAR);

        IndexRouter.Route[] memory validEth = new IndexRouter.Route[](1);
        validEth[0] = IndexRouter.Route(_hops1(poolWethA, address(tokenA)), 1e18);
        vm.prank(trader);
        vm.expectRevert(IndexRouter.Slippage.selector);
        router.swapSplitExactOut{ value: 0 }(address(0), validEth, 0, recipient, FAR);
    }
}
