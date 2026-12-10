// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IIndexPoolsHook } from "../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Minimal hook that runs one configured call during `beforeSwap` or `afterSwap`.
/// Can target either `IndexPools` or a pool's `IndexShare`.
contract Review2ActHook is IIndexPoolsHook {
    address public target;
    bytes public beforeData;
    bytes public afterData;
    bool public beforeOk;
    bool public afterOk;
    uint256 public beforeCount;
    uint256 public afterCount;

    function configure(address target_, bytes calldata before_, bytes calldata after_)
        external
    {
        target = target_;
        beforeData = before_;
        afterData = after_;
        beforeOk = false;
        afterOk = false;
    }

    function beforeSwap(uint256, address, address, address) external {
        beforeCount++;
        if (beforeData.length == 0) return;
        (beforeOk,) = target.call(beforeData);
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        afterCount++;
        if (afterData.length == 0) return;
        (afterOk,) = target.call(afterData);
    }
}

/// @notice Tests closing mutation-run guard gaps in `IndexPools` and `IndexShare`.
contract IndexPoolsReview2Test is IndexPoolsWorld {
    using FixedPointMathLib for uint256;

    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 internal constant MAX128 = type(uint128).max;
    uint256 internal constant Q128 = 1 << 128;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function _twoAmounts(uint256 first, uint256 second)
        internal
        pure
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](2);
        amounts[0] = first;
        amounts[1] = second;
    }

    function _unit(address token) internal view returns (uint256) {
        return 10 ** IndexToken(token).decimals();
    }

    // ---------------------------------------------------------------- 1. IndexShare mint & burn

    function testShareMintAndBurnRevertNotPools() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare share = _share(id);
        uint256 holderBal = share.balanceOf(address(this));
        assertGe(holderBal, 1e18);

        vm.expectRevert(IndexShare.NotPools.selector);
        share.mint(alice, 1e18);

        vm.prank(alice);
        vm.expectRevert(IndexShare.NotPools.selector);
        share.mint(alice, 1e18);

        vm.expectRevert(IndexShare.NotPools.selector);
        share.burn(address(this), 1e18);

        vm.prank(alice);
        vm.expectRevert(IndexShare.NotPools.selector);
        share.burn(address(this), 1e18);

        assertEq(share.balanceOf(address(this)), holderBal);
        assertEq(share.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- 2. IndexShare initialize

    function testShareInitializeGuardsAndLockedImplementation() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare share = _share(id);
        IndexShare impl = IndexShare(pools.shareImplementation());

        // Stranger and pool creator calling initialize on a clone revert NotPools.
        vm.prank(alice);
        vm.expectRevert(IndexShare.NotPools.selector);
        share.initialize("Evil", "EVL");

        vm.expectRevert(IndexShare.NotPools.selector);
        share.initialize("Evil", "EVL");

        // Second initialize by IndexPools reverts AlreadyInitialized.
        vm.prank(address(pools));
        vm.expectRevert(IndexShare.AlreadyInitialized.selector);
        share.initialize("Evil", "EVL");

        assertEq(share.name(), "Index");
        assertEq(share.symbol(), "IDX");

        // Implementation itself cannot be initialized by a stranger or by IndexPools.
        vm.prank(alice);
        vm.expectRevert(IndexShare.NotPools.selector);
        impl.initialize("Impl", "IMP");

        vm.prank(address(pools));
        vm.expectRevert(IndexShare.AlreadyInitialized.selector);
        impl.initialize("Impl", "IMP");

        assertEq(bytes(impl.name()).length, 0);
        assertEq(bytes(impl.symbol()).length, 0);
    }

    // ---------------------------------------------------------------- 3. No Permit2 allowance

    function testShareHasNoBuiltInPermit2Allowance() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare share = _share(id);
        uint256 holderBal = share.balanceOf(address(this));
        assertGe(holderBal, 1e18);

        assertEq(share.allowance(address(this), PERMIT2), 0);

        vm.prank(PERMIT2);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        share.transferFrom(address(this), alice, 1e18);

        assertEq(share.balanceOf(address(this)), holderBal);
        assertEq(share.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- 4. start guards

    function testStartRevertsNotCreatorAndAlreadyStarted() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = _twoAmounts(1e24, 1e24);
        _fundAll(address(this), list, 1e30);
        _fundAll(alice, list, 1e30);

        // Non-creator with full funding and approval is refused.
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotCreator.selector);
        pools.start(id, amounts, 1e24, FAR);
        assertFalse(pools.pool(id).started);

        // Creator starts the pool once.
        pools.start(id, amounts, 1e24, FAR);
        assertTrue(pools.pool(id).started);

        // Second start by creator reverts AlreadyStarted.
        vm.expectRevert(IndexPoolsState.AlreadyStarted.selector);
        pools.start(id, amounts, 1e24, FAR);

        // Non-creator still reverts NotCreator.
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotCreator.selector);
        pools.start(id, amounts, 1e24, FAR);
    }

    // ---------------------------------------------------------------- 5. BalanceTooHigh

    function testBalanceTooHighOnStart() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, MAX128 + 1e24);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.start(id, _twoAmounts(MAX128 + 1, 1e24), 1e24, FAR);

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.start(id, _twoAmounts(1e24, MAX128 + 1), 1e24, FAR);

        // Exact uint128 max succeeds.
        pools.start(id, _twoAmounts(MAX128, 1e24), 1e24, FAR);
        assertEq(pools.balances(id)[0], MAX128);
    }

    function testBalanceTooHighOnJoin() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, 1e45);
        pools.start(id, _twoAmounts(MAX128 - 10e30, 1e24), 1e24, FAR);

        // Pushing stored alone past uint128 max reverts.
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.join(id, 1e18, _maxes(2), FAR);

        // Unreleased donation counts toward the cap: stored + amount fits, stored + unreleased
        // + amount does not.
        pools.donate(id, list[0], 10e30);
        uint256 stored = pools.balances(id)[0];
        uint256 unrel = pools.unreleased(id, list[0]);
        assertEq(unrel, 7e30);
        uint256[] memory need = pools.previewJoin(id, 2e16);
        assertLe(need[0], MAX128 - stored, "stored alone would fit");
        assertGt(need[0], MAX128 - stored - unrel, "stored plus unreleased overflows");

        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.join(id, 2e16, _maxes(2), FAR);

        // A join that fits under stored + unreleased succeeds.
        pools.join(id, 5e15, _maxes(2), FAR);
        assertLe(pools.balances(id)[0] + pools.unreleased(id, list[0]), MAX128);
    }

    function testBalanceTooHighOnDonate() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        _fundAll(address(this), list, 1e45);
        pools.start(id, _twoAmounts(MAX128 - 1e30, 1e24), 1e24, FAR);

        // Pushing stored + donation past uint128 max reverts.
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.donate(id, list[0], 1e30 + 1);

        // First donation leaves 4.2e29 unreleased, leaving 5.8e29 of cap headroom.
        pools.donate(id, list[0], 6e29);
        assertEq(pools.unreleased(id, list[0]), 4.2e29);

        // One wei over the remaining stored + unreleased headroom reverts.
        vm.expectRevert(IndexPoolsState.BalanceTooHigh.selector);
        pools.donate(id, list[0], 5.8e29 + 1);

        // Exact remaining headroom succeeds.
        pools.donate(id, list[0], 5.8e29);
        assertLe(pools.balances(id)[0] + pools.unreleased(id, list[0]), MAX128);
    }

    // ---------------------------------------------------------------- 6. feesPerShare rounds down

    function testSwapFeesPerShareRoundsDown() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _create(list, _equal(2), FEE, address(0), 0);
        uint256 supply = 7e18;
        _fundAll(address(this), list, 1e30);
        pools.start(id, _twoAmounts(100_000e18, 100_000e18), supply, FAR);

        IndexShare share = _share(id);
        share.transfer(alice, 2e18);
        share.transfer(bob, 2e18);

        uint256 amountIn = 1_000e18;
        _swapSingle(id, list[0], list[1], amountIn, true);

        uint256 paidFee = amountIn.mulWadUp(FEE);
        uint256 cut = paidFee * pools.PROTOCOL_CUT_BPS() / 10_000;
        uint256 holderFee = paidFee - cut;
        uint256 floorFps = holderFee.fullMulDiv(Q128, supply);
        uint256 ceilFps = holderFee.fullMulDivUp(Q128, supply);
        assertLt(floorFps, ceilFps, "holderFee * 2^128 / supply must not be whole");
        assertEq(pools.feesPerShare(id, list[0]), floorFps, "feesPerShare must round down");

        address[4] memory holders = [address(this), alice, bob, pools.DEAD()];
        uint256 totalShares;
        uint256 totalEarned;
        for (uint256 i; i < holders.length; i++) {
            totalShares += share.balanceOf(holders[i]);
            totalEarned += pools.earned(id, holders[i])[0];
        }
        assertEq(totalShares, supply);
        assertGt(totalEarned, 0);
        assertLe(totalEarned, holderFee, "sum of earned must not exceed holder fee");
    }

    // ---------------------------------------------------------------- 7. Hook reentry fuzz

    struct FuzzCtx {
        Review2ActHook hook;
        uint256 idHooked;
        uint256 idPlain;
        address[] toks;
    }

    function testFuzzHookReentrySolvency(
        uint8 actionRaw,
        bool inAfter,
        bool deferExit,
        uint256 swapSeed,
        uint256 actSeed,
        uint256 warpSeed
    ) public {
        FuzzCtx memory ctx = _setupHookFuzzPools();
        _seedPriorActivity(ctx, warpSeed);
        _armHookAction(ctx, actionRaw % 6, inAfter, deferExit, actSeed);

        uint256 swapIn = bound(swapSeed, 1, 10_000) * _unit(ctx.toks[0]);
        _swapSingle(ctx.idHooked, ctx.toks[0], ctx.toks[1], swapIn, true);

        assertEq(ctx.hook.beforeCount(), 2);
        assertEq(ctx.hook.afterCount(), 2);
        if (inAfter) assertTrue(ctx.hook.afterOk(), "afterSwap action must succeed");
        else assertTrue(ctx.hook.beforeOk(), "beforeSwap action must succeed");

        address[] memory holders = _fuzzHolders(address(ctx.hook));
        _assertSolvency(ctx.toks, holders);
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
        _assertSolvency(ctx.toks, holders);
    }

    function _setupHookFuzzPools() internal returns (FuzzCtx memory ctx) {
        uint8[] memory places = new uint8[](3);
        places[0] = 18;
        places[1] = 6;
        places[2] = 18;
        ctx.toks = _tokens(places);
        ctx.hook = new Review2ActHook();

        address[] memory hookedList = new address[](2);
        hookedList[0] = ctx.toks[0];
        hookedList[1] = ctx.toks[1];
        address[] memory plainList = new address[](2);
        plainList[0] = ctx.toks[1];
        plainList[1] = ctx.toks[2];

        ctx.idHooked = _create(
            hookedList, _equal(2), FEE, address(ctx.hook), uint32(pools.MAX_HOOK_GAS())
        );
        ctx.idPlain = _create(plainList, _weights(6e17, 4e17), FEE, address(0), 0);

        _start(ctx.idHooked, _units(1_000_000, 1_000_000), 1e24);
        _start(ctx.idPlain, _units(1_000_000, 1_000_000), 1e24);

        _fundAll(address(this), ctx.toks, 1e30);
        _fundAll(address(ctx.hook), ctx.toks, 1e30);

        IndexShare share = _share(ctx.idHooked);
        share.transfer(address(ctx.hook), 2e23);
        share.transfer(alice, 2e23);
    }

    function _seedPriorActivity(FuzzCtx memory ctx, uint256 warpSeed) internal {
        uint256 unit0 = _unit(ctx.toks[0]);
        _swapSingle(ctx.idHooked, ctx.toks[0], ctx.toks[1], 1_000 * unit0, true);
        pools.donate(ctx.idHooked, ctx.toks[0], 500 * unit0);
        vm.warp(block.timestamp + bound(warpSeed, 1, pools.DONATION_RELEASE()));
    }

    function _armHookAction(
        FuzzCtx memory ctx,
        uint256 action,
        bool inAfter,
        bool deferExit,
        uint256 actSeed
    ) internal {
        (address target, bytes memory data) = _buildHookAction(ctx, action, deferExit, actSeed);
        if (inAfter) ctx.hook.configure(target, "", data);
        else ctx.hook.configure(target, data, "");
    }

    function _buildHookAction(
        FuzzCtx memory ctx,
        uint256 action,
        bool deferExit,
        uint256 actSeed
    ) internal view returns (address target, bytes memory data) {
        if (action == 0) {
            uint256 shares = bound(actSeed, 1e18, 1e23);
            return (
                address(pools),
                abi.encodeCall(IndexPoolsAux.join, (ctx.idHooked, shares, _maxes(2), FAR))
            );
        }
        if (action == 1) {
            uint256 shares = bound(actSeed, 1e18, 1e23);
            address[] memory deferring = _deferList(deferExit, ctx.toks[0]);
            return (
                address(pools),
                abi.encodeCall(
                    IndexPoolsAux.exit, (ctx.idHooked, shares, _zeros(2), deferring, FAR)
                )
            );
        }
        if (action == 2) {
            uint256 amount = bound(actSeed, 1, 5_000) * _unit(ctx.toks[0]);
            return (
                address(pools),
                abi.encodeCall(IndexPoolsAux.donate, (ctx.idHooked, ctx.toks[0], amount))
            );
        }
        if (action == 3) {
            return (
                address(pools),
                abi.encodeCall(
                    IndexPoolsAux.collect, (ctx.idHooked, pools.tokens(ctx.idHooked))
                )
            );
        }
        if (action == 4) {
            uint256 amount = bound(actSeed, 1, 5_000) * _unit(ctx.toks[1]);
            IndexPools.Step[] memory steps =
                _singleStep(ctx.idPlain, ctx.toks[1], ctx.toks[2], amount, true);
            return (
                address(pools), abi.encodeCall(IndexPools.swap, (steps, address(ctx.hook), FAR))
            );
        }
        uint256 move = bound(actSeed, 1e18, 1e23);
        return (address(_share(ctx.idHooked)), abi.encodeCall(ERC20.transfer, (alice, move)));
    }

    function _deferList(bool deferExit, address token)
        internal
        pure
        returns (address[] memory list)
    {
        if (!deferExit) return new address[](0);
        list = new address[](1);
        list[0] = token;
    }

    function _fuzzHolders(address hookAddr) internal view returns (address[] memory holders) {
        holders = new address[](4);
        holders[0] = address(this);
        holders[1] = hookAddr;
        holders[2] = alice;
        holders[3] = pools.DEAD();
    }

    function _assertSolvency(address[] memory toks, address[] memory holders) internal view {
        uint256 count = pools.poolCount();
        for (uint256 t; t < toks.length; t++) {
            address token = toks[t];
            uint256 liability = pools.owed(token);
            for (uint256 h; h < holders.length; h++) {
                liability += pools.deferred(holders[h], token);
            }
            for (uint256 id = 1; id <= count; id++) {
                liability += _poolLiability(id, token, holders);
            }
            assertLe(liability, _balanceOf(token, address(pools)), "insolvent");
        }
    }

    function _poolLiability(uint256 id, address token, address[] memory holders)
        internal
        view
        returns (uint256 total)
    {
        address[] memory list = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        for (uint256 k; k < list.length; k++) {
            if (list[k] != token) continue;
            total += bals[k] + pools.unreleased(id, token);
            for (uint256 h; h < holders.length; h++) {
                total += pools.earned(id, holders[h])[k];
            }
        }
    }
}
