// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";

/// @dev Built with `new`, so that the exact error of each refusal can be checked.
contract RemoteTreasuryConstructorTest is RemoteWorld {
    function _make(address pm, address wrapped, address homeTr, uint256 chain) internal {
        new RemoteTreasury(
            ISzrLiquidity(address(authority)),
            IPoolManager(pm),
            wrapped,
            IMetricFactory(address(0)),
            homeTr,
            chain
        );
    }

    function test_eachZeroIsRefusedWithItsError() public {
        address pm = address(manager);
        address w = address(weth);
        vm.expectRevert(TreasuryRoutes.ZeroAddress.selector);
        _make(address(0), w, home, HOME_CHAIN);
        vm.expectRevert(TreasuryRoutes.ZeroAddress.selector);
        _make(pm, address(0), home, HOME_CHAIN);
        vm.expectRevert(TreasuryRoutes.ZeroAddress.selector);
        _make(pm, w, address(0), HOME_CHAIN);
        vm.expectRevert(RemoteTreasury.ZeroChain.selector);
        _make(pm, w, home, 0);
    }
}
