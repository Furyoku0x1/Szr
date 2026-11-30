// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { AuthoritySetup } from "./HookAuthority.t.sol";
import { Liquidity } from "../src/Liquidity.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { ConfigureArbitrageHook } from "../script/ConfigureArbitrageHook.s.sol";

/// @dev The arbitrage hook's protocol share, on a chain without SZR, reaches the remote
/// treasury once `ConfigureArbitrageHook` runs in authority mode with it as `TREASURY`.
contract RemoteTreasuryHookTest is MarketsWorld, AuthoritySetup {
    function _wethShareRecipient() internal view override returns (address) {
        return address(authority);
    }

    function setUp() public override(MarketsWorld, ArbitrageWorld) {
        MarketsWorld.setUp();
    }

    function _hookLiquidity() internal override returns (Liquidity) {
        return _authorityLiquidity();
    }

    function _setupSzrMarket() internal override {
        _authoritySzrMarket();
    }

    function testTheHooksShareArrivesAtTheRemoteTreasury() public {
        RemoteTreasury remote = RemoteTreasury(
            payable(deployCode(
                    "RemoteTreasury.sol:RemoteTreasury",
                    abi.encode(
                        ISzrLiquidity(address(authority)),
                        manager,
                        address(backing),
                        address(0),
                        address(0x4663),
                        4663
                    )
                ))
        );
        ConfigureArbitrageHook.Config memory plan;
        plan.hook = hook;
        plan.treasury = address(remote);
        plan.swapGasCeiling = 20_000_000;
        new ConfigureArbitrageHook().run(plan);
        vm.prank(team);
        hook.addVenue(id, publicPool);
        uint256 before = backing.balanceOf(address(remote));
        _trade(first, address(coin), 50_000e18);
        uint256 share = backing.balanceOf(address(remote)) - before;
        uint256 kept = backing.balanceOf(treasury);
        assertGt(kept, 0, "the market is paid");
        _assertThirty(share, kept + share);
        assertEq(backing.balanceOf(address(authority)), 0, "none left in the authority");
    }
}
