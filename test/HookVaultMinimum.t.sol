// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { VaultWorld } from "./utils/VaultWorld.sol";
import { IHookVault } from "../src/interfaces/IHookVault.sol";

/// @dev Mutation kills (docs/specs/hook-mutation-kills.md, Group 1, Q16).
contract HookVaultMinimumTest is VaultWorld {
    /// A withdrawal that pays out less of token0 than the minimum asked for reverts.
    function testWithdrawRefusesBelowTheToken0Minimum() public {
        _seed(2);
        (uint256 need0, uint256 need1) = vault.quoteDeposit(1e24);
        vm.startPrank(bob);
        (uint256 paid0,) = vault.deposit(1e24, need0, need1, block.timestamp);
        vm.expectRevert(IHookVault.BelowMinimum.selector);
        vault.withdraw(1e24, paid0, 0, block.timestamp);
        vm.stopPrank();
    }
}
