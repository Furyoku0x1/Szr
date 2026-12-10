// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { DeployRemoteTreasury } from "../script/DeployRemoteTreasury.s.sol";
import { DeployAcrossAdapter } from "../script/DeployAcrossAdapter.s.sol";
import { AcrossAdapter } from "../src/treasury/AcrossAdapter.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexCustodianFees } from "../src/index/periphery/IndexCustodianFees.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";

contract DeployRemoteTreasuryScriptTest is RemoteWorld {
    DeployRemoteTreasury internal script;

    function setUp() public override {
        super.setUp();
        // Built from the artifact: the script carries the creation code of four contracts.
        script =
            DeployRemoteTreasury(deployCode("DeployRemoteTreasury.s.sol:DeployRemoteTreasury"));
    }

    function _run(
        uint256 chainId,
        address auth,
        address pm,
        address wrapped,
        address homeTr,
        address[] memory custodians
    ) internal returns (RemoteTreasury made, IIndexPools madePools, IndexCustodianFees fees) {
        IndexPools deployed;
        (made, deployed, fees) = script.run(
            chainId,
            ISzrLiquidity(auth),
            IPoolManager(pm),
            wrapped,
            IMetricFactory(address(0)),
            homeTr,
            custodians
        );
        madePools = IIndexPools(address(deployed));
    }

    function _assertCollector(IIndexPools on, address custodian, address fees) internal view {
        assertTrue(on.isCustodian(custodian), "custodian");
        (address collector,,) = on.collectorOf(custodian);
        assertEq(collector, fees, "collector");
    }

    function test_deploysThePoolsAndATreasuryThatIsTheirProtocol() public {
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        (RemoteTreasury made, IIndexPools madePools, IndexCustodianFees fees) = _run(
            block.chainid,
            address(authority),
            address(manager),
            address(weth),
            home,
            new address[](0)
        );
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce + 5, "three creations, setPools, treasury");
        assertEq(address(made), vm.computeCreateAddress(DEFAULT_SENDER, nonce + 4));
        assertEq(address(made.authority()), address(authority));
        assertEq(address(made.poolManager()), address(manager));
        assertEq(made.weth(), address(weth));
        assertEq(made.homeTreasury(), home);
        assertEq(made.homeChainId(), 4663);
        assertEq(address(made.metricFactory()), address(0), "Metric is optional");
        assertEq(address(made.pools()), address(madePools));
        assertEq(madePools.protocol(), address(made));
        assertEq(address(madePools.liquidity()), address(authority));
        assertEq(address(fees.pools()), address(madePools));
        _assertCollector(madePools, address(manager), address(fees));
        assertTrue(madePools.aux().code.length != 0);
    }

    function test_eachCustodianGetsTheFeesContractAsCollector() public {
        address[] memory custodians = new address[](2);
        custodians[0] = address(manager);
        custodians[1] = address(authority);
        (, IIndexPools madePools, IndexCustodianFees fees) = _run(
            block.chainid, address(authority), address(manager), address(weth), home, custodians
        );
        _assertCollector(madePools, address(manager), address(fees));
        _assertCollector(madePools, address(authority), address(fees));
    }

    function test_aGivenCustodianListMustIncludeThePoolManager() public {
        address[] memory custodians = new address[](1);
        custodians[0] = address(authority);
        vm.expectRevert(DeployRemoteTreasury.MissingPoolManagerCustodian.selector);
        _run(
            block.chainid, address(authority), address(manager), address(weth), home, custodians
        );
    }

    function test_refusesWhatIsWrong() public {
        uint256 chain = block.chainid;
        address a = address(authority);
        address m = address(manager);
        address w = address(weth);
        address[] memory none = new address[](0);
        vm.expectRevert(DeployRemoteTreasury.WrongChain.selector);
        _run(chain + 1, a, m, w, home, none);
        vm.expectRevert(DeployRemoteTreasury.MissingAuthority.selector);
        _run(chain, address(0xdead), m, w, home, none);
        vm.expectRevert(DeployRemoteTreasury.MissingPoolManager.selector);
        _run(chain, a, address(0xdead), w, home, none);
        vm.expectRevert(DeployRemoteTreasury.MissingWeth.selector);
        _run(chain, a, m, address(0xdead), home, none);
        vm.expectRevert(DeployRemoteTreasury.MissingHomeTreasury.selector);
        _run(chain, a, m, w, address(0), none);
    }

    function test_refusesAPoolManagerOtherThanTheAuthoritys() public {
        // Any contract that is not the authority's pool manager.
        vm.expectRevert(DeployRemoteTreasury.WrongPoolManager.selector);
        _run(
            block.chainid,
            address(authority),
            address(weth),
            address(weth),
            home,
            new address[](0)
        );
    }

    function test_refusesAWethOtherThanTheAuthoritys() public {
        vm.expectRevert(DeployRemoteTreasury.WrongWeth.selector);
        _run(
            block.chainid,
            address(authority),
            address(manager),
            address(manager),
            home,
            new address[](0)
        );
    }

    function test_refusesRobinhoodChain() public {
        vm.chainId(4663);
        vm.expectRevert(DeployRemoteTreasury.HomeChain.selector);
        _run(4663, address(authority), address(manager), address(weth), home, new address[](0));
    }

    function test_readsOnlyItsOwnNames() public {
        vm.setEnv("EXPECTED_CHAIN_ID", vm.toString(block.chainid));
        vm.setEnv("REMOTE_AUTHORITY", vm.toString(address(authority)));
        vm.setEnv("REMOTE_POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("REMOTE_WETH", vm.toString(address(weth)));
        vm.setEnv("REMOTE_HOME_TREASURY", vm.toString(home));
        vm.setEnv("REMOTE_METRIC_FACTORY", "");
        vm.setEnv("REMOTE_INDEX_CUSTODIANS", "");
        vm.setEnv("WETH", vm.toString(address(0xBAD)));
        (RemoteTreasury made, IndexPools madePools,) = script.run();
        assertEq(made.weth(), address(weth));
        assertEq(address(made.metricFactory()), address(0));
        assertEq(madePools.protocol(), address(made));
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
