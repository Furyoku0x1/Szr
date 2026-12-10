// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { AuthoritySetup } from "./HookAuthority.t.sol";
import { RemoteTreasuryMaker } from "./utils/RemoteWorld.sol";
import { Liquidity } from "../src/Liquidity.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { ITreasuryPools } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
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
        ISzrLiquidity auth = ISzrLiquidity(address(authority));
        RemoteTreasuryMaker remoteMaker =
            RemoteTreasuryMaker(deployCode("RemoteWorld.sol:RemoteTreasuryMaker"));
        address[] memory none = new address[](0);
        address predicted =
            vm.computeCreateAddress(address(remoteMaker), vm.getNonce(address(remoteMaker)));
        address aux =
            deployCode("IndexPoolsAux.sol:IndexPoolsAux", abi.encode(auth, predicted, none));
        address madePools = deployCode(
            "IndexPools.sol:IndexPools", abi.encode(auth, predicted, aux, none, none)
        );
        RemoteTreasury remote = remoteMaker.make(
            auth,
            manager,
            address(backing),
            IMetricFactory(address(0)),
            ITreasuryPools(madePools),
            address(0x4663),
            4663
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
