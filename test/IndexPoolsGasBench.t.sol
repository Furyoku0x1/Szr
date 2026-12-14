// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Gas of plain `IndexPools` pools (no hook, nesting or venues): join, exit, swap,
/// share transfers, start and collect, for 2, 4 and 8 tokens
/// (docs/specs/index-pools-gas-bench.md).
/// Everything is prepared in `setUp`, so each measured call is the first state-touching call
/// of its test and pays cold access. Figures go to `snapshots/IndexPoolsGasBench.json`.
contract IndexPoolsGasBenchTest is IndexPoolsWorld {
    string internal constant GROUP = "IndexPoolsGasBench";
    uint256 internal constant UNITS = 100_000;

    /// One pool size: a pool with pending fees, a pool that never had a swap, and a pool
    /// created but not started.
    struct Rig {
        uint256 id;
        address[] list;
        IndexShare share;
        uint256 quietId;
        address[] quietList;
        IndexShare quietShare;
        uint256 rawId;
        address[] rawList;
    }

    mapping(uint256 => Rig) internal rigs;
    mapping(uint256 => uint256[]) internal chainIds;
    mapping(uint256 => address[]) internal chainList;
    IndexShare internal steadyShare;

    address internal lp = makeAddr("benchLp");
    address internal holder = makeAddr("benchHolder");
    address internal fresh = makeAddr("benchFresh");
    address internal swapper = makeAddr("benchSwapper");

    function setUp() public override {
        super.setUp();
        _rig(2);
        _rig(4);
        _rig(8);
        _chain(2);
        _chain(4);
        _steady();
    }

    function _rig(uint256 count) internal {
        Rig storage rig = rigs[count];
        rig.id = _pool(_same(18, count), _equal(count), UNITS, address(0), 0);
        rig.list = pools.tokens(rig.id);
        rig.share = _share(rig.id);
        rig.quietId = _pool(_same(18, count), _equal(count), UNITS, address(0), 0);
        rig.quietList = pools.tokens(rig.quietId);
        rig.quietShare = _share(rig.quietId);
        rig.rawList = _tokens(_same(18, count));
        rig.rawId = _create(rig.rawList, _equal(count), FEE, address(0), 0);
        _fundAll(address(this), rig.rawList, 1e30);
        _give(rig.share, rig.list);
        _give(rig.quietShare, rig.quietList);
        // A swap through every token, so each one has fees pending.
        for (uint256 index; index < count; index++) {
            address out = rig.list[(index + 1) % count];
            _swapSingle(rig.id, rig.list[index], out, 1e18, true);
        }
    }

    /// Shares for the two holders, and tokens for every wallet that spends. The holder's
    /// transfer makes it a known receiver before any fees exist.
    function _give(IndexShare share, address[] memory list) internal {
        share.transfer(lp, 1e23);
        share.transfer(holder, 5e22);
        _fundAll(holder, list, 1e30);
        _fundAll(fresh, list, 1e30);
        _fundAll(swapper, list, 1e30);
    }

    /// A chain of 2-token pools: token 0 to token 1 to token 2 and so on.
    function _chain(uint256 steps) internal {
        address[] memory all = _tokens(_same(18, steps + 1));
        chainList[steps] = all;
        for (uint256 index; index < steps; index++) {
            address[] memory pair = new address[](2);
            pair[0] = all[index];
            pair[1] = all[index + 1];
            chainIds[steps].push(_poolWithTokens(pair, _equal(2), _units(UNITS, UNITS), FEE));
        }
        _fundAll(swapper, all, 1e30);
    }

    /// A 2-token pool where both holders were settled once at a non-zero checkpoint and fees
    /// accrued again since. Made after every other pool so their figures do not move.
    function _steady() internal {
        uint256 id = _pool(_same(18, 2), _equal(2), UNITS, address(0), 0);
        address[] memory list = pools.tokens(id);
        steadyShare = _share(id);
        steadyShare.transfer(lp, 1e23);
        steadyShare.transfer(holder, 5e22);
        _swapSingle(id, list[0], list[1], 1e18, true);
        _swapSingle(id, list[1], list[0], 1e18, true);
        vm.prank(lp);
        steadyShare.transfer(holder, 1e18);
        _swapSingle(id, list[0], list[1], 1e18, true);
        _swapSingle(id, list[1], list[0], 1e18, true);
    }

    function _record(string memory name) internal {
        uint256 used = vm.snapshotGasLastCall(GROUP, name);
        console2.log(name, used);
    }

    // ------------------------------------------------------------------ join and exit

    function _join(uint256 count, address who, string memory name) internal {
        Rig storage rig = rigs[count];
        uint256 id = rig.id;
        IndexShare share = rig.share;
        uint256[] memory limits = _maxes(count);
        vm.prank(who);
        pools.join(id, 1e21, limits, FAR);
        _record(name);
        assertEq(share.balanceOf(who) >= 1e21, true, "joined");
    }

    function _exit(uint256 count, uint256 shares, string memory name) internal {
        Rig storage rig = rigs[count];
        uint256 id = rig.id;
        IndexShare share = rig.share;
        uint256 before = share.balanceOf(holder);
        uint256[] memory floors = _zeros(count);
        address[] memory none = _none();
        vm.prank(holder);
        pools.exit(id, shares, floors, none, FAR);
        _record(name);
        assertEq(before - share.balanceOf(holder), shares, "burned");
    }

    function testJoinFresh2() public {
        _join(2, fresh, "join_fresh_2");
    }

    function testJoinFresh4() public {
        _join(4, fresh, "join_fresh_4");
    }

    function testJoinFresh8() public {
        _join(8, fresh, "join_fresh_8");
    }

    function testJoinRepeat2() public {
        _join(2, holder, "join_repeat_2");
    }

    function testJoinRepeat4() public {
        _join(4, holder, "join_repeat_4");
    }

    function testJoinRepeat8() public {
        _join(8, holder, "join_repeat_8");
    }

    function testExitPartial2() public {
        _exit(2, 2.5e22, "exit_partial_2");
    }

    function testExitPartial4() public {
        _exit(4, 2.5e22, "exit_partial_4");
    }

    function testExitPartial8() public {
        _exit(8, 2.5e22, "exit_partial_8");
    }

    function testExitFull2() public {
        _exit(2, 5e22, "exit_full_2");
    }

    function testExitFull4() public {
        _exit(4, 5e22, "exit_full_4");
    }

    function testExitFull8() public {
        _exit(8, 5e22, "exit_full_8");
    }

    // ------------------------------------------------------------------ swaps

    function _swap(uint256 count, bool exactIn, bool quiet, string memory name) internal {
        Rig storage rig = rigs[count];
        uint256 id = quiet ? rig.quietId : rig.id;
        address[] memory list = quiet ? rig.quietList : rig.list;
        address tokenIn = list[0];
        address tokenOut = list[1];
        uint256 before = _balanceOf(tokenOut, swapper);
        IndexPools.Step[] memory steps = _singleStep(id, tokenIn, tokenOut, 1e18, exactIn);
        vm.prank(swapper);
        pools.swap(steps, swapper, FAR);
        _record(name);
        assertGt(_balanceOf(tokenOut, swapper), before, "received");
    }

    function _swapChain(uint256 count, string memory name) internal {
        uint256[] memory ids = chainIds[count];
        address[] memory all = chainList[count];
        IndexPools.Step[] memory steps = new IndexPools.Step[](count);
        for (uint256 index; index < count; index++) {
            uint256 amount = index == 0 ? 1e18 : pools.CHAIN();
            steps[index] = IndexPools.Step({
                id: ids[index],
                tokenIn: all[index],
                tokenOut: all[index + 1],
                amount: amount,
                exactIn: true,
                limit: 0
            });
        }
        uint256 before = _balanceOf(all[count], swapper);
        vm.prank(swapper);
        pools.swap(steps, swapper, FAR);
        _record(name);
        assertGt(_balanceOf(all[count], swapper), before, "received");
    }

    function testSwapExactIn2() public {
        _swap(2, true, false, "swap_exact_in_2");
    }

    function testSwapExactIn4() public {
        _swap(4, true, false, "swap_exact_in_4");
    }

    function testSwapExactIn8() public {
        _swap(8, true, false, "swap_exact_in_8");
    }

    function testSwapExactOut2() public {
        _swap(2, false, false, "swap_exact_out_2");
    }

    function testSwapExactOut4() public {
        _swap(4, false, false, "swap_exact_out_4");
    }

    function testSwapExactOut8() public {
        _swap(8, false, false, "swap_exact_out_8");
    }

    function testSwapFirst2() public {
        _swap(2, true, true, "swap_first_2");
    }

    function testSwapFirst4() public {
        _swap(4, true, true, "swap_first_4");
    }

    function testSwapFirst8() public {
        _swap(8, true, true, "swap_first_8");
    }

    /// The first swap of a new outflow window, where both tokens record a fresh level.
    function testSwapNewWindow2() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _swap(2, true, false, "swap_new_window_2");
    }

    function testSwapSteps2() public {
        _swapChain(2, "swap_steps_2");
    }

    function testSwapSteps4() public {
        _swapChain(4, "swap_steps_4");
    }

    // ------------------------------------------------------------------ share transfers

    function _transfer(uint256 count, address to, bool quiet, string memory name) internal {
        Rig storage rig = rigs[count];
        IndexShare share = quiet ? rig.quietShare : rig.share;
        uint256 before = share.balanceOf(to);
        vm.prank(lp);
        share.transfer(to, 1e18);
        _record(name);
        assertEq(share.balanceOf(to) - before, 1e18, "moved");
    }

    function testTransferFresh2() public {
        _transfer(2, fresh, false, "transfer_fresh_2");
    }

    function testTransferFresh4() public {
        _transfer(4, fresh, false, "transfer_fresh_4");
    }

    function testTransferFresh8() public {
        _transfer(8, fresh, false, "transfer_fresh_8");
    }

    function testTransferKnown2() public {
        _transfer(2, holder, false, "transfer_known_2");
    }

    function testTransferKnown4() public {
        _transfer(4, holder, false, "transfer_known_4");
    }

    function testTransferKnown8() public {
        _transfer(8, holder, false, "transfer_known_8");
    }

    function testTransferKnownNoFees2() public {
        _transfer(2, holder, true, "transfer_known_nofees_2");
    }

    function testTransferKnownNoFees4() public {
        _transfer(4, holder, true, "transfer_known_nofees_4");
    }

    function testTransferKnownNoFees8() public {
        _transfer(8, holder, true, "transfer_known_nofees_8");
    }

    function testTransferSteady2() public {
        uint256 before = steadyShare.balanceOf(holder);
        vm.prank(lp);
        steadyShare.transfer(holder, 1e18);
        _record("transfer_steady_2");
        assertEq(steadyShare.balanceOf(holder) - before, 1e18, "moved");
    }

    // ------------------------------------------------------------------ start and collect

    function _startRaw(uint256 count, string memory name) internal {
        Rig storage rig = rigs[count];
        uint256 id = rig.rawId;
        uint256[] memory amounts = new uint256[](count);
        for (uint256 index; index < count; index++) {
            amounts[index] = UNITS * 1e18;
        }
        pools.start(id, amounts, 1e24, FAR);
        _record(name);
        assertGt(pools.totalSupply(id), 0, "started");
    }

    function _collect(uint256 count, string memory name) internal {
        Rig storage rig = rigs[count];
        uint256 id = rig.id;
        address[] memory list = rig.list;
        vm.prank(holder);
        uint256[] memory got = pools.collect(id, list);
        _record(name);
        uint256 total;
        for (uint256 index; index < count; index++) {
            total += got[index];
        }
        assertGt(total, 0, "collected");
    }

    function testStart2() public {
        _startRaw(2, "start_2");
    }

    function testStart8() public {
        _startRaw(8, "start_8");
    }

    function testCollect2() public {
        _collect(2, "collect_2");
    }

    function testCollect8() public {
        _collect(8, "collect_8");
    }
}
