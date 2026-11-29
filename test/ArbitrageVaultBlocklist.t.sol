// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { VaultWorld } from "./utils/VaultWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { BlockableAsset } from "./ArbitrageClaims.t.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev 28-F-M2 (docs/specs/pre-freeze-fixes-2026-11-28.md, F1): a pair token whose issuer
/// blocklists the vault must not freeze holders' principal. The fees the vault could not take
/// are kept as a pool-manager claim, and `collectHeld` turns them into tokens later.
contract ArbitrageVaultBlocklistTest is VaultWorld {
    function _newAsset() internal override returns (TestAsset) {
        return new BlockableAsset();
    }

    function _block(bool value) internal {
        BlockableAsset(address(coin)).setBlocked(address(vault), value);
    }

    function _claims() internal view returns (uint256) {
        return manager.balanceOf(address(vault), uint256(uint160(address(coin))));
    }

    function _bobDeposits() internal returns (uint256 shares) {
        _seed(2);
        shares = 1e24;
        vm.prank(bob);
        vault.deposit(shares, type(uint256).max, type(uint256).max, block.timestamp);
        // A trade accrues fees in the coin, to be collected by the next call.
        _trade(first, address(coin), 50_000e18);
    }

    function testABlocklistedVaultStillPaysHoldersTheirPrincipal() public {
        uint256 shares = _bobDeposits();
        uint256 coins = coin.balanceOf(bob);
        uint256 weth = backing.balanceOf(bob);
        _block(true);
        vm.prank(bob);
        (uint256 out0, uint256 out1) = vault.withdraw(shares, 0, 0, block.timestamp);
        assertGt(out0 + out1, 0, "the holder's principal came back");
        assertGt(coin.balanceOf(bob) + backing.balanceOf(bob), coins + weth, "and was paid");
        assertGt(_claims(), 0, "the fees the vault could not take are a claim");
        assertEq(_surplus(address(coin)), 0, "and are not in its balance");
    }

    function testHeldFeesBecomeTokensOnceTheBlocklistIsLifted() public {
        uint256 shares = _bobDeposits();
        _block(true);
        vm.prank(bob);
        vault.withdraw(shares, 0, 0, block.timestamp);
        uint256 held = _claims();
        assertGt(held, 0);
        // While the token still refuses, `collectHeld` does nothing and does not revert.
        vault.collectHeld(Currency.wrap(address(coin)));
        assertEq(_claims(), held, "nothing taken while blocked");
        _block(false);
        vault.collectHeld(Currency.wrap(address(coin)));
        assertEq(_claims(), 0, "the claim is burned");
        assertEq(_surplus(address(coin)), held, "and the fees are tokens in the vault");
        vault.harvest();
        assertEq(_surplus(address(coin)), held, "a harvest books them without losing any");
        // With nothing held, it does nothing.
        vault.collectHeld(Currency.wrap(address(coin)));
    }
}
