// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { ArbitrageReference } from "./utils/ArbitrageReference.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ArbitrageCooling } from "./utils/ArbitrageCooling.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev What P6 needs from a world (docs/specs/hook-logic-properties.md): small worlds with
/// full-range pools, a way to open a gap while the market is switched off, and a count of
/// what the hook captured, read from its events.
abstract contract ReferenceWorld is MarketsWorld, ArbitrageCooling {
    /// Addresses for tokens that must sort below WETH, which is a contract address.
    uint160 internal lows;

    function _coin(bool below) internal returns (TestAsset made) {
        if (below) {
            made = TestAsset(address(0x5000 + ++lows));
            deployCodeTo("TestAsset.sol:TestAsset", address(made));
        } else {
            made = _highAsset();
        }
        _approve(made);
    }

    /// A pool of the outside market with its own full-range liquidity.
    function _made(address one, address other, uint24 fee, uint256 units)
        internal
        returns (PoolKey memory pool)
    {
        pool = _pair(one, other, fee, address(hook));
        vm.prank(team);
        hook.createPool(id, pool, uint160(1 << 96));
        _provide(pool, units);
    }

    /// Every account the measured action touches goes cold again.
    function _coolWorld(address extra) internal {
        address[] memory accounts = new address[](9);
        accounts[0] = address(hook);
        accounts[1] = address(manager);
        accounts[2] = address(core);
        accounts[3] = address(swapper);
        accounts[4] = address(locker);
        accounts[5] = address(backing);
        accounts[6] = address(szr);
        accounts[7] = address(usd);
        accounts[8] = extra;
        _coolAll(accounts);
    }

    function _outsideOff() internal {
        vm.prank(team);
        hook.setLimits(id, address(backing), 0, 1e15, 1.0001e18);
    }

    function _szrOff() internal {
        hook.setLimits(1, address(szr), 0, 10e18, 1.0001e18);
    }

    function _szrOn() internal {
        uint256 needed = hook.minimumGasLimit(1);
        hook.setLimits(
            1, address(szr), uint32(needed > 8_000_000 ? needed : 8_000_000), 10e18, 1.0001e18
        );
    }

    /// What the outside market paid out in `asset`, which is all it earned in it.
    function _paidIn(Vm.Log[] memory logs, address asset) internal view returns (uint256 sum) {
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter != address(hook)) continue;
            if (entry.topics[0] != ArbitrageLogic.ProfitPaid.selector) continue;
            if (uint256(entry.topics[1]) != id) continue;
            if (address(uint160(uint256(entry.topics[2]))) != asset) continue;
            (uint256 amount,) = abi.decode(entry.data, (uint256, uint256));
            sum += amount;
        }
    }

    /// What the hook retired as SZR: SZR's market earns in nothing else.
    function _retired(Vm.Log[] memory logs) internal view returns (uint256 sum) {
        for (uint256 index; index < logs.length; index++) {
            Vm.Log memory entry = logs[index];
            if (entry.emitter != address(core)) continue;
            if (entry.topics[0] != SzrCore.SzrDonated.selector) continue;
            if (entry.topics[1] != bytes32(uint256(uint160(address(hook))))) continue;
            sum += abi.decode(entry.data, (uint256));
        }
    }

    function _legs2(PoolKey memory one, address start, PoolKey memory two, address middle)
        internal
        view
        returns (ArbitrageReference.Leg[] memory legs)
    {
        legs = new ArbitrageReference.Leg[](2);
        legs[0] = ArbitrageReference.legOf(manager, one, start);
        legs[1] = ArbitrageReference.legOf(manager, two, middle);
    }

    /// P6: the hook took at least 95% of the optimum, and an account when under 90%. Where
    /// the reference is the whole truth, more than the optimum means the reference is wrong.
    function _assertNear(uint256 captured, uint256 optimum, string memory what) internal pure {
        if (captured * 100 < optimum * 90) {
            console2.log(what, "UNDER 90%: captured", captured);
            console2.log("optimum", optimum);
        }
        assertGe(captured * 100, optimum * 95, what);
    }
}

/// @dev P6 in the outside market: the swapped pool against one venue of the same pair.
contract ArbitrageReferenceTest is ReferenceWorld {
    /// Both pools hold WETH and a coin, so the cycle starts and ends in WETH. A sale into
    /// the first pool leaves the coin cheap there, a purchase leaves it dear.
    function testFuzzTwoPoolsOutside(
        bool below,
        bool buyCoin,
        bool viaSwap,
        uint256 feeOne,
        uint256 feeTwo,
        uint256 unitsOne,
        uint256 unitsTwo,
        uint256 movePips
    ) public {
        (uint256 captured, uint256 optimum) = _pairCase(
            below, buyCoin, viaSwap, feeOne, feeTwo, unitsOne, unitsTwo, movePips
        );
        if (optimum == 0) return;
        _assertNear(captured, optimum, "outside pair");
    }

    /// The same cases from a fixed walk, so that the run says how many gaps it measured and
    /// how near the worst came, which a passing fuzz run does not.
    function testSweepTwoPoolsOutside() public {
        uint256 ran;
        uint256 worst = 1000;
        uint256 top;
        for (uint256 seed; seed < 40; seed++) {
            uint256 snapshot = vm.snapshotState();
            (uint256 captured, uint256 optimum) = _pairCase(
                seed % 2 == 0,
                seed % 3 == 0,
                seed % 5 == 0,
                uint256(keccak256(abi.encode(seed, 1))),
                uint256(keccak256(abi.encode(seed, 2))),
                uint256(keccak256(abi.encode(seed, 3))),
                uint256(keccak256(abi.encode(seed, 4))),
                uint256(keccak256(abi.encode(seed, 5)))
            );
            vm.revertToState(snapshot);
            if (optimum == 0) continue;
            ran++;
            uint256 per = captured * 1000 / optimum;
            if (per < worst) worst = per;
            if (per < 950) console2.log("pair seed under 95%", seed, per);
            if (per > top) top = per;
        }
        console2.log("two-pool cases measured", ran, "worst per mille", worst);
        console2.log("best per mille", top);
        // The reference is the optimum here, so the hook cannot beat it by more than rounding.
        assertLe(top, 1005, "the reference is not an upper bound");
        assertGt(ran, 20, "the sweep measured gaps");
        assertGe(worst, 950, "P6 outside pair");
    }

    /// Zero for the optimum when the gap is too small to measure.
    function _pairCase(
        bool below,
        bool buyCoin,
        bool viaSwap,
        uint256 feeOne,
        uint256 feeTwo,
        uint256 unitsOne,
        uint256 unitsTwo,
        uint256 movePips
    ) internal returns (uint256 captured, uint256 optimum) {
        feeOne = bound(feeOne, 100, 10_000);
        feeTwo = bound(feeTwo, 100, 10_000);
        if (feeTwo == feeOne) feeTwo += 1;
        unitsOne = bound(unitsOne, 300_000e18, 5_000_000e18);
        unitsTwo = bound(unitsTwo, 300_000e18, 5_000_000e18);
        movePips = bound(movePips, 3_000, 300_000);
        TestAsset token = _coin(below);
        PoolKey memory one = _made(address(backing), address(token), uint24(feeOne), unitsOne);
        PoolKey memory two = _made(address(backing), address(token), uint24(feeTwo), unitsTwo);
        _lead(address(backing), address(token), _list(_id(one), _id(two)));
        _outsideOff();
        _trade(one, buyCoin ? address(backing) : address(token), unitsOne * movePips / 1e6);
        optimum = _optimum(one, two, address(token));
        _limits(address(backing), 1e15);
        // Under a hundred times the market's minimum the hook rightly lets a gap be.
        if (optimum < 1e17) return (0, 0);
        vm.recordLogs();
        _coolWorld(address(token));
        if (viaSwap) {
            _trade(one, address(backing), 1e9);
        } else {
            hook.arb(_id(one));
        }
        captured = _paidIn(vm.getRecordedLogs(), address(backing));
    }

    function _net(ArbitrageReference.Leg[] memory legs, uint256 size)
        internal
        pure
        returns (uint256)
    {
        uint256 out = ArbitrageReference.run(legs, size);
        return out > size ? out - size : 0;
    }

    function _optimum(PoolKey memory one, PoolKey memory two, address token)
        internal
        view
        returns (uint256 optimum)
    {
        (, uint256 forward) = ArbitrageReference.best(_legs2(one, address(backing), two, token));
        (, uint256 backward) =
            ArbitrageReference.best(_legs2(two, address(backing), one, token));
        optimum = forward > backward ? forward : backward;
    }

    /// A scripted case, so the reference has one answer a reader can check by hand: equal
    /// pools at the same price and fee, one pushed away. The cycle's best size makes the two
    /// pools' marginal prices meet.
    function testReferenceSizeEqualisesPrices() public {
        TestAsset token = _coin(false);
        PoolKey memory one = _made(address(backing), address(token), 3_000, 1_000_000e18);
        PoolKey memory two = _made(address(backing), address(token), 500, 1_000_000e18);
        _lead(address(backing), address(token), _list(_id(one), _id(two)));
        _outsideOff();
        _trade(one, address(backing), 100_000e18);
        ArbitrageReference.Leg[] memory legs =
            _legs2(two, address(backing), one, address(token));
        (uint256 size, uint256 profit) = ArbitrageReference.best(legs);
        assertGt(size, 0, "a gap");
        assertGt(profit, 0, "paying");
        // Neither a smaller nor a larger size beats it by more than rounding.
        assertEq(ArbitrageReference.run(legs, size), size + profit, "run agrees");
        assertLe(_net(legs, size * 99 / 100), profit, "smaller is not better");
        assertLe(_net(legs, size * 101 / 100), profit, "larger is not better");
    }
}
