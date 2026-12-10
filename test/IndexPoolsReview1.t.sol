// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Regression tests for review round 1 fixes.
contract IndexPoolsReview1Test is IndexPoolsWorld {
    bytes4 internal constant REENTRANCY = 0xab143c06;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function _sortedPair(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        if (a < b) {
            list[0] = a;
            list[1] = b;
        } else {
            list[0] = b;
            list[1] = a;
        }
    }

    // ---------------------------------------------------------------- 1. IndexShare zero recipient

    function testShareTransferToZeroRevertsInvalidRecipient() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        _swapSingle(id, list[0], list[1], 5_000e18, true);

        uint256 balBefore = share.balanceOf(address(this));
        uint256 earnedBefore = pools.earned(id, address(this))[0];
        assertGt(earnedBefore, 0);

        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        share.transfer(address(0), 1e18);

        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        share.transfer(address(0), 0);

        assertEq(share.balanceOf(address(0)), 0);
        assertEq(share.balanceOf(address(this)), balBefore);
        assertEq(pools.earned(id, address(this))[0], earnedBefore);
    }

    function testShareTransferFromToZeroRevertsInvalidRecipient() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        _swapSingle(id, list[0], list[1], 5_000e18, true);

        uint256 balBefore = share.balanceOf(address(this));
        uint256 earnedBefore = pools.earned(id, address(this))[0];
        share.approve(alice, type(uint256).max);

        vm.prank(alice);
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        share.transferFrom(address(this), address(0), 1e18);

        vm.prank(alice);
        vm.expectRevert(IndexShare.InvalidRecipient.selector);
        share.transferFrom(address(this), address(0), 0);

        // Pulling from address(0) is also refused.
        vm.prank(alice);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        share.transferFrom(address(0), bob, 1);

        assertEq(share.balanceOf(address(0)), 0);
        assertEq(share.balanceOf(address(this)), balBefore);
        assertEq(pools.earned(id, address(this))[0], earnedBefore);
    }

    function testShareMintAndBurnUnaffectedByZeroRecipientGuard() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare share = _share(id);
        uint256 supplyBefore = pools.totalSupply(id);

        pools.join(id, 1e22, _maxes(2), FAR);
        assertEq(pools.totalSupply(id), supplyBefore + 1e22);
        assertEq(share.totalSupply(), supplyBefore + 1e22);

        pools.exit(id, 1e22, _zeros(2), _none(), FAR);
        assertEq(pools.totalSupply(id), supplyBefore);
        assertEq(share.totalSupply(), supplyBefore);
    }

    // ---------------------------------------------------------------- 2. exit burns before supply

    function testExitAboveSupplyRevertsInsufficientBalanceNotPanic() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        uint256 supply = pools.totalSupply(id);

        // Strictly above total supply: would panic on `supply - shares` if supply ran first.
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        pools.exit(id, supply + 1, _zeros(2), _none(), FAR);

        // Equal to total supply: still exceeds caller's balance because of DEAD_SHARES.
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        pools.exit(id, supply, _zeros(2), _none(), FAR);

        // Extreme uint256 value: still InsufficientBalance, never arithmetic panic.
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        pools.exit(id, type(uint256).max, _zeros(2), _none(), FAR);
    }

    function testExitSettleOrderUnchangedBeforeBurn() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        pools.donate(id, list[1], 2_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE() / 2);

        uint256[] memory earnedBefore = pools.earned(id, address(this));
        assertGt(earnedBefore[0], 0);
        assertGt(earnedBefore[1], 0);

        uint256 half = share.balanceOf(address(this)) / 2;
        uint256 supplyBefore = pools.totalSupply(id);
        pools.exit(id, half, _zeros(2), _none(), FAR);

        assertEq(pools.totalSupply(id), supplyBefore - half);
        uint256[] memory earnedAfter = pools.earned(id, address(this));
        assertEq(earnedAfter[0], earnedBefore[0], "swap fees settled before burn");
        assertEq(earnedAfter[1], earnedBefore[1], "released donation settled before burn");

        uint256[] memory collected = pools.collect(id, list);
        assertEq(collected[0], earnedBefore[0]);
        assertEq(collected[1], earnedBefore[1]);
    }

    // ---------------------------------------------------------------- 3. pool(id) nonReadReentrant

    function testPoolViewRevertsDuringStartReentrancy() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, 1e30);

        IndexToken token = IndexToken(list[0]);
        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.pool, (id)));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e24;
        amounts[1] = 1e24;
        pools.start(id, amounts, 1e24, FAR);

        assertEq(token.reenterTarget(), address(0));
        assertFalse(token.reenterOk(), "pool() refused mid-start");
        assertEq(bytes4(token.reenterResult()), REENTRANCY);
        assertTrue(pools.pool(id).started, "pool() works once unlocked");
    }

    function testPoolViewRevertsDuringSwapAndJoinWhileTokensStayOpen() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexToken token = IndexToken(list[0]);

        // Reentering pool(id) during swap pull is refused.
        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.pool, (id)));
        _swapSingle(id, list[0], list[1], 100e18, true);
        assertEq(token.reenterTarget(), address(0));
        assertFalse(token.reenterOk(), "pool() refused mid-swap");
        assertEq(bytes4(token.reenterResult()), REENTRANCY);

        // Reentering pool(id) during join pull is refused.
        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.pool, (id)));
        pools.join(id, 1e18, _maxes(2), FAR);
        assertEq(token.reenterTarget(), address(0));
        assertFalse(token.reenterOk(), "pool() refused mid-join");
        assertEq(bytes4(token.reenterResult()), REENTRANCY);

        // tokens(id) and weights(id) remain unguarded.
        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.tokens, (id)));
        pools.join(id, 1e18, _maxes(2), FAR);
        assertTrue(token.reenterOk(), "tokens() stays open");

        token.setReenter(address(pools), abi.encodeCall(IndexPoolsAux.weights, (id)));
        pools.join(id, 1e18, _maxes(2), FAR);
        assertTrue(token.reenterOk(), "weights() stays open");
    }

    // ---------------------------------------------------------------- 4. create depth-1 share rule

    function testCreateRefusesStartedPoolShareAsToken() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address share = pools.pool(id).share;
        address other = address(new IndexToken(18));
        address[] memory pair = _sortedPair(share, other);

        // Rule 1: depth-1 share (plain inner pool) is legal; depth-2 reverts ShareAsToken.
        uint256 outer = pools.create("Nested", "NST", pair, _equal(2), FEE, address(0), 0);
        address[] memory depth2 = _sortedPair(pools.pool(outer).share, other);
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("Depth2", "D2", depth2, _equal(2), FEE, address(0), 0);
    }

    function testCreateRefusesUnstartedPoolShareAsToken() public {
        address[] memory base = _tokens(_pair(18, 18));
        uint256 unstarted = _create(base, _equal(2), FEE, address(0), 0);
        address share = pools.pool(unstarted).share;
        address other = address(new IndexToken(18));
        address[] memory pair = _sortedPair(share, other);

        // Rule 1: unstarted depth-0 inner pool is legal; depth-2 reverts ShareAsToken.
        uint256 outer = pools.create("Nested", "NST", pair, _equal(2), FEE, address(0), 0);
        address[] memory depth2 = _sortedPair(pools.pool(outer).share, other);
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("Depth2", "D2", depth2, _equal(2), FEE, address(0), 0);
    }

    function testCreateRefusesTwoPoolSharesAsTokens() public {
        address[] memory base = _tokens(_pair(18, 18));
        uint256 first = _create(base, _equal(2), FEE, address(0), 0);
        uint256 second = _create(base, _equal(2), FEE, address(0), 0);
        address[] memory pair = _sortedPair(pools.pool(first).share, pools.pool(second).share);

        // Rule 1: holding two plain pool shares is legal; depth-2 reverts ShareAsToken.
        uint256 outer = pools.create("Meta", "MTA", pair, _equal(2), FEE, address(0), 0);
        address[] memory depth2 = _sortedPair(pools.pool(outer).share, pools.pool(first).share);
        vm.expectRevert(IndexPoolsState.ShareAsToken.selector);
        pools.create("Depth2", "D2", depth2, _equal(2), FEE, address(0), 0);
    }

    // ---------------------------------------------------------------- 5. quoteSwap unstarted

    function testQuoteSwapOnUnstartedPoolRevertsNotStarted() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 spare = _create(list, _equal(2), FEE, address(0), 0);

        vm.expectRevert(IndexPoolsState.NotStarted.selector);
        pools.quoteSwap(spare, list[0], list[1], 1e18, true);

        vm.expectRevert(IndexPoolsState.NotStarted.selector);
        pools.quoteSwap(spare, list[0], list[1], 1e18, false);

        // Once started, both quotes succeed.
        _start(spare, _units(10_000, 10_000), 1e24);
        (uint256 amountIn, uint256 amountOut) =
            pools.quoteSwap(spare, list[0], list[1], 1e18, true);
        assertEq(amountIn, 1e18);
        assertGt(amountOut, 0);

        (amountIn, amountOut) = pools.quoteSwap(spare, list[0], list[1], 1e18, false);
        assertGt(amountIn, 0);
        assertEq(amountOut, 1e18);
    }
}
