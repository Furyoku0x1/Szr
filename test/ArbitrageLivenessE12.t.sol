// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageBenchPriceBase } from "./ArbitrageBenchPrice.t.sol";
import { LivenessHandler } from "./ArbitrageLivenessInvariant.t.sol";
import { PoolId } from "v4-core/types/PoolId.sol";

/// @dev E12 (docs/specs/hook-bench-price.md, Phase 4): the liveness handler tags a residual
/// that a sticky bench hid as BENCH (E12) and does not count it as a failure. The world is the
/// dust-sale one: a 1 SZR sale makes the pair's bench sticky, so the large sale's backrun is
/// hidden until `BENCH_TIME` lapses, and the handler's `arb` after the warp finds it.
contract ArbitrageLivenessE12Test is ArbitrageBenchPriceBase {
    function _sticky() internal view returns (bool) {
        for (uint256 kind; kind < 4; kind++) {
            bytes32 venue = kind < 2 ? bytes32(0) : _id(mainPool);
            bytes32 pair = keccak256(
                abi.encode(uint256(1), address(szr), _id(focus), venue, kind % 2 == 0)
            );
            uint256 word =
                uint256(vm.load(address(hook), keccak256(abi.encode(pair, uint256(15)))));
            if ((word >> 64) & (1 << 190) != 0) return true;
        }
        return false;
    }

    function testAStickyBenchIsTaggedE12AndDoesNotFail() public {
        _scale(17);
        _untrack(usdPool);
        _world(5e22 * 17, 4.5e23 * 17);
        LivenessHandler handler = LivenessHandler(
            deployCode(
                "ArbitrageLivenessInvariant.t.sol:LivenessHandler",
                abi.encode(hook, swapper, uint256(1))
            )
        );
        handler.addPool(mainPool);
        handler.addPool(focus);
        handler.addHooked(focus, 1);
        handler.addAsset(address(szr));
        handler.addAsset(address(backing));
        handler.addAsset(address(usd));
        szr.transfer(address(handler), szr.balanceOf(address(this)));
        bool zeroForOne = address(szr) < address(usd);
        vm.warp(block.timestamp + 12);
        handler.swapFull(0, zeroForOne, 1e18);
        vm.warp(block.timestamp + 12);
        // The dust sale left a sticky bench (bit 190 of the gap), on Core or on the main pool.
        assertTrue(_sticky(), "the dust sale left a sticky bench");
        handler.swapFull(0, zeroForOne, 8e20 * 17);
        assertGt(handler.p3BenchE12(), 0, "tagged E12");
        assertEq(handler.p3BenchArb(), 0, "and not a failure");
    }
}
