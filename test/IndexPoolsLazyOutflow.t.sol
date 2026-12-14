// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Pool 1 of a real `IndexPools`, booking swap steps through either today's
/// `_settleBookedStep` or the one at `e2c7333` (`_touch` on both tokens, then
/// `_checkOutflow`), copied below unchanged.
contract LazyOutflowHarness is IndexPools {
    using FixedPointMathLib for uint256;

    constructor(ISzrLiquidity liquidity_, address protocol_, IndexPoolsAux aux_)
        IndexPools(liquidity_, protocol_, aux_, address(0), new address[](0))
    { }

    function seed(uint128 supply, uint128 first, uint128 second) external {
        Pool storage p = pools[1];
        p.supply = supply;
        p.stored[0] = first;
        p.stored[1] = second;
    }

    function setSupply(uint128 supply) external {
        pools[1].supply = supply;
    }

    function setLevel(uint256 index, uint32 window, Level calldata level) external {
        Pool storage p = pools[1];
        p.levelWindows[index] = window;
        p.levels[index] = level;
    }

    function settle(bool old, uint256 indexIn, uint256 amountIn, uint256 amountOut) external {
        Pool storage p = pools[1];
        Quote memory quote = Quote(amountIn, amountOut, 0, 0);
        if (old) {
            _oldSettle(1, p, address(1), indexIn, 1 - indexIn, quote);
        } else {
            _settleBookedStep(1, p, address(1), indexIn, 1 - indexIn, quote);
        }
    }

    function state(uint256 index)
        external
        view
        returns (uint32 window, Level memory level, uint256 balance, uint256 supply)
    {
        Pool storage p = pools[1];
        return (p.levelWindows[index], p.levels[index], p.stored[index], p.supply);
    }

    // ------------------------------------------------ copied from `e2c7333`, renamed

    function _oldSettle(
        uint256 id,
        Pool storage p,
        address tokenIn,
        uint256 indexIn,
        uint256 indexOut,
        Quote memory quote
    ) internal {
        uint256 balanceIn = _readStored(p, indexIn);
        uint256 balanceOut = _readStored(p, indexOut);
        _oldTouch(p, indexIn, balanceIn);
        _oldCheckOutflow(p, balanceOut - quote.amountOut, _oldTouch(p, indexOut, balanceOut));
        _owed[tokenIn] += quote.cut;
        uint256 holderFee = quote.paidFee - quote.cut;
        if (holderFee != 0) {
            p.feesPerShare[indexIn] += holderFee.fullMulDiv(Q128, p.supply);
            _bumpEpoch(id);
        }
        _writeStored(p, indexIn, balanceIn + quote.amountIn - quote.paidFee);
        _writeStored(p, indexOut, balanceOut - quote.amountOut);
    }

    function _oldTouch(Pool storage p, uint256 index, uint256 balance)
        internal
        returns (Level memory level)
    {
        uint32 window;
        (level, window) = _oldLevelNow(p, index, balance);
        if (p.levelWindows[index] != window) {
            p.levelWindows[index] = window;
            p.levels[index] = level;
        }
    }

    function _oldLevelNow(Pool storage p, uint256 index, uint256 balance)
        internal
        view
        returns (Level memory level, uint32 window)
    {
        window = uint32(block.timestamp / _OUTFLOW_WINDOW + 1);
        uint32 storedWindow = p.levelWindows[index];
        level = p.levels[index];
        if (storedWindow == window) return (level, window);
        uint128 supply = p.supply;
        if (uint256(storedWindow) + 1 != uint256(window)) {
            return (Level(uint128(balance), supply, 0, 0), window);
        }
        return (Level(uint128(balance), supply, level.balance, level.supply), window);
    }

    function _oldCheckOutflow(Pool storage p, uint256 newBalance, Level memory level)
        internal
        view
    {
        uint256 supply = p.supply;
        if (_aboveFloor(newBalance, level.balance, level.supply, supply)) return;
        if (level.previousSupply == 0) revert OutflowLimit();
        if (!_aboveFloor(newBalance, level.previousBalance, level.previousSupply, supply)) {
            revert OutflowLimit();
        }
    }
}

/// @notice Gas change B of `docs/specs/index-pools-prelaunch-fixes.md` Part 3: the lazily
/// read outflow level books, reverts and stores exactly what the `e2c7333` path does.
contract IndexPoolsLazyOutflowTest is IndexPoolsWorld {
    uint256 internal constant WINDOW = 24 hours;
    uint256 internal constant START = 1_700_000_000;

    LazyOutflowHarness internal lazy;
    LazyOutflowHarness internal old;
    uint256 internal passes;
    uint256 internal limits;

    function setUp() public override {
        super.setUp();
        vm.warp(START);
        ISzrLiquidity source = ISzrLiquidity(address(liquidity));
        lazy = new LazyOutflowHarness(source, protocol, poolsAux);
        old = new LazyOutflowHarness(source, protocol, poolsAux);
        lazy.seed(1e24, 1e24, 1e24);
        old.seed(1e24, 1e24, 1e24);
    }

    /// Runs one step on both, then checks the outcome and both tokens' stored state match.
    function _both(uint256 indexIn, uint256 amountIn, uint256 amountOut)
        internal
        returns (bool ok, bytes memory reason)
    {
        bytes memory oldReason;
        bool oldOk;
        try lazy.settle(false, indexIn, amountIn, amountOut) {
            ok = true;
        } catch (bytes memory caught) {
            reason = caught;
        }
        try old.settle(true, indexIn, amountIn, amountOut) {
            oldOk = true;
        } catch (bytes memory caught) {
            oldReason = caught;
        }
        assertEq(ok, oldOk, "outcome");
        assertEq(reason, oldReason, "reason");
        _sameState(0);
        _sameState(1);
        if (ok) passes++;
        if (!ok) limits++;
    }

    function _sameState(uint256 index) internal view {
        (uint32 w0, IndexPoolsState.Level memory l0, uint256 b0, uint256 s0) = lazy.state(index);
        (uint32 w1, IndexPoolsState.Level memory l1, uint256 b1, uint256 s1) = old.state(index);
        assertEq(w0, w1, "window");
        assertEq(l0.balance, l1.balance, "level balance");
        assertEq(l0.supply, l1.supply, "level supply");
        assertEq(l0.previousBalance, l1.previousBalance, "previous balance");
        assertEq(l0.previousSupply, l1.previousSupply, "previous supply");
        assertEq(b0, b1, "stored");
        assertEq(s0, s1, "supply");
    }

    function _jump(uint256 r) internal {
        uint256 kind = r % 4;
        uint256 offset = (r >> 8) % WINDOW;
        if (kind == 1) {
            // Somewhere later in the same window.
            uint256 left = WINDOW - 1 - vm.getBlockTimestamp() % WINDOW;
            if (left != 0) vm.warp(vm.getBlockTimestamp() + 1 + offset % left);
        }
        if (kind == 2) vm.warp((vm.getBlockTimestamp() / WINDOW + 1) * WINDOW + offset);
        if (kind == 3) {
            uint256 skipped = 2 + (r >> 40) % 4;
            vm.warp((vm.getBlockTimestamp() / WINDOW + skipped) * WINDOW + offset);
        }
    }

    /// One random step: a time jump, sometimes a supply change, then a booked swap that takes
    /// up to 35% of the outgoing balance.
    function _step(uint256 r) internal {
        _jump(r);
        if ((r >> 64) % 5 == 0) {
            (,,, uint256 supply) = lazy.state(0);
            uint256 next = supply * (80 + (r >> 72) % 41) / 100;
            lazy.setSupply(uint128(next));
            old.setSupply(uint128(next));
        }
        uint256 indexIn = (r >> 96) % 2;
        (,, uint256 balanceIn,) = lazy.state(indexIn);
        (,, uint256 balanceOut,) = lazy.state(1 - indexIn);
        uint256 amountIn = balanceIn * ((r >> 104) % 41) / 100;
        uint256 amountOut = balanceOut * ((r >> 112) % 3501) / 10_000;
        _both(indexIn, amountIn, amountOut);
    }

    function _run(uint256 seed, uint256 steps) internal {
        for (uint256 i; i < steps; i++) {
            _step(uint256(keccak256(abi.encode(seed, i))));
        }
    }

    function testFuzzSameAsOld(uint256 seed) public {
        _run(seed, 24);
    }

    /// Many sequences in one test, so it can show both outcomes were exercised.
    function testSequencesHitBothOutcomes() public {
        for (uint256 seed; seed < 40; seed++) {
            _run(seed, 12);
        }
        assertGt(passes, 0, "passes");
        assertGt(limits, 0, "limits");
    }

    // ---------------------------------------------------------------- fixed floor cases

    function _currentWindow() internal view returns (uint32) {
        return uint32(vm.getBlockTimestamp() / WINDOW + 1);
    }

    /// Token 1 goes out. Its current level is 1000e18 at supply 1e24 and the previous one
    /// `previousBalance` at the same supply, so the current floor is 700e18 and the previous
    /// floor 70% of `previousBalance`. Stored balance 800e18.
    function _setOut(uint32 window, uint128 previousBalance, uint128 previousSupply) internal {
        IndexPoolsState.Level memory level =
            IndexPoolsState.Level(1000e18, 1e24, previousBalance, previousSupply);
        lazy.seed(1e24, 1e24, 800e18);
        old.seed(1e24, 1e24, 800e18);
        lazy.setLevel(1, window, level);
        old.setLevel(1, window, level);
    }

    function _expect(uint256 newBalance, bool passing) internal {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory reason) = _both(0, 1e18, 800e18 - newBalance);
        assertEq(ok, passing, "expected outcome");
        if (!ok) assertEq(bytes4(reason), IndexPoolsState.OutflowLimit.selector, "error");
        vm.revertToState(snap);
    }

    function testCurrentFloorEdges() public {
        _setOut(_currentWindow(), 0, 0);
        _expect(700e18, true);
        _expect(700e18 - 1, false);
    }

    function testPreviousLevelRescues() public {
        _setOut(_currentWindow(), 500e18, 1e24);
        // One wei under the current floor fails it, and the previous level lets it through.
        _expect(700e18 - 1, true);
        _expect(350e18, true);
        _expect(350e18 - 1, false);
    }

    /// The same edges when the stored level is from the window before: the step records a
    /// new level from the stored balance, with the old current level as previous.
    function testNewWindowEdges() public {
        _setOut(_currentWindow() - 1, 0, 0);
        // New level 800e18 (floor 560e18); previous 1000e18 (floor 700e18).
        _expect(560e18, true);
        _expect(560e18 - 1, false);
        _setOut(_currentWindow() - 2, 0, 0);
        _expect(560e18, true);
        _expect(560e18 - 1, false);
    }

    /// Both tokens hold 800e18 and carry a level of 1000e18 with a previous one of 500e18.
    /// Only the windows differ, so the incoming and outgoing tokens are read separately.
    function _setMixed(uint32 windowZero, uint32 windowOne) internal {
        IndexPoolsState.Level memory level = IndexPoolsState.Level(1000e18, 1e24, 500e18, 1e24);
        lazy.seed(1e24, 800e18, 800e18);
        old.seed(1e24, 800e18, 800e18);
        lazy.setLevel(0, windowZero, level);
        old.setLevel(0, windowZero, level);
        lazy.setLevel(1, windowOne, level);
        old.setLevel(1, windowOne, level);
    }

    function _expectMixed(uint256 indexIn, uint256 newBalance, bool passing) internal {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory reason) = _both(indexIn, 1e18, 800e18 - newBalance);
        assertEq(ok, passing, "expected outcome");
        if (!ok) assertEq(bytes4(reason), IndexPoolsState.OutflowLimit.selector, "error");
        vm.revertToState(snap);
    }

    /// Incoming token 0 is on the current window and outgoing token 1 is stale by one window
    /// (previous level kept) or by several (previous level dropped).
    function testInCurrentOutStale() public {
        _setMixed(_currentWindow(), _currentWindow() - 1);
        // Out level becomes 800e18 (floor 560e18); previous 1000e18 (floor 700e18).
        _expectMixed(0, 560e18, true);
        _expectMixed(0, 560e18 - 1, false);
        _setMixed(_currentWindow(), _currentWindow() - 3);
        _expectMixed(0, 560e18, true);
        _expectMixed(0, 560e18 - 1, false);
    }

    /// The mirror: incoming token 1 is current and outgoing token 0 is stale.
    function testInStaleOutCurrent() public {
        // Out level 1000e18 (floor 700e18); previous 500e18 (floor 350e18) rescues below it.
        _setMixed(_currentWindow(), _currentWindow());
        _expectMixed(1, 700e18 - 1, true);
        _expectMixed(1, 350e18 - 1, false);
        // Incoming token 1 stale by one window and by several; outgoing token 0 current.
        _setMixed(_currentWindow(), _currentWindow() - 1);
        _expectMixed(1, 350e18, true);
        _expectMixed(1, 350e18 - 1, false);
        _setMixed(_currentWindow(), _currentWindow() - 3);
        _expectMixed(1, 350e18, true);
        _expectMixed(1, 350e18 - 1, false);
    }
}
