// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { DeployRemoteTreasury } from "../script/DeployRemoteTreasury.s.sol";
import { DeployAcrossAdapter } from "../script/DeployAcrossAdapter.s.sol";
import { AcrossAdapter } from "../src/treasury/AcrossAdapter.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";

contract DeployRemoteTreasuryScriptTest is RemoteWorld {
    DeployRemoteTreasury internal script;

    function setUp() public override {
        super.setUp();
        // Built from the artifact: the script carries the treasury's creation code.
        script =
            DeployRemoteTreasury(deployCode("DeployRemoteTreasury.s.sol:DeployRemoteTreasury"));
    }

    function _run(uint256 chainId, address auth, address pm, address wrapped, address homeTr)
        internal
        returns (RemoteTreasury)
    {
        return script.run(
            chainId,
            ISzrLiquidity(auth),
            IPoolManager(pm),
            wrapped,
            IMetricFactory(address(0)),
            homeTr
        );
    }

    function test_deploysATreasuryForTheAuthority() public {
        RemoteTreasury made =
            _run(block.chainid, address(authority), address(manager), address(weth), home);
        assertEq(address(made.authority()), address(authority));
        assertEq(address(made.poolManager()), address(manager));
        assertEq(made.weth(), address(weth));
        assertEq(made.homeTreasury(), home);
        assertEq(made.homeChainId(), 4663);
        assertEq(address(made.metricFactory()), address(0), "Metric is optional");
        assertEq(made.indexFactory().protocol(), address(made));
    }

    function test_refusesWhatIsWrong() public {
        uint256 chain = block.chainid;
        address a = address(authority);
        address m = address(manager);
        address w = address(weth);
        vm.expectRevert(DeployRemoteTreasury.WrongChain.selector);
        _run(chain + 1, a, m, w, home);
        vm.expectRevert(DeployRemoteTreasury.MissingAuthority.selector);
        _run(chain, address(0xdead), m, w, home);
        vm.expectRevert(DeployRemoteTreasury.MissingPoolManager.selector);
        _run(chain, a, address(0xdead), w, home);
        vm.expectRevert(DeployRemoteTreasury.MissingWeth.selector);
        _run(chain, a, m, address(0xdead), home);
        vm.expectRevert(DeployRemoteTreasury.MissingHomeTreasury.selector);
        _run(chain, a, m, w, address(0));
    }

    function test_refusesRobinhoodChain() public {
        vm.chainId(4663);
        vm.expectRevert(DeployRemoteTreasury.HomeChain.selector);
        _run(4663, address(authority), address(manager), address(weth), home);
    }

    function test_readsOnlyItsOwnNames() public {
        vm.setEnv("EXPECTED_CHAIN_ID", vm.toString(block.chainid));
        vm.setEnv("REMOTE_AUTHORITY", vm.toString(address(authority)));
        vm.setEnv("REMOTE_POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("REMOTE_WETH", vm.toString(address(weth)));
        vm.setEnv("REMOTE_HOME_TREASURY", vm.toString(home));
        vm.setEnv("REMOTE_METRIC_FACTORY", "");
        vm.setEnv("WETH", vm.toString(address(0xBAD)));
        RemoteTreasury made = script.run();
        assertEq(made.weth(), address(weth));
        assertEq(address(made.metricFactory()), address(0));
        vm.setEnv("WETH", "");
    }

    function test_acrossScript() public {
        DeployAcrossAdapter across = new DeployAcrossAdapter();
        AcrossAdapter made = across.run(address(weth));
        assertEq(made.spokePool(), address(weth));
        vm.expectRevert(DeployAcrossAdapter.MissingSpokePool.selector);
        across.run(address(0xdead));
        vm.setEnv("REMOTE_SPOKE_POOL", vm.toString(address(weth)));
        assertEq(across.run().spokePool(), address(weth));
    }
}
