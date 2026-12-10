// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { WETH } from "solady/tokens/WETH.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { console } from "forge-std/console.sol";
import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsRouter } from "../src/index/periphery/IndexPoolsRouter.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken, RuleProbe } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Malicious ETH receiver / caller that attempts to reenter `IndexPoolsRouter`.
contract PoolsRouterReenterer {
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

    function callSwap(
        IndexPoolsRouter router,
        IndexPools.Step[] calldata steps,
        address tokenIn,
        uint256 maxIn,
        address tokenOut,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256, uint256) {
        return router.swap{ value: msg.value }(
            steps, tokenIn, maxIn, tokenOut, minOut, recipient, deadline
        );
    }

    receive() external payable {
        if (reentered) return;
        if (target == address(0)) return;
        reentered = true;
        (reenterOk, reenterResult) = target.call(payload);
    }
}

/// @notice Caller without `receive()` or `fallback()`, ensuring zero-wei refunds are skipped.
contract PoolsRouterNoReceive {
    function callSwap(
        IndexPoolsRouter router,
        IndexPools.Step[] calldata steps,
        address tokenIn,
        uint256 maxIn,
        address tokenOut,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256, uint256) {
        return router.swap{ value: msg.value }(
            steps, tokenIn, maxIn, tokenOut, minOut, recipient, deadline
        );
    }
}

/// @notice Minimal hook recording the `sender` seen by `beforeSwap` and `afterSwap`.
contract SenderSpyHook is IIndexPoolsHook {
    address public beforeSender;
    address public afterSender;
    uint256 public beforeCount;
    uint256 public afterCount;

    function beforeSwap(uint256, address sender, address, address) external {
        beforeSender = sender;
        beforeCount++;
    }

    function afterSwap(uint256, address sender, address, address, uint256, uint256) external {
        afterSender = sender;
        afterCount++;
    }
}

/// @notice Minimal hook pulling `amount` of `token` from `victim` in `afterSwap` so a
/// recipient's `tokenOut` balance can fall during a swap and exercise Rule 6's fall guard.
contract PullOutHook is IIndexPoolsHook {
    address public token;
    address public victim;
    uint256 public amount;

    function configure(address token_, address victim_, uint256 amount_) external {
        token = token_;
        victim = victim_;
        amount = amount_;
    }

    function beforeSwap(uint256, address, address, address) external { }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        if (amount == 0) return;
        SafeTransferLib.safeTransferFrom(token, victim, address(this), amount);
    }
}

/// @notice Shared fixture for `IndexPoolsRouter` tests using `IndexPoolsWorld`.
abstract contract IndexPoolsRouterBase is IndexPoolsWorld {
    WETH internal weth;
    IndexPoolsRouter internal router;

    IndexToken internal tokenA;
    IndexToken internal tokenB;
    IndexToken internal tokenC;
    IndexToken internal tokenD;

    uint256 internal idWethA;
    uint256 internal idAB;
    uint256 internal idBC;
    uint256 internal idCD;
    uint256 internal idAB2;
    uint256 internal idBWeth;

    address internal trader = makeAddr("trader");
    address internal recipient = makeAddr("recipient");

    address[] internal trackedTokens;
    uint256[] internal baselineBalances;
    uint256 internal baselineEth;

    function setUp() public virtual override {
        super.setUp();
        weth = new WETH();
        router = new IndexPoolsRouter(IndexPools(address(pools)), address(weth));

        tokenA = new IndexToken(18);
        tokenB = new IndexToken(18);
        tokenC = new IndexToken(6);
        tokenD = new IndexToken(18);

        idWethA = _createPairPool(address(weth), address(tokenA), 1000, address(0), 0);
        idAB = _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        idBC = _createPairPool(address(tokenB), address(tokenC), 1000, address(0), 0);
        idCD = _createPairPool(address(tokenC), address(tokenD), 1000, address(0), 0);
        idAB2 = _createPairPool(address(tokenA), address(tokenB), 1000, address(0), 0);
        idBWeth = _createPairPool(address(tokenB), address(weth), 1000, address(0), 0);

        trackedTokens.push(address(weth));
        trackedTokens.push(address(tokenA));
        trackedTokens.push(address(tokenB));
        trackedTokens.push(address(tokenC));
        trackedTokens.push(address(tokenD));

        _fundTrader();
        _snapshotBaseline();
    }

    function _fundTrader() internal {
        tokenA.mint(trader, 500e18);
        tokenB.mint(trader, 500e18);
        tokenC.mint(trader, 500e6);
        tokenD.mint(trader, 500e18);
        vm.deal(trader, 200 ether);
        vm.startPrank(trader);
        weth.deposit{ value: 50 ether }();
        weth.approve(address(router), type(uint256).max);
        tokenA.approve(address(router), type(uint256).max);
        tokenB.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        tokenD.approve(address(router), type(uint256).max);
        tokenA.approve(address(pools), type(uint256).max);
        tokenB.approve(address(pools), type(uint256).max);
        vm.stopPrank();
    }

    function _createPairPool(
        address first,
        address second,
        uint256 units,
        address hook,
        uint32 hookGas
    ) internal returns (uint256 id) {
        address[] memory list = _pairSorted(first, second);
        id = _create(list, _equal(2), FEE, hook, hookGas);
        uint256[] memory amounts = new uint256[](2);
        for (uint256 i; i < 2; i++) {
            uint256 raw = units * 10 ** ERC20(list[i]).decimals();
            amounts[i] = raw;
            _mintOrWrap(list[i], address(this), raw);
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        pools.start(id, amounts, 1e24, FAR);
    }

    function _createSharePool(address share, address other, uint256 shareAmt, uint256 otherAmt)
        internal
        returns (uint256 id)
    {
        address[] memory list = _pairSorted(share, other);
        id = _create(list, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        for (uint256 i; i < 2; i++) {
            if (list[i] == share) {
                amounts[i] = shareAmt;
            } else {
                amounts[i] = otherAmt;
                _mintOrWrap(other, address(this), otherAmt);
            }
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        pools.start(id, amounts, 1e24, FAR);
    }

    function _createPairPoolWithUnits(
        address first,
        uint256 firstUnits,
        address second,
        uint256 secondUnits,
        address hook,
        uint32 hookGas
    ) internal returns (uint256 id) {
        address[] memory list = _pairSorted(first, second);
        id = _create(list, _equal(2), FEE, hook, hookGas);
        uint256[] memory amounts = new uint256[](2);
        for (uint256 i; i < 2; i++) {
            uint256 units = list[i] == first ? firstUnits : secondUnits;
            uint256 raw = units * 10 ** ERC20(list[i]).decimals();
            amounts[i] = raw;
            _mintOrWrap(list[i], address(this), raw);
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        pools.start(id, amounts, 1e24, FAR);
    }

    function _pairSorted(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        if (a < b) {
            list[0] = a;
            list[1] = b;
        } else {
            list[0] = b;
            list[1] = a;
        }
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

    function _step(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn,
        uint256 limit
    ) internal pure returns (IndexPools.Step memory) {
        return IndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amount,
            exactIn: exactIn,
            limit: limit
        });
    }

    function _steps1(IndexPools.Step memory s0)
        internal
        pure
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](1);
        steps[0] = s0;
    }

    function _steps2(IndexPools.Step memory s0, IndexPools.Step memory s1)
        internal
        pure
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](2);
        steps[0] = s0;
        steps[1] = s1;
    }

    function _steps3(
        IndexPools.Step memory s0,
        IndexPools.Step memory s1,
        IndexPools.Step memory s2
    ) internal pure returns (IndexPools.Step[] memory steps) {
        steps = new IndexPools.Step[](3);
        steps[0] = s0;
        steps[1] = s1;
        steps[2] = s2;
    }

    function _snapshotBaseline() internal {
        baselineEth = address(router).balance;
        delete baselineBalances;
        for (uint256 i; i < trackedTokens.length; i++) {
            baselineBalances.push(ERC20(trackedTokens[i]).balanceOf(address(router)));
        }
    }

    /// Asserts R1 (router balances unchanged) and R3 (zero allowance to `pools`).
    function _assertR1R3() internal view {
        assertEq(address(router).balance, baselineEth, "R1 router eth");
        for (uint256 i; i < trackedTokens.length; i++) {
            address token = trackedTokens[i];
            assertEq(
                ERC20(token).balanceOf(address(router)), baselineBalances[i], "R1 router bal"
            );
            assertEq(ERC20(token).allowance(address(router), address(pools)), 0, "R3 allowance");
        }
    }

    function _isAmsterdam() internal returns (bool) {
        RuleProbe probe = new RuleProbe();
        uint256 before = gasleft();
        probe.write();
        return before - gasleft() > 100_000;
    }
}

contract IndexPoolsRouterTest is IndexPoolsRouterBase {
    // 1. Single-step exact-in and exact-out with refund.
    function test_singleStepExactInAndExactOutWithRefund() public {
        IndexPools.Step[] memory exactInSteps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 10e18, true, 0));
        (uint256[] memory qIn, uint256[] memory qOut) = router.quote(exactInSteps);
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(tokenA), address(tokenB), qIn[0], qOut[0]
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            exactInSteps, address(tokenA), 10e18, address(tokenB), qOut[0], recipient, FAR
        );

        assertEq(spent, 10e18);
        assertEq(received, qOut[0]);
        assertEq(tokenA.balanceOf(trader), traderBefore - 10e18);
        assertEq(tokenB.balanceOf(recipient), qOut[0]);
        _assertR1R3();

        IndexPools.Step[] memory exactOutSteps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 5e18, false, FAR));
        (uint256[] memory qoIn, uint256[] memory qoOut) = router.quote(exactOutSteps);
        uint256 maxIn = qoIn[0] + 4e18;
        traderBefore = tokenA.balanceOf(trader);
        uint256 recipBefore = tokenB.balanceOf(recipient);

        vm.prank(trader);
        (spent, received) = router.swap(
            exactOutSteps, address(tokenA), maxIn, address(tokenB), 5e18, recipient, FAR
        );

        assertEq(spent, qoIn[0]);
        assertEq(received, qoOut[0]);
        assertEq(received, 5e18);
        assertEq(tokenA.balanceOf(trader), traderBefore - qoIn[0]);
        assertEq(tokenB.balanceOf(recipient) - recipBefore, 5e18);
        _assertR1R3();
    }

    // 2. 3-step chained route across three pools (A -> B -> C -> D).
    function test_threeStepChainedRoute() public {
        uint256 chain = pools.CHAIN();
        IndexPools.Step[] memory steps = _steps3(
            _step(idAB, address(tokenA), address(tokenB), 10e18, true, 0),
            _step(idBC, address(tokenB), address(tokenC), chain, true, 0),
            _step(idCD, address(tokenC), address(tokenD), chain, true, 0)
        );
        (uint256[] memory qIn, uint256[] memory qOut) = router.quote(steps);
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), 10e18, address(tokenD), qOut[2], recipient, FAR
        );

        assertEq(spent, qIn[0]);
        assertEq(received, qOut[2]);
        assertEq(tokenA.balanceOf(trader), traderBefore - 10e18);
        assertEq(tokenD.balanceOf(recipient), qOut[2]);
        _assertR1R3();
    }

    // 3. Split across two pools (idAB and idAB2).
    function test_splitAcrossTwoPools() public {
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 6e18, true, 0),
            _step(idAB2, address(tokenA), address(tokenB), 4e18, true, 0)
        );
        (uint256[] memory qIn, uint256[] memory qOut) = router.quote(steps);
        uint256 expectedOut = qOut[0] + qOut[1];
        uint256 traderBefore = tokenA.balanceOf(trader);

        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), 12e18, address(tokenB), expectedOut, recipient, FAR
        );

        assertEq(spent, qIn[0] + qIn[1]);
        assertEq(spent, 10e18);
        assertEq(received, expectedOut);
        assertEq(tokenA.balanceOf(trader), traderBefore - 10e18);
        assertEq(tokenB.balanceOf(recipient), expectedOut);
        _assertR1R3();
    }

    // 4. Exact-out two-hop with surplus intermediate: ERC-20 out & ETH out.
    function test_surplusIntermediateErc20OutAndEthOut() public {
        // ERC-20 out: step 0 buys 15 B, step 1 exact-out buys 5 C (needs < 15 B).
        IndexPools.Step[] memory ercSteps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 15e18, false, FAR),
            _step(idBC, address(tokenB), address(tokenC), 5e6, false, FAR)
        );
        (uint256[] memory qIn, uint256[] memory qOut) = router.quote(ercSteps);
        uint256 expectedSurplus = qOut[0] - qIn[1];
        assertGt(expectedSurplus, 0);

        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            ercSteps, address(tokenA), qIn[0] + 5e18, address(tokenC), 5e6, recipient, FAR
        );

        assertEq(spent, qIn[0]);
        assertEq(received, 5e6);
        assertEq(tokenC.balanceOf(recipient), 5e6);
        assertEq(tokenB.balanceOf(recipient), expectedSurplus);
        _assertR1R3();

        // ETH out: step 0 buys 15 B, step 1 exact-out buys 5 WETH (needs < 15 B).
        IndexPools.Step[] memory ethSteps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 15e18, false, FAR),
            _step(idBWeth, address(tokenB), address(weth), 5 ether, false, FAR)
        );
        (qIn, qOut) = router.quote(ethSteps);
        uint256 ethSurplus = qOut[0] - qIn[1];
        assertGt(ethSurplus, 0);
        uint256 recipBBefore = tokenB.balanceOf(recipient);
        uint256 recipEthBefore = recipient.balance;

        vm.prank(trader);
        (spent, received) = router.swap(
            ethSteps, address(tokenA), qIn[0] + 5e18, address(0), 5 ether, recipient, FAR
        );

        assertEq(spent, qIn[0]);
        assertEq(received, 5 ether);
        assertEq(recipient.balance - recipEthBefore, 5 ether);
        assertEq(tokenB.balanceOf(recipient) - recipBBefore, ethSurplus);
        _assertR1R3();
    }

    // 5. ETH in, ETH out, ETH in with refund, and NoReceiveCaller when exact maxIn.
    function test_ethInEthOutAndEthRefund() public {
        // ETH in -> ERC-20 out (exact-in)
        IndexPools.Step[] memory ethInSteps =
            _steps1(_step(idWethA, address(weth), address(tokenA), 2 ether, true, 0));
        (, uint256[] memory qOut) = router.quote(ethInSteps);
        uint256 traderEthBefore = trader.balance;

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(0), address(tokenA), 2 ether, qOut[0]
        );
        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap{ value: 2 ether }(
            ethInSteps, address(0), 2 ether, address(tokenA), qOut[0], recipient, FAR
        );

        assertEq(spent, 2 ether);
        assertEq(received, qOut[0]);
        assertEq(trader.balance, traderEthBefore - 2 ether);
        assertEq(tokenA.balanceOf(recipient), qOut[0]);
        _assertR1R3();

        // ERC-20 in -> ETH out
        IndexPools.Step[] memory ethOutSteps =
            _steps1(_step(idWethA, address(tokenA), address(weth), 5e18, true, 0));
        (, qOut) = router.quote(ethOutSteps);
        uint256 recipEthBefore = recipient.balance;

        vm.expectEmit(true, true, true, true, address(router));
        emit IndexPoolsRouter.Swapped(
            trader, recipient, address(tokenA), address(0), 5e18, qOut[0]
        );
        vm.prank(trader);
        (spent, received) = router.swap(
            ethOutSteps, address(tokenA), 5e18, address(0), qOut[0], recipient, FAR
        );

        assertEq(spent, 5e18);
        assertEq(received, qOut[0]);
        assertEq(recipient.balance - recipEthBefore, qOut[0]);
        _assertR1R3();

        // ETH in with refund (exact-out)
        IndexPools.Step[] memory refundSteps =
            _steps1(_step(idWethA, address(weth), address(tokenA), 3e18, false, FAR));
        (uint256[] memory qIn,) = router.quote(refundSteps);
        uint256 maxEth = qIn[0] + 1 ether;
        traderEthBefore = trader.balance;

        vm.prank(trader);
        (spent, received) = router.swap{ value: maxEth }(
            refundSteps, address(0), maxEth, address(tokenA), 3e18, recipient, FAR
        );

        assertEq(spent, qIn[0]);
        assertEq(received, 3e18);
        assertEq(trader.balance, traderEthBefore - qIn[0]);
        _assertR1R3();
    }

    // 5b. ETH exact-in from caller without receive() succeeds (no zero-wei refund).
    function test_ethExactInNoReceiveCaller() public {
        PoolsRouterNoReceive caller = new PoolsRouterNoReceive();
        IndexPools.Step[] memory steps =
            _steps1(_step(idWethA, address(weth), address(tokenA), 1 ether, true, 0));
        vm.deal(address(caller), 1 ether);
        (uint256 spent, uint256 received) = caller.callSwap{ value: 1 ether }(
            router, steps, address(0), 1 ether, address(tokenA), 0, recipient, FAR
        );
        assertEq(spent, 1 ether);
        assertGt(received, 0);
        _assertR1R3();
    }

    // 6a. Constructor, receive, and recipient reverts.
    function test_revertsConstructorReceiveAndRecipient() public {
        vm.expectRevert(IndexPoolsRouter.ZeroAddress.selector);
        new IndexPoolsRouter(IndexPools(address(0)), address(weth));
        vm.expectRevert(IndexPoolsRouter.ZeroAddress.selector);
        new IndexPoolsRouter(IndexPools(address(pools)), address(0));

        vm.prank(trader);
        (bool ok, bytes memory data) = address(router).call{ value: 1 ether }("");
        assertFalse(ok);
        assertEq(data, abi.encodeWithSelector(IndexPoolsRouter.NotWeth.selector));

        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        address[4] memory badRecipients =
            [address(0), address(router), address(weth), address(pools)];
        for (uint256 i; i < badRecipients.length; i++) {
            vm.prank(trader);
            vm.expectRevert(IndexPoolsRouter.InvalidRecipient.selector);
            router.swap(steps, address(tokenA), 1e18, address(tokenB), 0, badRecipients[i], FAR);
        }
        _assertR1R3();
    }

    // 6b. Token, amount, msg.value, slippage, and fee-on-transfer reverts.
    function test_revertsTokenAmountValueSlippageAndFot() public {
        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));

        // InvalidToken: same ERC-20, ETH == ETH, ETH == WETH, WETH == ETH
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidToken.selector);
        router.swap(steps, address(tokenA), 1e18, address(tokenA), 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidToken.selector);
        router.swap{ value: 1 ether }(steps, address(0), 1 ether, address(0), 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidToken.selector);
        router.swap{ value: 1 ether }(
            steps, address(0), 1 ether, address(weth), 0, recipient, FAR
        );

        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidToken.selector);
        router.swap(steps, address(weth), 1 ether, address(0), 0, recipient, FAR);

        // ZeroAmount
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.ZeroAmount.selector);
        router.swap(steps, address(tokenA), 0, address(tokenB), 0, recipient, FAR);

        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.ZeroAmount.selector);
        router.swap(steps, address(0), 0, address(tokenA), 0, recipient, FAR);

        // InvalidValue (ETH in) and UnexpectedValue (ERC-20 in)
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.InvalidValue.selector);
        router.swap{ value: 1 ether }(
            steps, address(0), 2 ether, address(tokenA), 0, recipient, FAR
        );

        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.UnexpectedValue.selector);
        router.swap{ value: 1 wei }(
            steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR
        );

        // Slippage (ERC-20 out and ETH out)
        (, uint256[] memory qOut) = router.quote(steps);
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        router.swap(steps, address(tokenA), 1e18, address(tokenB), qOut[0] + 1, recipient, FAR);

        IndexPools.Step[] memory ethSteps =
            _steps1(_step(idWethA, address(tokenA), address(weth), 1e18, true, 0));
        (, qOut) = router.quote(ethSteps);
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        router.swap(ethSteps, address(tokenA), 1e18, address(0), qOut[0] + 1, recipient, FAR);

        // TransferMismatch (fee-on-transfer input)
        tokenA.setFee(100);
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.TransferMismatch.selector);
        router.swap(steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);
        tokenA.setFee(0);
        _assertR1R3();
    }

    // 7a. Share as output and share as intermediate (ERC-20 out via CHAIN).
    function test_shareAsOutputAndIntermediate() public {
        address shareAB = pools.pool(idAB).share;
        trackedTokens.push(shareAB);
        baselineBalances.push(0);

        uint256 idOuterC = _createSharePool(shareAB, address(tokenC), 1e22, 1000e6);
        uint256 idOuterWeth = _createSharePool(shareAB, address(weth), 1e22, 1000 ether);

        IndexPools.Step[] memory outSteps =
            _steps1(_step(idOuterC, address(tokenC), shareAB, 5e6, true, 0));
        (, uint256[] memory qOut) = router.quote(outSteps);
        vm.prank(trader);
        (uint256 spent, uint256 received) =
            router.swap(outSteps, address(tokenC), 5e6, shareAB, qOut[0], recipient, FAR);
        assertEq(spent, 5e6);
        assertEq(received, qOut[0]);
        assertEq(IndexShare(shareAB).balanceOf(recipient), qOut[0]);
        _assertR1R3();

        IndexPools.Step[] memory midSteps = _steps2(
            _step(idOuterC, address(tokenC), shareAB, 5e6, true, 0),
            _step(idOuterWeth, shareAB, address(weth), pools.CHAIN(), true, 0)
        );
        (, qOut) = router.quote(midSteps);
        vm.prank(trader);
        (, received) = router.swap(
            midSteps, address(tokenC), 5e6, address(weth), qOut[1], recipient, FAR
        );
        assertEq(received, qOut[1]);
        assertEq(weth.balanceOf(recipient), qOut[1]);
        _assertR1R3();
    }

    // 7b & 8. Share as surplus intermediate with ETH out, and share as input refused.
    function test_shareSurplusIntermediateEthOutAndInputRefused() public {
        address shareAB = pools.pool(idAB).share;
        trackedTokens.push(shareAB);
        baselineBalances.push(0);

        uint256 idOuterC = _createSharePool(shareAB, address(tokenC), 1e22, 1000e6);
        uint256 idOuterWeth = _createSharePool(shareAB, address(weth), 1e22, 1000 ether);

        IndexPools.Step[] memory ethMidSteps = _steps2(
            _step(idOuterC, address(tokenC), shareAB, 2e20, false, FAR),
            _step(idOuterWeth, shareAB, address(weth), 1 ether, false, FAR)
        );
        (uint256[] memory qIn, uint256[] memory qMidOut) = router.quote(ethMidSteps);
        uint256 shareSurplus = qMidOut[0] - qIn[1];
        assertGt(shareSurplus, 0);
        uint256 recipEthBefore = recipient.balance;

        vm.prank(trader);
        (uint256 spent, uint256 received) = router.swap(
            ethMidSteps, address(tokenC), qIn[0] + 10e6, address(0), 1 ether, recipient, FAR
        );
        assertEq(spent, qIn[0]);
        assertEq(received, 1 ether);
        assertEq(recipient.balance - recipEthBefore, 1 ether);
        assertEq(IndexShare(shareAB).balanceOf(recipient), shareSurplus);
        _assertR1R3();

        IndexShare(shareAB).transfer(trader, 1e20);
        vm.startPrank(trader);
        IndexShare(shareAB).approve(address(router), type(uint256).max);
        IndexPools.Step[] memory inSteps =
            _steps1(_step(idOuterC, shareAB, address(tokenC), 1e19, true, 0));
        vm.expectRevert(IndexPoolsRouter.ShareInput.selector);
        router.swap(inSteps, shareAB, 1e19, address(tokenC), 0, recipient, FAR);
        vm.stopPrank();
        _assertR1R3();
    }

    // 9. A route needing a second input token reverts inside the singleton.
    function test_secondInputTokenReverts() public {
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0),
            _step(idCD, address(tokenC), address(tokenD), 1e6, true, 0)
        );
        vm.prank(trader);
        vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
        router.swap(steps, address(tokenA), 5e18, address(tokenD), 0, recipient, FAR);
        _assertR1R3();
    }

    // 10. `quote` reverts on invalid path, bad CHAIN, and repeated pool; matches execution.
    function test_quoteRevertsAndMatchesExecution() public {
        IndexPools.Step[] memory empty = new IndexPools.Step[](0);
        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(empty);

        uint256 tooManyLen = pools.MAX_STEPS() + 1;
        IndexPools.Step[] memory tooMany = new IndexPools.Step[](tooManyLen);
        for (uint256 i; i < tooManyLen; i++) {
            tooMany[i] = _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0);
        }
        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(tooMany);

        // Repeated pool
        IndexPools.Step[] memory repeated = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0),
            _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0)
        );
        vm.expectRevert(IndexPoolsRouter.RepeatedPool.selector);
        router.quote(repeated);

        // Invalid CHAIN at step 0, exactOut CHAIN, and mismatched CHAIN tokenIn
        uint256 chain = pools.CHAIN();
        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(_steps1(_step(idAB, address(tokenA), address(tokenB), chain, true, 0)));

        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(
            _steps2(
                _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0),
                _step(idBC, address(tokenB), address(tokenC), chain, false, FAR)
            )
        );

        vm.expectRevert(IndexPoolsRouter.InvalidPath.selector);
        router.quote(
            _steps2(
                _step(idAB, address(tokenA), address(tokenB), 1e18, true, 0),
                _step(idCD, address(tokenC), address(tokenD), chain, true, 0)
            )
        );
        _assertR1R3();
    }

    // 11. Reentering recipient (ETH out) and caller (ETH-in refund) cannot re-enter.
    function test_reentrancyBlockedOnEthOutAndRefund() public {
        PoolsRouterReenterer attacker = new PoolsRouterReenterer();
        IndexPools.Step[] memory inner =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        bytes memory reenterCall = abi.encodeCall(
            IndexPoolsRouter.swap,
            (inner, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR)
        );

        // Recipient callback on ETH out
        attacker.arm(address(router), reenterCall);
        IndexPools.Step[] memory ethOutSteps =
            _steps1(_step(idWethA, address(tokenA), address(weth), 5e18, true, 0));
        vm.prank(trader);
        router.swap(ethOutSteps, address(tokenA), 5e18, address(0), 0, address(attacker), FAR);
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuardTransient.Reentrancy.selector)
        );
        _assertR1R3();

        // Caller callback on ETH-in refund
        IndexPools.Step[] memory ethInSteps =
            _steps1(_step(idWethA, address(weth), address(tokenA), 2e18, false, FAR));
        (uint256[] memory qIn,) = router.quote(ethInSteps);
        uint256 maxEth = qIn[0] + 1 ether;
        attacker.arm(address(router), reenterCall);
        vm.deal(address(attacker), maxEth);
        attacker.callSwap{ value: maxEth }(
            router, ethInSteps, address(0), maxEth, address(tokenA), 2e18, recipient, FAR
        );
        assertTrue(attacker.reentered());
        assertFalse(attacker.reenterOk());
        assertEq(
            attacker.reenterResult(),
            abi.encodeWithSelector(ReentrancyGuardTransient.Reentrancy.selector)
        );
        _assertR1R3();
    }

    // 12. Hooks see the router as `sender` (Rule 11).
    function test_hookSeesRouterAsSender() public {
        SenderSpyHook hook = new SenderSpyHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        IndexPools.Step[] memory steps =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), 2e18, true, 0));

        vm.prank(trader);
        router.swap(steps, address(tokenA), 2e18, address(tokenB), 0, recipient, FAR);

        assertEq(hook.beforeCount(), 1);
        assertEq(hook.afterCount(), 1);
        assertEq(hook.beforeSender(), address(router));
        assertEq(hook.afterSender(), address(router));
        _assertR1R3();
    }

    // 12b. A fall in recipient's `tokenOut` balance reverts `Slippage` even when `minOut == 0`.
    function test_recipientBalanceFallRevertsSlippage() public {
        PullOutHook hook = new PullOutHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        tokenB.mint(recipient, 10e18);
        vm.prank(recipient);
        tokenB.approve(address(hook), type(uint256).max);
        hook.configure(address(tokenB), recipient, 5e18);

        IndexPools.Step[] memory steps =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), 1e18, true, 0));
        vm.prank(trader);
        vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        router.swap(steps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR);
        _assertR1R3();
    }

    // 13. Pre-existing dust on router stays unchanged (strict R1).
    function test_preExistingDustPreservedR1() public {
        tokenA.mint(address(router), 123);
        tokenB.mint(address(router), 456);
        _mintOrWrap(address(weth), address(router), 789);
        _snapshotBaseline();

        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), 10e18, false, FAR),
            _step(idBWeth, address(tokenB), address(weth), 2 ether, false, FAR)
        );
        (uint256[] memory qIn,) = router.quote(steps);

        vm.prank(trader);
        router.swap(steps, address(tokenA), qIn[0] + 3e18, address(0), 2 ether, recipient, FAR);
        _assertR1R3();
    }

    // 14. Fuzz over amounts, route shapes, minOut around quote, and router dust (R1-R3).
    function testFuzz_invariantsR1R2R3(
        uint256 rawAmount,
        uint8 rawShape,
        uint256 rawExtra,
        int128 rawMinOutDelta,
        uint64 rawDust
    ) public {
        uint256 shape = rawShape % 8;
        uint256 amount = bound(rawAmount, 1e15, 30e18);
        uint256 extra = bound(rawExtra, 0, 10e18);
        uint256 dust = uint256(rawDust) % 1e15;

        address shareAB = pools.pool(idAB).share;
        if (shape == 6) {
            trackedTokens.push(shareAB);
            baselineBalances.push(0);
        }
        _seedRouterDust(dust, shape == 6 ? shareAB : address(0));

        if (shape == 0) {
            _fuzzSingleExactIn(amount, rawMinOutDelta);
        } else if (shape == 1) {
            _fuzzSingleExactOut(amount, extra, rawMinOutDelta);
        } else if (shape == 2) {
            _fuzzTwoHopChain(amount, rawMinOutDelta);
        } else if (shape == 3) {
            _fuzzSplit(amount, extra, rawMinOutDelta);
        } else if (shape == 4) {
            _fuzzEthInRefund(amount, extra, rawMinOutDelta);
        } else if (shape == 5) {
            _fuzzEthOutSurplus(amount, extra, rawMinOutDelta);
        } else if (shape == 6) {
            _fuzzShareIntermediate(amount, extra, rawMinOutDelta, shareAB);
        } else {
            _fuzzErc20OutSurplus(amount, extra, rawMinOutDelta);
        }
        _assertR1R3();
    }

    function _seedRouterDust(uint256 dust, address shareToken) internal {
        if (dust == 0) return;
        tokenA.mint(address(router), dust);
        tokenB.mint(address(router), dust);
        tokenC.mint(address(router), dust % 1e6 + 1);
        tokenD.mint(address(router), dust);
        _mintOrWrap(address(weth), address(router), dust);
        if (shareToken != address(0)) {
            IndexShare(shareToken).transfer(address(router), dust);
        }
        vm.deal(address(router), address(router).balance + dust);
        _snapshotBaseline();
    }

    function _fuzzMinOut(uint256 expected, int128 delta)
        internal
        pure
        returns (uint256 minOut, bool shouldRevert)
    {
        if (delta > 0) {
            uint256 over = uint256(int256(delta)) % 1e18 + 1;
            return (expected + over, true);
        }
        if (expected == 0) return (0, false);
        uint256 under = uint256(-int256(delta));
        return (expected - (under % (expected + 1)), false);
    }

    function _fuzzSingleExactIn(uint256 amount, int128 delta) internal {
        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), amount, true, 0));
        (, uint256[] memory qOut) = router.quote(steps);
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(qOut[0], delta);
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipBefore = tokenB.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), amount, address(tokenB), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, amount);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(tokenB.balanceOf(recipient) - recipBefore, minOut);
        assertEq(received, qOut[0]);
    }

    function _fuzzSingleExactOut(uint256 amount, uint256 extra, int128 delta) internal {
        IndexPools.Step[] memory steps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), amount, false, FAR));
        (uint256[] memory qIn,) = router.quote(steps);
        uint256 maxIn = qIn[0] + extra;
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(amount, delta);
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipBefore = tokenB.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), maxIn, address(tokenB), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, maxIn);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(tokenB.balanceOf(recipient) - recipBefore, minOut);
        assertEq(received, amount);
    }

    function _fuzzTwoHopChain(uint256 amount, int128 delta) internal {
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), amount, true, 0),
            _step(idBC, address(tokenB), address(tokenC), pools.CHAIN(), true, 0)
        );
        (, uint256[] memory qOut) = router.quote(steps);
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(qOut[1], delta);
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipBefore = tokenC.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), amount, address(tokenC), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, amount);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(tokenC.balanceOf(recipient) - recipBefore, minOut);
        assertEq(received, qOut[1]);
    }

    function _fuzzSplit(uint256 amount, uint256 extra, int128 delta) internal {
        uint256 leg0 = amount / 2;
        uint256 leg1 = amount - leg0;
        if (leg0 < 1e12) leg0 = 1e12;
        if (leg1 < 1e12) leg1 = 1e12;
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), leg0, true, 0),
            _step(idAB2, address(tokenA), address(tokenB), leg1, true, 0)
        );
        (, uint256[] memory qOut) = router.quote(steps);
        uint256 expected = qOut[0] + qOut[1];
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(expected, delta);
        uint256 maxIn = leg0 + leg1 + extra;
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipBefore = tokenB.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), maxIn, address(tokenB), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, maxIn);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(tokenB.balanceOf(recipient) - recipBefore, minOut);
        assertEq(received, expected);
    }

    function _fuzzEthInRefund(uint256 amount, uint256 extra, int128 delta) internal {
        IndexPools.Step[] memory steps =
            _steps1(_step(idWethA, address(weth), address(tokenA), amount, false, FAR));
        (uint256[] memory qIn,) = router.quote(steps);
        uint256 maxEth = qIn[0] + extra;
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(amount, delta);
        uint256 traderEthBefore = trader.balance;
        uint256 recipBefore = tokenA.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap{ value: maxEth }(
            steps, address(0), maxEth, address(tokenA), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, maxEth);
        assertEq(traderEthBefore - trader.balance, spent);
        assertGe(tokenA.balanceOf(recipient) - recipBefore, minOut);
        assertEq(received, amount);
    }

    function _fuzzEthOutSurplus(uint256 amount, uint256 extra, int128 delta) internal {
        uint256 ethTarget = bound(amount, 1e15, 10 ether);
        uint256 surplusB = bound(extra, 1e12, 2e18);
        (uint256 needB,) =
            pools.quoteSwap(idBWeth, address(tokenB), address(weth), ethTarget, false);
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), needB + surplusB, false, FAR),
            _step(idBWeth, address(tokenB), address(weth), ethTarget, false, FAR)
        );
        (uint256[] memory qIn,) = router.quote(steps);
        uint256 maxIn = qIn[0] + 1e18;
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(ethTarget, delta);
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipEthBefore = recipient.balance;

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) =
            router.swap(steps, address(tokenA), maxIn, address(0), minOut, recipient, FAR);
        if (shouldRevert) return;

        assertLe(spent, maxIn);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(recipient.balance - recipEthBefore, minOut);
        assertEq(received, ethTarget);
        assertEq(tokenB.balanceOf(recipient), surplusB);
    }

    function _fuzzShareIntermediate(
        uint256 amount,
        uint256 extra,
        int128 delta,
        address shareAB
    ) internal {
        uint256 idOuterC = _createSharePool(shareAB, address(tokenC), 1e22, 1000e6);
        uint256 idOuterWeth = _createSharePool(shareAB, address(weth), 1e22, 1000 ether);
        uint256 cAmount = bound(amount, 1e5, 30e6);
        IndexPools.Step[] memory steps = _steps2(
            _step(idOuterC, address(tokenC), shareAB, cAmount, true, 0),
            _step(idOuterWeth, shareAB, address(weth), pools.CHAIN(), true, 0)
        );
        (, uint256[] memory qOut) = router.quote(steps);
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(qOut[1], delta);
        bool ethOut = extra & 1 == 1;
        address tokenOut = ethOut ? address(0) : address(weth);
        uint256 traderBefore = tokenC.balanceOf(trader);
        uint256 recipBefore = ethOut ? recipient.balance : weth.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) =
            router.swap(steps, address(tokenC), cAmount, tokenOut, minOut, recipient, FAR);
        if (shouldRevert) return;

        assertLe(spent, cAmount);
        assertEq(traderBefore - tokenC.balanceOf(trader), spent);
        uint256 recipAfter = ethOut ? recipient.balance : weth.balanceOf(recipient);
        assertGe(recipAfter - recipBefore, minOut);
        assertEq(received, qOut[1]);
    }

    function _fuzzErc20OutSurplus(uint256 amount, uint256 extra, int128 delta) internal {
        uint256 cTarget = bound(amount, 1e5, 10e6);
        uint256 surplusB = bound(extra, 1e12, 2e18);
        (uint256 needB,) =
            pools.quoteSwap(idBC, address(tokenB), address(tokenC), cTarget, false);
        IndexPools.Step[] memory steps = _steps2(
            _step(idAB, address(tokenA), address(tokenB), needB + surplusB, false, FAR),
            _step(idBC, address(tokenB), address(tokenC), cTarget, false, FAR)
        );
        (uint256[] memory qIn,) = router.quote(steps);
        uint256 maxIn = qIn[0] + 1e18;
        (uint256 minOut, bool shouldRevert) = _fuzzMinOut(cTarget, delta);
        uint256 traderBefore = tokenA.balanceOf(trader);
        uint256 recipCBefore = tokenC.balanceOf(recipient);

        vm.prank(trader);
        if (shouldRevert) vm.expectRevert(IndexPoolsRouter.Slippage.selector);
        (uint256 spent, uint256 received) = router.swap(
            steps, address(tokenA), maxIn, address(tokenC), minOut, recipient, FAR
        );
        if (shouldRevert) return;

        assertLe(spent, maxIn);
        assertEq(traderBefore - tokenA.balanceOf(trader), spent);
        assertGe(tokenC.balanceOf(recipient) - recipCBefore, minOut);
        assertEq(received, cTarget);
        assertEq(tokenB.balanceOf(recipient), surplusB);
    }

    // 15. Gas comparison: single-step swap through router vs direct singleton swap.
    function test_gasSingleStepRouterVsDirect() public {
        string memory profile = _isAmsterdam() ? "amsterdam" : "cancun";
        // Warm pool outflow windows and recipient balances so both measure steady-state gas.
        _warmGasState();

        IndexPools.Step[] memory ercSteps =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0));
        IndexPools.Step[] memory ethInSteps =
            _steps1(_step(idWethA, address(weth), address(tokenA), 1 ether, true, 0));
        IndexPools.Step[] memory ethOutSteps =
            _steps1(_step(idWethA, address(tokenA), address(weth), 1e18, true, 0));

        uint256 directGas = _measureCall(
            address(pools), 0, abi.encodeCall(IndexPools.swap, (ercSteps, recipient, FAR))
        );
        uint256 routerErcGas = _measureCall(
            address(router),
            0,
            abi.encodeCall(
                IndexPoolsRouter.swap,
                (ercSteps, address(tokenA), 1e18, address(tokenB), 0, recipient, FAR)
            )
        );
        uint256 routerEthInGas = _measureCall(
            address(router),
            1 ether,
            abi.encodeCall(
                IndexPoolsRouter.swap,
                (ethInSteps, address(0), 1 ether, address(tokenA), 0, recipient, FAR)
            )
        );
        uint256 routerEthOutGas = _measureCall(
            address(router),
            0,
            abi.encodeCall(
                IndexPoolsRouter.swap,
                (ethOutSteps, address(tokenA), 1e18, address(0), 0, recipient, FAR)
            )
        );

        console.log("profile:", profile);
        console.log("direct singleton single-step (ERC20->ERC20):", directGas);
        console.log("router single-step (ERC20->ERC20):", routerErcGas);
        console.log("router overhead (ERC20->ERC20):", routerErcGas - directGas);
        console.log("router single-step (ETH->ERC20):", routerEthInGas);
        console.log("router single-step (ERC20->ETH):", routerEthOutGas);
        _assertR1R3();
    }

    function _warmGasState() internal {
        vm.startPrank(trader);
        pools.swap(
            _steps1(_step(idAB, address(tokenA), address(tokenB), 1e18, true, 0)),
            recipient,
            FAR
        );
        router.swap{ value: 1 ether }(
            _steps1(_step(idWethA, address(weth), address(tokenA), 1 ether, true, 0)),
            address(0),
            1 ether,
            address(tokenA),
            0,
            recipient,
            FAR
        );
        router.swap(
            _steps1(_step(idWethA, address(tokenA), address(weth), 1e18, true, 0)),
            address(tokenA),
            1e18,
            address(0),
            0,
            recipient,
            FAR
        );
        vm.stopPrank();
    }

    function _measureCall(address target, uint256 value, bytes memory data)
        internal
        returns (uint256 gas)
    {
        vm.cool(address(pools));
        vm.cool(pools.aux());
        vm.cool(address(router));
        vm.cool(address(weth));
        vm.cool(address(tokenA));
        vm.cool(address(tokenB));
        vm.cool(recipient);
        vm.prank(trader);
        uint256 start = gasleft();
        (bool ok,) = target.call{ value: value }(data);
        gas = start - gasleft();
        assertTrue(ok, "measured call failed");
    }
}
