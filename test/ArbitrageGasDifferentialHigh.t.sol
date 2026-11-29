// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageGasDifferentialTest } from "./ArbitrageGasDifferential.t.sol";
import { TestAsset } from "./utils/TestAsset.sol";

/// @dev The differential gas fuzzer with every token above SZR's address, so SZR is the first
/// token of its pools and the base (WETH) the first of the outside market's.
contract ArbitrageGasDifferentialHighTest is ArbitrageGasDifferentialTest {
    function _newAsset() internal override returns (TestAsset) {
        return _highAsset();
    }

    /// The replays are pinned in the low-address worlds; this contract builds others.
    function testReplay1940FollowCountsAsACoveredCycle() public pure override { }

    function testReplay2128ThreeCyclesAreRequired() public pure override { }

    function testReplay3566ThreeCyclesAreRequired() public pure override { }

    function testReplayE8() public pure override { }
}
