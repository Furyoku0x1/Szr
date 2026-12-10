// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexCustodianFees } from "../src/index/periphery/IndexCustodianFees.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import { IndexPoolsCustodianWorld } from "./IndexPoolsCustodianKit.t.sol";

/// @notice The team's fee holder (spec `index-custodians-v3.md` F2), deployed as the v4
/// custodian's initial collector.
contract IndexCustodianFeesTest is IndexPoolsCustodianWorld {
    IndexCustodianFees internal fees;
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;

    function setUp() public override {
        super.setUp();
        fees = new IndexCustodianFees();
        _deployPools(_two(address(v4), address(morpho)), _two(address(fees), address(0)));
        nested = INestedIndexPools(address(pools));
        fees.setPools(address(pools));
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 3e23);
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
    }

    function testPullPaysExactlyEarned() public {
        uint256[] memory due = pools.earned(idB, address(v4));
        assertGt(due[0], 0);
        vm.prank(alice);
        uint256[] memory paid = fees.pull(idB, address(v4), bToks);
        assertEq(paid[0], due[0]);
        assertEq(ERC20(bToks[0]).balanceOf(address(fees)), due[0]);
        assertEq(pools.earned(idB, address(v4))[0], 0);
    }

    function testOnlyManagerSends() public {
        fees.pull(idB, address(v4), bToks);
        uint256 held = ERC20(bToks[0]).balanceOf(address(fees));
        vm.prank(alice);
        vm.expectRevert(IndexCustodianFees.NotManager.selector);
        fees.send(bToks[0], alice, held);
        vm.expectRevert(IndexCustodianFees.InvalidRecipient.selector);
        fees.send(bToks[0], address(0), held);
        fees.send(bToks[0], bob, held);
        assertEq(ERC20(bToks[0]).balanceOf(bob), held);
        assertEq(ERC20(bToks[0]).balanceOf(address(fees)), 0);
    }

    function testSetPoolsOnceByDeployer() public {
        vm.expectRevert(IndexCustodianFees.PoolsAlreadySet.selector);
        fees.setPools(address(pools));
        IndexCustodianFees fresh = new IndexCustodianFees();
        vm.expectRevert(IndexCustodianFees.PoolsNotSet.selector);
        fresh.pull(idB, address(v4), bToks);
        vm.expectRevert(IndexCustodianFees.PoolsNotSet.selector);
        fresh.collectOwn(idB, bToks);
        vm.expectRevert(IndexCustodianFees.PoolsNotSet.selector);
        fresh.send(bToks[0], bob, 0);
        vm.prank(alice);
        vm.expectRevert(IndexCustodianFees.NotDeployer.selector);
        fresh.setPools(address(pools));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(0));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(alice);
        // Code that is not a pools contract, the contract itself, and a zero liquidity.
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(v4));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(fresh));
        vm.mockCall(address(v4), abi.encodeWithSignature("liquidity()"), abi.encode(address(0)));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(v4));
        vm.clearMockedCalls();
        // A non-zero `liquidity()` whose module has no `manager()`, or a zero manager.
        address noManager = address(new IndexToken(18));
        vm.mockCall(address(v4), abi.encodeWithSignature("liquidity()"), abi.encode(noManager));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(v4));
        vm.mockCall(noManager, abi.encodeWithSignature("manager()"), abi.encode(address(0)));
        vm.expectRevert(IndexCustodianFees.InvalidPools.selector);
        fresh.setPools(address(v4));
        vm.clearMockedCalls();
        fresh.setPools(address(pools));
        assertEq(address(fresh.pools()), address(pools));
    }

    /// A share fee token the contract collects earns fees of its own, which `collectOwn` takes.
    function testShareFeeTokenEarnsAndCollectOwnCollects() public {
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(sB).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(sB, plain);
        uint256 idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        pools.start(idA, amounts, 1e24, FAR);
        _seed(idA, address(v4), 5e23);
        // A fee paid in S_B on A, half of it the custodian's.
        _swapSingle(idA, sB, plain, 1e21, true);
        fees.pull(idA, address(v4), _one(sB));
        uint256 heldShares = ERC20(sB).balanceOf(address(fees));
        assertGt(heldShares, 0);
        _swapSingle(idB, bToks[1], bToks[0], 1e21, true);
        uint256 own = pools.earned(idB, address(fees))[1];
        assertGt(own, 0);
        uint256[] memory paid = fees.collectOwn(idB, bToks);
        assertEq(paid[1], own);
        assertEq(ERC20(bToks[1]).balanceOf(address(fees)), own);
    }

    function testCustodianWithCollectorCannotBeGivenBackUntilRevoked() public {
        vm.expectRevert(IndexPoolsState.CollectorActive.selector);
        pools.giveBack(idB, address(v4), bToks);
        pools.revokeCollector(address(v4));
        uint256 due = pools.earned(idB, address(v4))[0];
        pools.giveBack(idB, address(v4), bToks);
        assertEq(pools.unreleased(idB, bToks[0]), due);
        vm.expectRevert(IndexPoolsState.NotCollector.selector);
        fees.pull(idB, address(v4), bToks);
    }
}
