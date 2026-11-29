// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";

/// @dev Makes every account a hooked swap touches cold again, so that a measured swap or
/// `arb` pays first-touch gas as it would on chain: the hook's own allowance caps its
/// searches, and warm accounts left over from setup would hide a shortfall. The five
/// modules sit at fixed addresses (see `ArbitrageDeploy`).
abstract contract ArbitrageCooling is Test {
    function _coolModules() internal {
        string[5] memory names = [
            "ArbitrageSearch.sol:ArbitrageSearch",
            "ArbitrageSearchMany.sol:ArbitrageSearchMany",
            "ArbitrageCycle.sol:ArbitrageCycle",
            "ArbitrageSizer.sol:ArbitrageSizer",
            "ArbitrageAdmin.sol:ArbitrageAdmin"
        ];
        for (uint256 index; index < 5; index++) {
            vm.cool(address(uint160(uint256(keccak256(bytes(names[index]))))));
        }
    }

    function _coolAll(address[] memory accounts) internal {
        _coolModules();
        for (uint256 index; index < accounts.length; index++) {
            vm.cool(accounts[index]);
        }
    }
}
