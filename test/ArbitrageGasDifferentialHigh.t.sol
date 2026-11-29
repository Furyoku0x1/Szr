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
}
