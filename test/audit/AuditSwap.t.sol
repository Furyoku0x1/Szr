// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexToken } from "../utils/IndexWorld.sol";
import { IndexPoolsSwapsKit } from "../utils/IndexPoolsSwapsKit.sol";
import { IndexPoolsNestedWorld } from "../utils/IndexPoolsNestedWorld.sol";

/// @notice Audit 2026-12-14, swap pricing and net settlement. Every test passes when the
/// attack it names fails.
contract AuditSwapTest is IndexPoolsSwapsKit {
    function _h(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _three(uint8 a, uint8 b, uint8 c) internal pure returns (uint8[] memory p) {
        p = new uint8[](3);
        p[0] = a;
        p[1] = b;
        p[2] = c;
    }

    /// An exact-in amount above 2**255 would turn negative in `int256(amountIn)` and be
    /// netted as a payment to the caller. The exact-in fee (`mulWadUp`) overflows first, and
    /// below that the in-ratio and the uint128 cap stop it before `_addNet`.
    function testAttackHugeExactInCannotWrapTheNetDelta() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        uint256 a = _balanceOf(list[0], address(this));
        uint256 b = _balanceOf(list[1], address(this));
        uint256[3] memory amounts = [uint256(1) << 255, (uint256(1) << 255) + 1, FAR - 1];
        for (uint256 i; i < 3; i++) {
            IndexPools.Step memory step = _step(id, list[0], list[1], amounts[i], true);
            IndexPools.Step[] memory steps = _one(step);
            vm.expectRevert(FixedPointMathLib.MulWadFailed.selector);
            pools.swap(steps, address(this), FAR);
        }
        vm.expectRevert(FixedPointMathLib.MulWadFailed.selector);
        pools.quoteSwap(id, list[0], list[1], uint256(1) << 255, true);
        assertEq(_balanceOf(list[0], address(this)), a);
        assertEq(_balanceOf(list[1], address(this)), b);
    }

    /// Eight steps on one pool, both directions, exact-in and exact-out mixed, amounts from
    /// dust (1e14 wad) up to 300 whole tokens: the pool's weighted product per share
    /// never falls, the caller's net is exactly the books' change, and the contract stays
    /// solvent.
    function testFuzzAttackSamePoolEightStepCycle(uint256 seed) public {
        address[] memory list = _tokens(_pair(18, 6));
        uint256 id = _poolWithTokens(list, _weights(8e17, 2e17), _units(50_000, 90_000), FEE);
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        for (uint256 i; i < 8; i++) {
            bool forward = _h(seed, i) % 2 == 0;
            bool exactIn = _h(seed, i + 100) % 2 == 0;
            address tin = forward ? list[0] : list[1];
            address tout = forward ? list[1] : list[0];
            address priced = exactIn ? tin : tout;
            uint256 unit = 10 ** IndexToken(priced).decimals();
            // Dust: 1e14 wad, the least that still pays one raw unit of the six-decimal token.
            uint256 low = 1e14 / (1e18 / unit);
            uint256 amount = _h(seed, i + 200) % 8 == 0
                ? low + _h(seed, i + 300) % 5
                : bound(_h(seed, i + 300), low, 300 * unit);
            steps[i] = _step(id, tin, tout, amount, exactIn);
        }
        _runAndCheck(steps, list, id);
    }

    function _runAndCheck(IndexPools.Step[] memory steps, address[] memory list, uint256 id)
        internal
    {
        uint256 growth = _growthIndex(id);
        int256[2] memory booked;
        int256[2] memory paid;
        for (uint256 k; k < 2; k++) {
            booked[k] = _books(id, list[k]);
            paid[k] = int256(_balanceOf(list[k], address(this)));
        }
        try pools.swap(steps, address(this), FAR) { }
        catch {
            return;
        }
        assertGe(_growthIndex(id), growth, "product per share fell");
        // The caller pays what the pool booked plus the protocol cut, plus holder fees
        // (held outside `stored`), and never less.
        for (uint256 k; k < 2; k++) {
            int256 moved = paid[k] - int256(_balanceOf(list[k], address(this)));
            assertGe(moved, _books(id, list[k]) - booked[k], "paid less than booked");
            _assertSolvent(list[k], new address[](0));
        }
    }

    function _books(uint256 id, address token) internal view returns (int256) {
        return int256(_stored(id, token)) + int256(pools.owed(token));
    }

    /// Three pools sharing three tokens; eight random steps across them, each token both in
    /// and out: every token stays solvent, no pool's product per share falls, and the payer
    /// moves exactly the net of the per-step amounts.
    function testFuzzAttackSharedTokensAcrossPools(uint256 seed) public {
        address[] memory all = _tokens(_three(18, 6, 8));
        uint256[] memory ids = new uint256[](3);
        ids[0] =
            _poolWithTokens(_pairOf(all[0], all[1]), _equal(2), _units(40_000, 60_000), FEE);
        ids[1] =
            _poolWithTokens(_pairOf(all[1], all[2]), _equal(2), _units(70_000, 30_000), FEE);
        ids[2] =
            _poolWithTokens(_pairOf(all[0], all[2]), _equal(2), _units(55_000, 45_000), FEE);
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        for (uint256 i; i < 8; i++) {
            steps[i] = _randomStep(seed, i, ids, all);
        }
        uint256[3] memory growth;
        int256[3] memory before;
        for (uint256 k; k < 3; k++) {
            growth[k] = _growthIndex(ids[k]);
            before[k] = int256(_balanceOf(all[k], address(this)));
        }
        try pools.swap(steps, address(this), FAR) returns (
            uint256[] memory ins, uint256[] memory outs
        ) {
            for (uint256 k; k < 3; k++) {
                assertGe(_growthIndex(ids[k]), growth[k], "product per share fell");
                _assertSolvent(all[k], new address[](0));
                int256 net;
                for (uint256 i; i < 8; i++) {
                    if (steps[i].tokenIn == all[k]) net += int256(ins[i]);
                    if (steps[i].tokenOut == all[k]) net -= int256(outs[i]);
                }
                assertEq(before[k] - int256(_balanceOf(all[k], address(this))), net, "net");
            }
        } catch { }
    }

    function _randomStep(uint256 seed, uint256 i, uint256[] memory ids, address[] memory all)
        internal
        view
        returns (IndexPools.Step memory)
    {
        uint256 which = _h(seed, i) % 3;
        uint256[2][3] memory pairs = [[uint256(0), 1], [uint256(1), 2], [uint256(0), 2]];
        bool flip = _h(seed, i + 50) % 2 == 0;
        address tin = all[pairs[which][flip ? 1 : 0]];
        address tout = all[pairs[which][flip ? 0 : 1]];
        bool exactIn = _h(seed, i + 100) % 2 == 0;
        uint256 unit = 10 ** IndexToken(exactIn ? tin : tout).decimals();
        uint256 amount = bound(_h(seed, i + 150), unit / 100 + 1e6, 3000 * unit);
        return _step(ids[which], tin, tout, amount, exactIn);
    }

    /// A token that calls back during settlement (pull and payment) cannot read a pool view
    /// mid-swap: every pricing view refuses with `Reentrancy`.
    function testAttackReadOnlyReentrancyDuringSettlementIsRefused() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        bytes[4] memory calls = [
            abi.encodeCall(pools.quoteSwap, (id, list[0], list[1], 1e18, true)),
            abi.encodeCall(pools.balances, (id)),
            abi.encodeCall(pools.totalSupply, (id)),
            abi.encodeCall(pools.earned, (id, address(this)))
        ];
        for (uint256 c; c < 4; c++) {
            for (uint256 side; side < 2; side++) {
                IndexToken token = IndexToken(list[side]);
                token.setReenter(address(pools), calls[c]);
                _swapSingle(id, list[0], list[1], 1e18, true);
                assertTrue(token.reentered(), "called back");
                assertFalse(token.reenterOk(), "view answered mid-swap");
                assertEq(_selector(token.reenterResult()), bytes4(0xab143c06), "Reentrancy");
            }
        }
    }

    /// A pending donation releasing and the outflow level of an earlier swap do not make
    /// `quoteSwap` disagree with `swap` (both directions, both kinds).
    function testFuzzQuoteMatchesSwapAfterReleaseAndOutflow(uint256 seed) public {
        address[] memory list = _tokens(_pair(18, 6));
        uint256 id = _poolWithTokens(list, _weights(3e17, 7e17), _units(80_000, 60_000), FEE);
        pools.donate(id, list[0], 500e18);
        pools.donate(id, list[1], 700e6);
        _swapSingle(id, list[0], list[1], bound(_h(seed, 1), 1e18, 20_000e18), true);
        vm.warp(block.timestamp + _h(seed, 2) % 2 days);
        bool forward = _h(seed, 3) % 2 == 0;
        bool exactIn = _h(seed, 4) % 2 == 0;
        address tin = forward ? list[0] : list[1];
        address tout = forward ? list[1] : list[0];
        uint256 unit = 10 ** IndexToken(exactIn ? tin : tout).decimals();
        uint256 amount = bound(_h(seed, 5), unit, 15_000 * unit);
        try pools.quoteSwap(id, tin, tout, amount, exactIn) returns (uint256 qi, uint256 qo) {
            (uint256 si, uint256 so) = _swapSingle(id, tin, tout, amount, exactIn);
            assertEq(si, qi, "in");
            assertEq(so, qo, "out");
        } catch {
            vm.expectRevert();
            this.swapOne(id, tin, tout, amount, exactIn);
        }
    }

    function swapOne(uint256 id, address tin, address tout, uint256 amount, bool exactIn)
        external
    {
        _swapSingle(id, tin, tout, amount, exactIn);
    }

    /// The fee of one step, both kinds: the protocol gets exactly `feePaid * 15%` (floor),
    /// `stored[in]` takes the rest of what was paid less the fee, `stored[out]` loses exactly
    /// the amount out, and the holders' earnings add up to the holder fee, short only by the
    /// fee-per-share floor.
    function testAttackSwapFeeSplitIsExact() public {
        address[] memory list = _tokens(_pair(18, 6));
        uint256 id = _poolWithTokens(list, _weights(6e17, 4e17), _units(70_000, 40_000), FEE);
        _checkFeeSplit(id, list[0], list[1], 1234e18 + 7, true);
        _checkFeeSplit(id, list[1], list[0], 777e18 + 3, false);
        _checkFeeSplit(id, list[1], list[0], 2e6, true);
    }

    function _checkFeeSplit(uint256 id, address tin, address tout, uint256 amount, bool exactIn)
        internal
    {
        uint256[5] memory was = [
            _stored(id, tin),
            _stored(id, tout),
            pools.owed(tin),
            _balanceOf(tin, address(this)),
            _holdersEarned(id, tin)
        ];
        vm.recordLogs();
        (uint256 amountIn, uint256 amountOut) = _swapSingle(id, tin, tout, amount, exactIn);
        uint256 fee = _feeFromLog();
        uint256 cut = fee * 1500 / 10_000;
        assertEq(was[3] - _balanceOf(tin, address(this)), amountIn, "pulled");
        assertEq(pools.owed(tin) - was[2], cut, "cut");
        assertEq(_stored(id, tin) - was[0], amountIn - fee, "stored in");
        assertEq(was[1] - _stored(id, tout), amountOut, "stored out");
        assertGe(fee * 1e18 + 1e18, amountIn * FEE, "fee at least the rate");
        uint256 gained = _holdersEarned(id, tin) - was[4];
        assertLe(gained, fee - cut, "holders over-credited");
        assertGe(gained + 2, fee - cut, "holders under-credited");
    }

    function _holdersEarned(uint256 id, address token) internal view returns (uint256 sum) {
        address[] memory list = pools.tokens(id);
        uint256 at = list[0] == token ? 0 : 1;
        sum = pools.earned(id, address(this))[at] + pools.earned(id, pools.DEAD())[at];
    }

    function _feeFromLog() internal view returns (uint256 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = IndexPoolsState.Swapped.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pools)) continue;
            if (logs[i].topics[0] != topic) continue;
            (,,, fee) = abi.decode(logs[i].data, (address, uint256, uint256, uint256));
            return fee;
        }
        revert("no Swapped");
    }

    /// A fee-on-transfer token in is refused (`TransferMismatch`); paid out, the recipient
    /// bears the fee and the pool's books are exactly the amount out.
    function testAttackFeeOnTransferTokensCannotShortThePool() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        IndexToken(list[0]).setFee(100);
        IndexPools.Step[] memory steps = _one(_step(id, list[0], list[1], 1e18, true));
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.swap(steps, address(this), FAR);
        uint256 storedOut = _stored(id, list[0]);
        steps = _one(_step(id, list[1], list[0], 1e18, true));
        (, uint256[] memory outs) = pools.swap(steps, bob, FAR);
        assertEq(storedOut - _stored(id, list[0]), outs[0], "books moved the amount out");
        assertEq(_balanceOf(list[0], bob), outs[0] - outs[0] / 100, "recipient bore the fee");
        _assertSolvent(list[0], new address[](0));
        _assertSolvent(list[1], new address[](0));
    }
}

/// @notice Inner shares as swap tokens: a step on the inner pool before the steps that move
/// its share, across two outer pools. B's swap fee is earned once in total, by B's holders
/// and through the singleton's position by the outer pools' holders; the shares paid out
/// carry none of it.
contract AuditSwapNestedTest is IndexPoolsNestedWorld {
    uint256 internal idB;
    uint256 internal idA;
    uint256 internal idA2;
    address internal shareB;
    address internal plain;
    address internal plain2;
    address[] internal innerTokens;

    function setUp() public override {
        super.setUp();
        (idB, idA, shareB, plain) = _nestedPair(100_000, 2e23, 2e23);
        innerTokens = pools.tokens(idB);
        plain2 = address(new IndexToken(18));
        IndexToken(plain2).mint(address(this), 1e40);
        IndexToken(plain2).approve(address(pools), type(uint256).max);
        address[] memory listA2 = _pairSorted(shareB, plain2);
        idA2 = _create(listA2, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 3e23;
        amounts[1] = 3e23;
        pools.start(idA2, amounts, 1e24, FAR);
        // Bob already holds B shares, so a payout to him must not earn on the new ones.
        IndexShare(shareB).transfer(bob, 5e22);
    }

    function _steps(bool netZero) internal view returns (IndexPools.Step[] memory steps) {
        steps = new IndexPools.Step[](3);
        steps[0] = _step(idB, innerTokens[0], innerTokens[1], 2000e18);
        steps[1] = _step(idA, plain, shareB, 1000e18);
        steps[2] = _step(idA2, shareB, plain2, netZero ? pools.CHAIN() : 1e20);
    }

    function testAttackShareNetsToZeroAcrossOuterPools() public {
        _runAndConserve(true);
        assertEq(IndexShare(shareB).balanceOf(bob), 5e22, "net zero moves no share");
    }

    function testAttackSharePaidToAHolderAfterAnInnerSwap() public {
        _runAndConserve(false);
        assertGt(IndexShare(shareB).balanceOf(bob), 5e22, "bob was paid shares");
    }

    function _runAndConserve(bool netZero) internal {
        uint256 fee = FixedPointMathLib.mulWadUp(2000e18, FEE);
        uint256 holderFee = fee - fee * 1500 / 10_000;
        pools.swap(_steps(netZero), bob, FAR);
        uint256 total = _earnedIn(idB, innerTokens[0]) + _earnedIn(idA, innerTokens[0])
            + _earnedIn(idA2, innerTokens[0]);
        assertLe(total, holderFee, "B's fee earned more than once");
        assertGe(total + 6, holderFee, "B's fee lost");
        uint256[] memory ids = new uint256[](3);
        ids[0] = idB;
        ids[1] = idA;
        ids[2] = idA2;
        address[] memory holders = new address[](3);
        holders[0] = address(this);
        holders[1] = pools.DEAD();
        holders[2] = bob;
        address[5] memory all = [innerTokens[0], innerTokens[1], shareB, plain, plain2];
        for (uint256 k; k < 5; k++) {
            _assertSolvent(all[k], ids, holders);
        }
    }

    /// Everything pool `id`'s holders earned in `token`: this test, the dead shares and bob.
    function _earnedIn(uint256 id, address token) internal view returns (uint256 sum) {
        uint256 at = _indexOf(nested.feeTokens(id), token);
        sum = pools.earned(id, address(this))[at] + pools.earned(id, pools.DEAD())[at];
        sum += pools.earned(id, bob)[at];
    }
}
