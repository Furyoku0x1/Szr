// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexManager, IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Tests for the Part 1 split between `IndexPools` (main) and `IndexPoolsAux` (aux).
contract IndexPoolsSplitTest is IndexPoolsWorld {
    address internal alice = makeAddr("alice");

    function testDirectCallsToAuxRevert() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256[] memory w = _equal(2);
        uint256[] memory amounts = _units(1e24, 1e24);
        bytes[] memory calls = _allAuxCalls(list, w, amounts);
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory ret) = address(poolsAux).call(calls[i]);
            assertFalse(ok, "direct call to Aux must revert");
            assertEq(bytes4(ret), IndexPoolsState.DirectCall.selector);
        }
        // Staticcall directly to Aux views also reverts DirectCall.
        (bool viewOk, bytes memory viewRet) =
            address(poolsAux).staticcall(abi.encodeCall(IndexPoolsAux.balances, (1)));
        assertFalse(viewOk, "direct staticcall to Aux must revert");
        assertEq(bytes4(viewRet), IndexPoolsState.DirectCall.selector);
        // Unknown selector directly on Aux reverts with empty data.
        (bool unknownOk, bytes memory unknownRet) =
            address(poolsAux).call(abi.encodeWithSelector(bytes4(0xdeadbeef)));
        assertFalse(unknownOk, "unknown selector on Aux must revert");
        assertEq(unknownRet.length, 0);
    }

    function testFallbackBubblesCustomErrorsAndReturnData() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        _swapSingle(id, list[0], list[1], 1_000e18, true);

        // Custom errors from Aux bubble verbatim through main's fallback.
        _assertRevertExact(
            address(pools),
            abi.encodeCall(IndexPoolsAux.pool, (999)),
            IndexPoolsState.UnknownPool.selector
        );
        vm.prank(alice);
        _assertRevertExact(
            address(pools),
            abi.encodeCall(IndexPoolsAux.setOpenHooks, (true)),
            IndexPoolsState.NotManager.selector
        );
        _assertRevertExact(
            address(pools),
            abi.encodeCall(IndexPoolsAux.donate, (id, list[0], 0)),
            IndexPoolsState.ZeroAmount.selector
        );
        _assertRevertExact(
            address(pools),
            abi.encodeCall(IndexPoolsAux.unreleased, (id, alice)),
            IndexPoolsState.UnknownToken.selector
        );

        // Return data from Aux mutating calls bubbles verbatim.
        (bool payOk, bytes memory payRet) =
            address(pools).call(abi.encodeCall(IndexPoolsAux.payProtocol, (list[0])));
        assertTrue(payOk);
        uint256 paid = abi.decode(payRet, (uint256));
        assertGt(paid, 0);

        // Return data from Aux views via staticcall bubbles verbatim.
        (bool balOk, bytes memory balRet) =
            address(pools).staticcall(abi.encodeCall(IndexPoolsAux.balances, (id)));
        assertTrue(balOk);
        uint256[] memory bals = abi.decode(balRet, (uint256[]));
        assertEq(bals.length, 2);
        assertGt(bals[0], 100_000e18);

        (bool infoOk, bytes memory infoRet) =
            address(pools).staticcall(abi.encodeCall(IndexPoolsAux.pool, (id)));
        assertTrue(infoOk);
        IndexPoolsState.PoolInfo memory info = abi.decode(infoRet, (IndexPoolsState.PoolInfo));
        assertEq(info.creator, address(this));
        assertTrue(info.started);
        assertEq(info.tokenCount, 2);
    }

    function testUnknownSelectorAndAuxConfigRevert() public {
        (bool ok, bytes memory ret) =
            address(pools).call(abi.encodeWithSelector(bytes4(0xdeadbeef)));
        assertFalse(ok, "unknown selector reverts");
        assertEq(ret.length, 0);

        (ok, ret) = address(pools).call("");
        assertFalse(ok, "empty calldata reverts");
        assertEq(ret.length, 0);

        // `_auxConfig` is rejected once `IndexPools` is deployed, matching an unknown selector.
        (ok, ret) = address(pools).call(abi.encodeCall(IndexPoolsAux._auxConfig, ()));
        assertFalse(ok, "_auxConfig reverts after construction");
        assertEq(ret.length, 0);

        (ok, ret) = address(pools).staticcall(abi.encodeCall(IndexPoolsAux._auxConfig, ()));
        assertFalse(ok, "_auxConfig staticcall reverts after construction");
        assertEq(ret.length, 0);

        // Non-payable fallback rejects ETH.
        (ok,) = address(pools).call{ value: 1 wei }(abi.encodeCall(IndexPoolsAux.pool, (1)));
        assertFalse(ok, "ETH to fallback reverts");
    }

    function testGuardedViewsThroughFallbackRevertReentrancyMidOperation() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexToken token = IndexToken(list[0]);

        bytes[] memory guarded = new bytes[](7);
        guarded[0] = abi.encodeCall(IndexPoolsAux.pool, (id));
        guarded[1] = abi.encodeCall(IndexPoolsAux.balances, (id));
        guarded[2] = abi.encodeCall(IndexPoolsAux.unreleased, (id, list[0]));
        guarded[3] = abi.encodeCall(IndexPoolsAux.previewJoin, (id, 1e18));
        guarded[4] = abi.encodeCall(IndexPoolsAux.previewExit, (id, 1e18));
        guarded[5] = abi.encodeCall(IndexPoolsAux.feesPerShare, (id, list[0]));
        guarded[6] = abi.encodeCall(IndexPoolsAux.earned, (id, address(this)));

        // Mid-swap (lock acquired in main, view runs in Aux through fallback).
        for (uint256 i; i < guarded.length; i++) {
            token.setReenter(address(pools), guarded[i]);
            _swapSingle(id, list[0], list[1], 100e18, true);
            assertEq(token.reenterTarget(), address(0), "reentry ran");
            assertFalse(token.reenterOk(), "guarded Aux view must revert mid-swap");
            assertEq(
                bytes4(token.reenterResult()), ReentrancyGuardTransient.Reentrancy.selector
            );
        }

        // Mid-join (lock acquired in Aux, view runs in Aux through fallback).
        for (uint256 i; i < guarded.length; i++) {
            token.setReenter(address(pools), guarded[i]);
            pools.join(id, 1e18, _maxes(2), FAR);
            assertEq(token.reenterTarget(), address(0), "reentry ran");
            assertFalse(token.reenterOk(), "guarded Aux view must revert mid-join");
            assertEq(
                bytes4(token.reenterResult()), ReentrancyGuardTransient.Reentrancy.selector
            );
        }

        // Unguarded Aux views stay readable mid-operation.
        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.tokens, (id)));
        _swapSingle(id, list[0], list[1], 100e18, true);
        assertTrue(token.reenterOk(), "tokens stays open mid-swap");

        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.weights, (id)));
        _swapSingle(id, list[0], list[1], 100e18, true);
        assertTrue(token.reenterOk(), "weights stays open mid-swap");
    }

    function testMismatchedLiquidityOrProtocolRevertsAtConstruction() public {
        IndexManager otherLiquidity = new IndexManager();
        address otherProtocol = makeAddr("otherProtocol");

        // Aux itself refuses zero addresses.
        vm.expectRevert(IndexPoolsState.ZeroAddress.selector);
        new IndexPoolsAux(ISzrLiquidity(address(0)), protocol, _none());
        vm.expectRevert(IndexPoolsState.ZeroAddress.selector);
        new IndexPoolsAux(ISzrLiquidity(address(liquidity)), address(0), _none());

        // Main refuses zero aux, EOA aux, unrelated contract aux.
        vm.expectRevert(IndexPoolsState.ZeroAddress.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            IndexPoolsAux(address(0)),
            _none(),
            _none()
        );
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, IndexPoolsAux(alice), _none(), _none()
        );
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            IndexPoolsAux(address(liquidity)),
            _none(),
            _none()
        );

        // Mismatched liquidity.
        IndexPoolsAux wrongLiq =
            new IndexPoolsAux(ISzrLiquidity(address(otherLiquidity)), protocol, _none());
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(ISzrLiquidity(address(liquidity)), protocol, wrongLiq, _none(), _none());

        // Mismatched protocol.
        IndexPoolsAux wrongProto =
            new IndexPoolsAux(ISzrLiquidity(address(liquidity)), otherProtocol, _none());
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, wrongProto, _none(), _none()
        );

        // Both mismatched.
        IndexPoolsAux wrongBoth =
            new IndexPoolsAux(ISzrLiquidity(address(otherLiquidity)), otherProtocol, _none());
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(ISzrLiquidity(address(liquidity)), protocol, wrongBoth, _none(), _none());

        // Matching wiring succeeds and wires shareImplementation to main.
        IndexPoolsAux okAux =
            new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, _none());
        IndexPools main = new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, okAux, _none(), _none()
        );
        assertEq(main.aux(), address(okAux));
        assertEq(address(main.liquidity()), address(liquidity));
        assertEq(main.protocol(), protocol);
        address impl = main.shareImplementation();
        assertTrue(impl != address(0));
        assertEq(IndexShare(impl).pools(), address(main));
    }

    // ---------------------------------------------------------------- helpers

    function _allAuxCalls(address[] memory list, uint256[] memory w, uint256[] memory amounts)
        internal
        view
        returns (bytes[] memory calls)
    {
        calls = new bytes[](21);
        calls[0] = abi.encodeCall(IndexPoolsAux._auxConfig, ());
        calls[1] = abi.encodeCall(IndexPoolsAux.setHookApproved, (alice, 100_000));
        calls[2] = abi.encodeCall(IndexPoolsAux.setOpenHooks, (true));
        calls[3] = abi.encodeCall(
            IndexPoolsAux.create, ("Index", "IDX", list, w, FEE, address(0), 0)
        );
        calls[4] = abi.encodeCall(IndexPoolsAux.start, (1, amounts, 1e24, FAR));
        calls[5] = abi.encodeCall(IndexPoolsAux.join, (1, 1e18, _maxes(2), FAR));
        calls[6] = abi.encodeCall(IndexPoolsAux.exit, (1, 1e18, _zeros(2), _none(), FAR));
        calls[7] = abi.encodeWithSignature("claim(address)", list[0]);
        calls[8] = abi.encodeWithSignature("claim(address,address)", list[0], alice);
        calls[9] = abi.encodeCall(IndexPoolsAux.payProtocol, (list[0]));
        calls[10] = abi.encodeCall(IndexPoolsAux.donate, (1, list[0], 1e18));
        calls[11] = abi.encodeCall(IndexPoolsAux.collect, (1, list));
        calls[12] = abi.encodeCall(IndexPoolsAux.pool, (1));
        calls[13] = abi.encodeCall(IndexPoolsAux.tokens, (1));
        calls[14] = abi.encodeCall(IndexPoolsAux.weights, (1));
        calls[15] = abi.encodeCall(IndexPoolsAux.balances, (1));
        calls[16] = abi.encodeCall(IndexPoolsAux.unreleased, (1, list[0]));
        calls[17] = abi.encodeCall(IndexPoolsAux.previewJoin, (1, 1e18));
        calls[18] = abi.encodeCall(IndexPoolsAux.previewExit, (1, 1e18));
        calls[19] = abi.encodeCall(IndexPoolsAux.feesPerShare, (1, list[0]));
        calls[20] = abi.encodeCall(IndexPoolsAux.earned, (1, alice));
    }

    function _assertRevertExact(address target, bytes memory data, bytes4 selector) internal {
        (bool ok, bytes memory ret) = target.call(data);
        assertFalse(ok, "expected revert");
        assertEq(ret.length, 4, "exact 4-byte custom error");
        assertEq(bytes4(ret), selector, "error selector mismatch");
    }
}
