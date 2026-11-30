// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { TreasuryWorld } from "./SzrTreasury.t.sol";
import { SzrTreasury } from "../src/SzrTreasury.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";

/// @dev The constructor's three zero checks. `deployCode` hides the error, so each refusal is
/// compared with a deployment that differs only in the argument.
contract SzrTreasuryConstructorTest is TreasuryWorld {
    function deployWith(bytes calldata args) external {
        vm.deployCode("SzrTreasury.sol:SzrTreasury", args);
    }

    function test_zeroCoreOrPoolManagerOrMetricFactoryIsRefused() public {
        IMetricFactory factory = IMetricFactory(address(metricFactory));
        this.deployWith(abi.encode(core, manager, factory));
        vm.expectRevert();
        this.deployWith(abi.encode(address(0), manager, factory));
        vm.expectRevert();
        this.deployWith(abi.encode(core, address(0), factory));
        vm.expectRevert();
        this.deployWith(abi.encode(core, manager, address(0)));
    }
}
