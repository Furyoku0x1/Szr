// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import {
    Call,
    CustodianActor,
    IndexPoolsCustodianWorld,
    MockMorphoCustodian,
    MockV4Custodian
} from "./IndexPoolsCustodianKit.t.sol";

/// @notice `CustodianActor` that wraps each failing step as `Step(index, reason)`, so a test
/// can tell which call in a nested sequence reverted.
contract StepActor {
    error Step(uint256 index, bytes reason);

    function run(Call[] memory calls) external {
        _run(calls);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        _run(abi.decode(data, (Call[])));
        return "";
    }

    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        _run(abi.decode(data, (Call[])));
    }

    function _run(Call[] memory calls) internal {
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) revert Step(i, ret);
        }
    }
}

/// @notice The flash guard (spec `index-custodians-v3.md` B and E1-E3): shares of a pool may
/// not enter a custodian after shares of it left one and its fees then rose, in one
/// transaction. Every sequence runs inside one call of `actor`.
contract IndexPoolsCustodianFlashTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 1e23);
        _seed(idB, address(morpho), 1e23);
        _seed(idB, address(actor2), 1e22);
    }

    function _swapB() internal view returns (Call memory) {
        return _swapCall(idB, bToks[0], bToks[1], 1e20);
    }

    function _expectFlashed(Call[] memory calls) internal {
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        actor.run(calls);
    }

    // (a) take, swap on the pool, return
    function testTakeSwapReturnRevertsV4() public {
        _expectFlashed(
            _unlock(
                _list(_take(sB, address(actor), 1e21), _swapB(), _send(sB, address(v4), 1e21))
            )
        );
    }

    function testTakeSwapReturnRevertsMorpho() public {
        bytes memory inner = abi.encode(_list(_swapB()));
        Call[] memory calls = _list(
            _c(sB, abi.encodeCall(ERC20.approve, (address(morpho), type(uint256).max))),
            _c(
                address(morpho),
                abi.encodeCall(MockMorphoCustodian.flashLoan, (sB, 1e21, inner))
            )
        );
        _expectFlashed(calls);
        // Without the swap the same loan is repaid.
        calls[1].data = abi.encodeCall(
            MockMorphoCustodian.flashLoan, (sB, 1e21, abi.encode(new Call[](0)))
        );
        actor.run(calls);
        assertEq(ERC20(sB).balanceOf(address(morpho)), 1e23);
    }

    // (b) swap first, then take and return
    function testSwapThenTakeReturnPasses() public {
        uint256[] memory before = pools.earned(idB, address(v4));
        actor.run(
            _unlock(
                _list(_swapB(), _take(sB, address(actor), 1e21), _send(sB, address(v4), 1e21))
            )
        );
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23);
        // The custodian kept its fees; the swap added its share of the new fee.
        assertGt(pools.earned(idB, address(v4))[0], before[0]);
    }

    // (c) take, return, swap, take, return: the first round trip clears `outstanding`
    function testRoundTripThenSwapThenRoundTripPasses() public {
        Call[] memory calls = new Call[](5);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = _send(sB, address(v4), 1e21);
        calls[2] = _swapB();
        calls[3] = _take(sB, address(actor), 5e20);
        calls[4] = _send(sB, address(v4), 5e20);
        actor.run(_unlock(calls));
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23);
    }

    /// A partial return leaves shares outstanding, so the guard stays armed.
    function testPartialReturnKeepsGuardArmed() public {
        Call[] memory calls = new Call[](4);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = _send(sB, address(v4), 4e20);
        calls[2] = _swapB();
        calls[3] = _send(sB, address(v4), 6e20);
        _expectFlashed(_unlock(calls));
    }

    // (d) a fee on an unrelated pool
    function testFeeOnUnrelatedPoolPasses() public {
        (uint256 idC, address[] memory cToks) = _plainForActor();
        actor.run(
            _unlock(
                _list(
                    _take(sB, address(actor), 1e21),
                    _swapCall(idC, cToks[0], cToks[1], 1e20),
                    _send(sB, address(v4), 1e21)
                )
            )
        );
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23);
    }

    // (e) take outer shares, swap on an inner pool, return without touching the outer pool
    function testOuterTakeInnerSwapReturnReverts() public {
        (uint256 idA, address sA) = _outerOverB();
        _seed(idA, address(v4), 1e23);
        Call[] memory calls =
            _list(_take(sA, address(actor), 1e21), _swapB(), _send(sA, address(v4), 1e21));
        _expectFlashed(_unlock(calls));
        // The inner swap before the take passes.
        calls[0] = _swapB();
        calls[1] = _take(sA, address(actor), 1e21);
        actor.run(_unlock(calls));
    }

    /// Outer pool [S_B, plain] started by this contract with 1e23 S_B.
    function _outerOverB() internal returns (uint256 idA, address sA) {
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(sB).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(sB, plain);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        pools.start(idA, amounts, 1e24, FAR);
        sA = _shareOf(idA);
    }

    // (f) the poolsMove bypass through an attacker's outer pool, then `claim` to the custodian
    function testPoolsMoveBypassReverts() public {
        (uint256 idO, address dummy) = _attackerOuter();
        Call[] memory calls = new Call[](5);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = _c(address(pools), abi.encodeCall(pools.join, (idO, 1e24, _maxes(2), FAR)));
        calls[2] = _swapB();
        address[] memory deferring = _one(sB);
        calls[3] = _c(
            address(pools), abi.encodeCall(pools.exit, (idO, 1e24, _zeros(2), deferring, FAR))
        );
        calls[4] = _c(
            address(pools), abi.encodeWithSignature("claim(address,address)", sB, address(v4))
        );
        _expectFlashed(_unlock(calls));
        // Without the inner swap the same route returns the shares.
        calls[2] = _c(dummy, abi.encodeCall(ERC20.approve, (address(pools), 0)));
        actor.run(_unlock(calls));
        assertEq(pools.deferred(address(actor), sB), 0);
    }

    function testSwapOutputToCustodianReverts() public {
        (uint256 idO, address dummy) = _attackerOuter();
        Call[] memory calls = _list(
            _take(sB, address(actor), 1e21),
            _swapB(),
            _swapTo(idO, dummy, sB, 1e20, address(v4))
        );
        _expectFlashed(_unlock(calls));
        // With no take first the same swap pays the custodian.
        calls[0] = _swapCall(idB, bToks[1], bToks[0], 1e20);
        actor.run(_unlock(calls));
    }

    /// An outer pool [S_B, dummy] made and started by `actor` with its own S_B, 1:1.
    function _attackerOuter() internal returns (uint256 idO, address dummy) {
        dummy = address(new IndexToken(18));
        _seed(idB, address(actor), 1e22);
        _arm(actor, _two(dummy, sB), address(pools));
        address[] memory listO = _pairSorted(sB, dummy);
        idO = pools.poolCount() + 1;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e21;
        amounts[1] = 1e21;
        actor.run(
            _list(
                _c(
                    address(pools),
                    abi.encodeCall(
                        pools.create, ("O", "O", listO, _equal(2), FEE, address(0), 0)
                    )
                ),
                _c(address(pools), abi.encodeCall(pools.start, (idO, amounts, 1e24, FAR)))
            )
        );
    }

    // (g) custodian to custodian after a fee: the receiver is checked, the sender marked
    function testCustodianToCustodianAfterFeeReverts() public {
        Call memory move = _take(sB, address(morpho), 1e21);
        Call memory fromMorpho = _c(
            address(morpho),
            abi.encodeCall(MockMorphoCustodian.take, (sB, address(actor), 1e21))
        );
        // Morpho lent units, a fee followed, and v4 moves units into Morpho: refused.
        _expectFlashed(_unlock(_list(fromMorpho, _swapB(), move)));
        // With no earlier leave from Morpho, the move checks Morpho (nothing armed), then
        // marks v4.
        actor.run(_unlock(_list(_swapB(), move)));
        assertEq(ERC20(sB).balanceOf(address(morpho)), 1e23 + 1e21);
    }

    /// A custodian-to-custodian move marks the sender: a fee after it, then shares into the
    /// sender, reverts.
    function testCustodianToCustodianMarks() public {
        Call memory move = _take(sB, address(morpho), 1e21);
        Call memory back = _c(
            address(actor2),
            abi.encodeCall(CustodianActor.run, (_list(_send(sB, address(v4), 1))))
        );
        _expectFlashed(_unlock(_list(move, _swapB(), back)));
    }

    /// The guard is per custodian: units lent by v4 cannot be covered by the taker's own
    /// shares put into Morpho. Inside one unlock: take from v4, own shares into Morpho
    /// (Morpho lent nothing, so it passes), swap, the taken units back to v4: refused.
    function testOwnUnitsIntoOtherCustodianDoNotCoverTheLoan() public {
        _seed(idB, address(actor), 1e21);
        Call[] memory calls = new Call[](4);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = _send(sB, address(morpho), 1e21);
        calls[2] = _swapB();
        calls[3] = _send(sB, address(v4), 1e21);
        _expectFlashed(_unlock(calls));
    }

    /// Take from v4, trade on the pool, then supply the units to Morpho: passes, as Morpho
    /// lent nothing in this transaction. It is not a bypass: v4 is simply short the units
    /// (the taker bought them out of v4 and owes v4 for them under v4's own settlement, which
    /// this mock does not enforce), Morpho's side gets units that carry no fees, and v4's
    /// side never had them back across the fee.
    function testTakeFromV4TradeSupplyToMorphoPasses() public {
        actor.run(
            _unlock(
                _list(
                    _take(sB, address(actor), 1e21), _swapB(), _send(sB, address(morpho), 1e21)
                )
            )
        );
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23 - 1e21);
        assertEq(ERC20(sB).balanceOf(address(morpho)), 1e23 + 1e21);
    }

    // (h) the return made by another wallet holding clean shares
    function testReturnByOtherWalletReverts() public {
        Call memory other = _c(
            address(actor2),
            abi.encodeCall(CustodianActor.run, (_list(_send(sB, address(v4), 1e21))))
        );
        _expectFlashed(_unlock(_list(_take(sB, address(actor), 1e21), _swapB(), other)));
    }

    // (i) a dust inner swap whose pass-through to the outer pool rounds to zero
    function testDustPassThroughDoesNotTrip() public {
        (uint256 idA, uint256 idBig, address[] memory bigToks) = _dustRig();
        address sA = _shareOf(idA);
        uint256 fpsBefore = pools.feesPerShare(idA, bigToks[0]);
        Call memory dust = _swapCall(idBig, bigToks[0], bigToks[1], 4e15);
        actor.run(
            _unlock(_list(_take(sA, address(actor), 1e21), dust, _send(sA, address(v4), 1e21)))
        );
        assertEq(pools.feesPerShare(idA, bigToks[0]), fpsBefore, "nothing passed through");
        // A swap that does pass something through trips it.
        Call memory big = _swapCall(idBig, bigToks[0], bigToks[1], 1e24);
        _expectFlashed(
            _unlock(_list(_take(sA, address(actor), 1e21), big, _send(sA, address(v4), 1e21)))
        );
    }

    /// Inner pool with 5e31 shares over 1e26 of each token; outer [S_inner 1e9, plain 1e38]
    /// with 1e29 shares, so a dust inner fee passes nothing through to the outer pool.
    function _dustRig() internal returns (uint256 idA, uint256 idBig, address[] memory toks) {
        toks = _tokens(_pair(18, 18));
        idBig = _create(toks, _equal(2), FEE, address(0), 0);
        _start(idBig, _units(1e8, 1e8), 5e31);
        _arm(actor, toks, address(pools));
        address sBig = _shareOf(idBig);
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(sBig).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(sBig, plain);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = listA[0] == sBig ? 1e9 : 1e38;
        amounts[1] = listA[1] == sBig ? 1e9 : 1e38;
        pools.start(idA, amounts, 1e29, FAR);
        _seed(idA, address(v4), 1e28);
    }

    // ---------------------------------------------------------------- round 3 gaps

    /// A second take after the fee does not move the mark forward: take, swap, take 1 wei,
    /// return all reverts.
    function testSecondTakeAfterFeeStillTrips() public {
        Call[] memory calls = new Call[](4);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = _swapB();
        calls[2] = _take(sB, address(actor), 1);
        calls[3] = _send(sB, address(v4), 1e21 + 1);
        _expectFlashed(_unlock(calls));
    }

    /// Returning more than was taken clears the guard (no underflow): after it a fee, then
    /// more shares into the custodian, pass.
    function testOverReturnClearsGuard() public {
        Call memory over = _c(
            address(actor2),
            abi.encodeCall(CustodianActor.run, (_list(_send(sB, address(v4), 2e21))))
        );
        Call[] memory calls = new Call[](4);
        calls[0] = _take(sB, address(actor), 1e21);
        calls[1] = over;
        calls[2] = _swapB();
        calls[3] = _send(sB, address(v4), 1e21);
        actor.run(_unlock(calls));
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23 + 2e21);
    }

    /// A custodian paying shares into the pools contract (a join of an outer pool) marks the
    /// leave, so a fee and then the exit paying them back to it in one transaction reverts.
    function testCustodianJoinFeeExitReverts() public {
        (uint256 idA,) = _outerOverB();
        address plain = pools.tokens(idA)[0] == sB ? pools.tokens(idA)[1] : pools.tokens(idA)[0];
        // Give the v4 custodian callable code so one call does all three steps.
        vm.etch(address(v4), address(actor).code);
        CustodianActor cust = CustodianActor(address(v4));
        _arm(cust, _two(bToks[0], plain), address(pools));
        _arm(cust, _one(sB), address(pools));
        Call[] memory calls = _list(
            _c(address(pools), abi.encodeCall(pools.join, (idA, 1e22, _maxes(2), FAR))),
            _swapTo(idB, bToks[0], bToks[1], 1e20, address(v4)),
            _c(
                address(pools),
                abi.encodeCall(pools.exit, (idA, 1e22, _zeros(2), new address[](0), FAR))
            )
        );
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        cust.run(calls);
        // Without the swap the same join and exit pass.
        calls[1] = _c(plain, abi.encodeCall(ERC20.approve, (address(pools), 0)));
        cust.run(calls);
    }

    // ---------------------------------------------------------------- v4 take with Morpho loan

    function _flashed() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IndexPoolsState.FlashedCustodian.selector);
    }

    /// Turns `actor` into a `StepActor` (it has no storage) and returns the approve for Morpho.
    function _stepActor() internal returns (Call memory) {
        vm.etch(address(actor), address(new StepActor()).code);
        return _c(sB, abi.encodeCall(ERC20.approve, (address(morpho), type(uint256).max)));
    }

    function _loan(Call[] memory inner) internal view returns (Call memory) {
        return _c(
            address(morpho),
            abi.encodeCall(MockMorphoCustodian.flashLoan, (sB, 1e21, abi.encode(inner)))
        );
    }

    function _step(uint256 i, bytes memory reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(StepActor.Step.selector, i, reason);
    }

    /// take v4; loan{swap; settle v4 with Morpho units}; repay with v4 units: the v4 entry.
    function testV4TakeLoanSwapSettleRevertsAtV4() public {
        Call memory approve = _stepActor();
        Call memory loan = _loan(_list(_swapB(), _send(sB, address(v4), 1e21)));
        Call[] memory unlock = _unlock(_list(_take(sB, address(actor), 1e21), loan));
        vm.expectRevert(_step(1, _step(1, _step(1, _flashed()))));
        actor.run(_list(approve, unlock[0]));
    }

    /// take v4; swap; loan{settle v4}; repay: the v4 entry.
    function testV4TakeSwapLoanSettleRevertsAtV4() public {
        Call memory approve = _stepActor();
        Call memory loan = _loan(_list(_send(sB, address(v4), 1e21)));
        Call[] memory unlock = _unlock(_list(_take(sB, address(actor), 1e21), _swapB(), loan));
        vm.expectRevert(_step(1, _step(2, _step(0, _flashed()))));
        actor.run(_list(approve, unlock[0]));
    }

    /// loan{take v4; settle v4 with Morpho units; swap}; repay with v4 units: the Morpho
    /// repayment (the loan step fails with the bare error from Morpho's `transferFrom`).
    function testLoanTakeSettleSwapRevertsAtMorphoRepay() public {
        Call memory approve = _stepActor();
        Call[] memory v4Cycle =
            _unlock(_list(_take(sB, address(actor), 1e21), _send(sB, address(v4), 1e21)));
        Call memory loan = _loan(_list(v4Cycle[0], _swapB()));
        vm.expectRevert(_step(1, _flashed()));
        actor.run(_list(approve, loan));
    }

    /// loan{take v4; swap; settle v4}; repay: the v4 entry.
    function testLoanTakeSwapSettleRevertsAtV4() public {
        Call memory approve = _stepActor();
        Call[] memory v4Cycle = _unlock(
            _list(_take(sB, address(actor), 1e21), _swapB(), _send(sB, address(v4), 1e21))
        );
        Call memory loan = _loan(v4Cycle);
        vm.expectRevert(_step(1, _step(0, _step(2, _flashed()))));
        actor.run(_list(approve, loan));
    }

    /// The whole two-custodian cycle before the swap passes and restores both custodians.
    function testTwoCustodianCycleBeforeSwapPasses() public {
        Call memory approve = _stepActor();
        Call[] memory v4Cycle =
            _unlock(_list(_take(sB, address(actor), 1e21), _send(sB, address(v4), 1e21)));
        actor.run(_list(approve, _loan(v4Cycle), _swapB()));
        assertEq(ERC20(sB).balanceOf(address(v4)), 1e23);
        assertEq(ERC20(sB).balanceOf(address(morpho)), 1e23);
    }
}

/// @notice Four custodians: the fourth's guard words stay inside its pool's nine, so they
/// neither spill into the next pool's epoch nor fall back to no guard.
contract IndexPoolsCustodianFourTest is IndexPoolsCustodianWorld {
    MockV4Custodian[4] internal cs;

    function setUp() public override {
        super.setUp();
        address[] memory list = new address[](4);
        for (uint256 i; i < 4; i++) {
            cs[i] = new MockV4Custodian();
            list[i] = address(cs[i]);
        }
        _deployPools(list, new address[](4));
        nested = INestedIndexPools(address(pools));
    }

    function _takeFrom(uint256 k, address token, uint256 amount)
        internal
        view
        returns (Call memory)
    {
        return _c(
            address(cs[k]),
            abi.encodeCall(MockV4Custodian.take, (token, address(actor), amount))
        );
    }

    function testFourthCustodianGuardIsItsOwnAndStaysInItsPool() public {
        (uint256 idX, address[] memory xToks) = _plainForActor();
        (uint256 idY,) = _plainForActor();
        assertEq(idY, idX + 1);
        address sX = _shareOf(idX);
        address sY = _shareOf(idY);
        _seed(idX, address(cs[3]), 1e23);
        _seed(idY, address(cs[0]), 1e23);
        // The fourth custodian lends X, a fee on X, the units back: refused.
        Call memory swapX = _swapCall(idX, xToks[0], xToks[1], 1e20);
        vm.expectRevert(IndexPoolsState.FlashedCustodian.selector);
        actor.run(_list(_takeFrom(3, sX, 1e21), swapX, _send(sX, address(cs[3]), 1e21)));
        // The first lends Y, the fourth lends X (no fee anywhere), Y back: passes.
        actor.run(
            _list(
                _takeFrom(0, sY, 1e21), _takeFrom(3, sX, 1e21), _send(sY, address(cs[0]), 1e21)
            )
        );
        assertEq(ERC20(sY).balanceOf(address(cs[0])), 1e23);
    }
}
