// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { PoolsHook } from "./utils/IndexPoolsHookMocks.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Item 5 tests for `docs/specs/index-nested.md`: reentrant token alongside `S_B` in
/// every entry point, B's hook trading A, A's hook trading B, and direct calls to `IndexPoolsAux`.
contract IndexPoolsNestedLockHooksTest is IndexPoolsNestedWorld {
    bytes4 internal constant REENTRANCY = 0xab143c06;

    // ---------------------------------------------------------------- reentrant token + S_B

    /// Lock & Rule 4: a reentrant plain token alongside `S_B` in `start`, `join`, `exit`,
    /// `donate`, `collect`, `swap`, `claim`, and `payProtocol` cannot reenter B, A, share
    /// transfers, or guarded views.
    function testReentrantTokenAlongsideShareInStartJoinExit() public {
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address shareB = pools.pool(idB).share;
        IndexToken reent = new IndexToken(18);
        reent.mint(address(this), 1e40);
        reent.approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, address(reent));
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;

        // 1. start(A): reenter swap(B) -> Reentrancy.
        address[] memory bToks = pools.tokens(idB);
        bytes memory swapB = abi.encodeCall(
            IndexPools.swap, (_singleStep(idB, bToks[0], bToks[1], 1e18, true), alice, FAR)
        );
        reent.setReenter(address(pools), swapB);
        pools.start(idA, amts, 1e24, FAR);
        _assertReenterReverted(reent, REENTRANCY);

        // 2. join(A): reenter shareB.transfer (shareMoved) -> Reentrancy.
        IndexShare(shareB).transfer(address(reent), 1e18);
        reent.setReenter(shareB, abi.encodeCall(ERC20.transfer, (alice, 1e18)));
        pools.join(idA, 1e22, _maxes(2), FAR);
        _assertReenterReverted(reent, REENTRANCY);

        // 3. exit(A): reenter earned(A) guarded view -> Reentrancy.
        reent.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.earned, (idA, alice)));
        pools.exit(idA, 1e22, _zeros(2), _none(), FAR);
        _assertReenterReverted(reent, REENTRANCY);
    }

    function testReentrantTokenAlongsideShareInDonateCollectSwapClaimPayProtocol() public {
        (uint256 idB, uint256 idA, address shareB, address plain) =
            _nestedPair(100_000, 2e23, 2e23);
        IndexToken reent = IndexToken(plain);
        address[] memory bToks = pools.tokens(idB);
        bytes memory swapB = abi.encodeCall(
            IndexPools.swap, (_singleStep(idB, bToks[0], bToks[1], 1e18, true), alice, FAR)
        );

        // 4. donate(A, plain) -> reenter swap(B) reverts Reentrancy.
        reent.setReenter(address(pools), swapB);
        pools.donate(idA, plain, 1e21);
        _assertReenterReverted(reent, REENTRANCY);

        // 5. swap([A: plain -> S_B]) -> reenter feesPerShare(A, bToks[0]) reverts Reentrancy.
        reent.setReenter(
            address(pools), abi.encodeCall(IndexPoolsAux.feesPerShare, (idA, bToks[0]))
        );
        _swapSingle(idA, plain, shareB, 1e21, true);
        _assertReenterReverted(reent, REENTRANCY);

        // 6. collect(A, [plain, shareB]) -> reenter collect(A) reverts Reentrancy.
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        address[] memory both = pools.tokens(idA);
        reent.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.collect, (idA, both)));
        pools.collect(idA, both);
        _assertReenterReverted(reent, REENTRANCY);

        // 7. claim(plain) after deferred exit -> reenter swap(B) reverts Reentrancy.
        address[] memory deferPlain = new address[](1);
        deferPlain[0] = plain;
        pools.exit(idA, 1e21, _zeros(2), deferPlain, FAR);
        reent.setReenter(address(pools), swapB);
        pools.claim(plain);
        _assertReenterReverted(reent, REENTRANCY);

        // 8. payProtocol(plain) -> reenter swap(B) reverts Reentrancy.
        reent.setReenter(address(pools), swapB);
        pools.payProtocol(plain);
        _assertReenterReverted(reent, REENTRANCY);
    }

    // ---------------------------------------------------------------- B's hook trading A

    /// Hooks: B's hook trading hookless A in `beforeSwap` and `afterSwap` succeeds and stays
    /// solvent across B and A; when A has another hook, it reverts `HookNested`.
    function testInnerHookTradesOuterBeforeAndAfter() public {
        PoolsHook hookB = new PoolsHook(pools);
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(hookB), 3_000_000);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);

        // Fund hookB with S_B and plain so it can trade A from inside beforeSwap and afterSwap.
        IndexShare(shareB).transfer(address(hookB), 5e22);
        IndexToken(plain).mint(address(hookB), 5e22);
        _approveAll(address(hookB), listA);

        bytes memory buyPlain = abi.encodeCall(
            IndexPools.swap, (_singleStep(idA, shareB, plain, 1e21, true), address(hookB), FAR)
        );
        bytes memory buyShare = abi.encodeCall(
            IndexPools.swap, (_singleStep(idA, plain, shareB, 1e21, true), address(hookB), FAR)
        );
        hookB.setAct(buyPlain, buyShare, false);

        address[] memory bToks = pools.tokens(idB);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);

        assertEq(hookB.acts(), 2, "hookB traded A in both beforeSwap and afterSwap");
        assertTrue(hookB.actOk(), "hookB trade on hookless A succeeded");
        assertEq(pools.earned(idB, address(pools))[0], 0, "singleton earns nothing on B");

        uint256[] memory pids = new uint256[](2);
        pids[0] = idB;
        pids[1] = idA;
        address[] memory holders = new address[](4);
        holders[0] = address(this);
        holders[1] = address(hookB);
        holders[2] = pools.DEAD();
        holders[3] = address(pools);
        _assertSolvent(bToks[0], pids, holders);
        _assertSolvent(shareB, pids, holders);
    }

    function testInnerHookTradingHookedOuterRevertsHookNested() public {
        PoolsHook hookB = new PoolsHook(pools);
        PoolsHook hookA = new PoolsHook(pools);
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(hookB), 3_000_000);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(hookA), 1_000_000);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);

        IndexShare(shareB).transfer(address(hookB), 5e22);
        _approveAll(address(hookB), listA);
        bytes memory tradeA = abi.encodeCall(
            IndexPools.swap, (_singleStep(idA, shareB, plain, 1e21, true), address(hookB), FAR)
        );
        hookB.setAct(tradeA, "", false);

        address[] memory bToks = pools.tokens(idB);
        _swapSingle(idB, bToks[0], bToks[1], 10_000e18, true);
        assertEq(hookB.acts(), 1);
        assertFalse(hookB.actOk(), "nested hook call must fail");
        assertEq(bytes4(hookB.actRet()), IndexPoolsState.HookNested.selector);
    }

    // ---------------------------------------------------------------- A's hook trading B

    /// Hooks: A's hook trading hookless B in `beforeSwap` and `afterSwap` succeeds and stays
    /// solvent across B and A; when B has another hook, it reverts `HookNested`.
    function testOuterHookTradesInnerBeforeAndAfter() public {
        PoolsHook hookA = new PoolsHook(pools);
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(hookA), 3_000_000);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);

        address[] memory bToks = pools.tokens(idB);
        _fundAll(address(hookA), bToks, 1e30);
        bytes memory tradeB0 = abi.encodeCall(
            IndexPools.swap,
            (_singleStep(idB, bToks[0], bToks[1], 5_000e18, true), address(hookA), FAR)
        );
        bytes memory tradeB1 = abi.encodeCall(
            IndexPools.swap,
            (_singleStep(idB, bToks[1], bToks[0], 5_000e18, true), address(hookA), FAR)
        );
        hookA.setAct(tradeB0, tradeB1, false);

        _swapSingle(idA, shareB, plain, 1e22, true);
        assertEq(hookA.acts(), 2, "hookA traded B in both beforeSwap and afterSwap");
        assertTrue(hookA.actOk(), "hookA trade on hookless B succeeded");
        assertEq(pools.earned(idB, address(pools))[0], 0, "singleton earns nothing on B");

        // A earned from hookA's beforeSwap (pre-swap S_B) and afterSwap (post-swap S_B).
        uint256 idxB0 = _indexOf(nested.feeTokens(idA), bToks[0]);
        uint256 idxB1 = _indexOf(nested.feeTokens(idA), bToks[1]);
        assertGt(pools.earned(idA, address(this))[idxB0], 0);
        assertGt(pools.earned(idA, address(this))[idxB1], 0);

        uint256[] memory pids = new uint256[](2);
        pids[0] = idB;
        pids[1] = idA;
        address[] memory holders = new address[](4);
        holders[0] = address(this);
        holders[1] = address(hookA);
        holders[2] = pools.DEAD();
        holders[3] = address(pools);
        _assertSolvent(bToks[0], pids, holders);
        _assertSolvent(bToks[1], pids, holders);
        _assertSolvent(shareB, pids, holders);
    }

    function testOuterHookTradingHookedInnerRevertsHookNested() public {
        PoolsHook hookB = new PoolsHook(pools);
        PoolsHook hookA = new PoolsHook(pools);
        uint256 idB = _pool(_pair(18, 18), _equal(2), 100_000, address(hookB), 1_000_000);
        address shareB = pools.pool(idB).share;
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(hookA), 3_000_000);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 2e23;
        amts[1] = 2e23;
        _startMixed(idA, amts, 1e24);

        address[] memory bToks = pools.tokens(idB);
        _fundAll(address(hookA), bToks, 1e30);
        bytes memory tradeB = abi.encodeCall(
            IndexPools.swap,
            (_singleStep(idB, bToks[0], bToks[1], 5_000e18, true), address(hookA), FAR)
        );
        hookA.setAct(tradeB, "", false);

        _swapSingle(idA, shareB, plain, 1e22, true);
        assertEq(hookA.acts(), 1);
        assertFalse(hookA.actOk(), "nested hook call must fail");
        assertEq(bytes4(hookA.actRet()), IndexPoolsState.HookNested.selector);
    }

    // ---------------------------------------------------------------- Direct call to Aux

    /// Direct call to `IndexPoolsAux` (including the new `feeTokens(id)` view) reverts
    /// `DirectCall`.
    function testDirectCallToAuxIncludingFeeTokensReverts() public {
        (bool ok, bytes memory ret) =
            address(poolsAux).staticcall(abi.encodeCall(IndexPoolsAux.feeTokens, (1)));
        assertFalse(ok);
        assertEq(bytes4(ret), IndexPoolsState.DirectCall.selector);

        (ok, ret) = address(poolsAux).call(abi.encodeCall(IndexPoolsAux.payProtocol, (alice)));
        assertFalse(ok);
        assertEq(bytes4(ret), IndexPoolsState.DirectCall.selector);
    }

    // ---------------------------------------------------------------- helper

    function _assertReenterReverted(IndexToken reent, bytes4 expected) internal view {
        assertEq(reent.reenterTarget(), address(0), "reentry ran");
        assertFalse(reent.reenterOk(), "reentry must revert");
        assertEq(bytes4(reent.reenterResult()), expected, "expected reentrancy error");
    }
}
