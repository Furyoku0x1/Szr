// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsCustodianWorld, MockV4Custodian } from "./IndexPoolsCustodianKit.t.sol";

/// @notice Custodians and collectors (spec `index-custodians-v3.md` A1-A4, E6, E7, F1).
contract IndexPoolsCustodianTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;
    address internal collector = makeAddr("collector");

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 2e23);
        _seed(idB, alice, 2e23);
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
        _swapSingle(idB, bToks[1], bToks[0], 1e21, true);
    }

    // ---------------------------------------------------------------- 1. transfers

    function testTransferToAndFromCustodianMovesNoFees() public {
        uint256[] memory a0 = pools.earned(idB, alice);
        uint256[] memory v0 = pools.earned(idB, address(v4));
        assertGt(a0[0], 0);
        assertGt(v0[0], 0);
        vm.prank(alice);
        IndexShare(sB).transfer(address(v4), 1e23);
        _assertSame(pools.earned(idB, alice), a0);
        _assertSame(pools.earned(idB, address(v4)), v0);
        v4.take(sB, alice, 5e22);
        _assertSame(pools.earned(idB, alice), a0);
        _assertSame(pools.earned(idB, address(v4)), v0);
        // Both settled at their old balances: the next fee splits by the new ones.
        assertEq(ERC20(sB).balanceOf(alice), 1.5e23);
        assertEq(ERC20(sB).balanceOf(address(v4)), 2.5e23);
    }

    function testNormalTransferStillMovesFees() public {
        uint256[] memory a0 = pools.earned(idB, alice);
        uint256[] memory b0 = pools.earned(idB, bob);
        vm.prank(alice);
        IndexShare(sB).transfer(bob, 5e22);
        uint256[] memory a1 = pools.earned(idB, alice);
        uint256[] memory b1 = pools.earned(idB, bob);
        for (uint256 i; i < 2; i++) {
            uint256 moved = a0[i] * 5e22 / 2e23;
            assertEq(a1[i], a0[i] - moved, "sender keeps the rest");
            assertEq(b1[i], b0[i] + moved, "receiver gets the proportion");
        }
    }

    function _assertSame(uint256[] memory a, uint256[] memory b) internal pure {
        assertEq(a.length, b.length);
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i]);
        }
    }

    // ---------------------------------------------------------------- 2. collectors

    function testCustodianCannotCollect() public {
        vm.prank(address(v4));
        vm.expectRevert(IndexPoolsState.CustodianCollect.selector);
        pools.collect(idB, bToks);
    }

    function testCollectForPaysCollectorExactlyEarned() public {
        _activate(address(v4), collector);
        uint256[] memory due = pools.earned(idB, address(v4));
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.NotCollector.selector);
        pools.collectFor(idB, address(v4), bToks);
        vm.prank(collector);
        uint256[] memory paid = pools.collectFor(idB, address(v4), bToks);
        for (uint256 i; i < 2; i++) {
            assertEq(paid[i], due[i]);
            assertEq(ERC20(bToks[i]).balanceOf(collector), due[i]);
            assertEq(ERC20(bToks[i]).balanceOf(address(v4)), 0);
        }
        _assertSame(pools.earned(idB, address(v4)), new uint256[](2));
        // The other custodian has no collector.
        vm.prank(collector);
        vm.expectRevert(IndexPoolsState.NotCollector.selector);
        pools.collectFor(idB, address(morpho), bToks);
        vm.prank(collector);
        vm.expectRevert(IndexPoolsState.NotCollector.selector);
        pools.collectFor(idB, alice, bToks);
    }

    function testCollectorDelayBoundary() public {
        pools.proposeCollector(address(v4), collector);
        (address active, address pending, uint256 activeAt) = pools.collectorOf(address(v4));
        assertEq(active, address(0));
        assertEq(pending, collector);
        assertEq(activeAt, block.timestamp + 7 days);
        vm.warp(activeAt - 1);
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(address(v4));
        vm.warp(activeAt);
        vm.prank(alice);
        pools.activateCollector(address(v4));
        (active, pending, activeAt) = pools.collectorOf(address(v4));
        assertEq(active, collector);
        assertEq(pending, address(0), "activate clears pending");
        assertEq(activeAt, 0);
    }

    function testProposalOverwritesAndCancel() public {
        address other = makeAddr("other");
        pools.proposeCollector(address(v4), collector);
        vm.warp(block.timestamp + 6 days);
        pools.proposeCollector(address(v4), other);
        (, address pending, uint256 activeAt) = pools.collectorOf(address(v4));
        assertEq(pending, other);
        assertEq(activeAt, block.timestamp + 7 days, "the delay restarts");
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(address(v4));
        pools.cancelCollector(address(v4));
        (, pending, activeAt) = pools.collectorOf(address(v4));
        assertEq(pending, address(0));
        assertEq(activeAt, 0);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(address(v4));
    }

    function testRevokeIsInstantAndCannotBeUndoneWithoutDelay() public {
        _activate(address(v4), collector);
        pools.revokeCollector(address(v4));
        (address active,,) = pools.collectorOf(address(v4));
        assertEq(active, address(0));
        vm.prank(collector);
        vm.expectRevert(IndexPoolsState.NotCollector.selector);
        pools.collectFor(idB, address(v4), bToks);
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(address(v4));
        // A pending one survives a revoke and keeps its own delay.
        pools.proposeCollector(address(v4), collector);
        _activate(address(v4), collector);
        pools.proposeCollector(address(v4), makeAddr("next"));
        pools.revokeCollector(address(v4));
        (address a, address p,) = pools.collectorOf(address(v4));
        assertEq(a, address(0));
        assertEq(p, makeAddr("next"));
    }

    function testCollectorAdminRefusals() public {
        vm.startPrank(alice);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.proposeCollector(address(v4), collector);
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.cancelCollector(address(v4));
        vm.expectRevert(IndexPoolsState.NotManager.selector);
        pools.revokeCollector(address(v4));
        vm.stopPrank();
        vm.expectRevert(IndexPoolsState.NotCustodian.selector);
        pools.proposeCollector(alice, collector);
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        pools.proposeCollector(address(v4), address(0));
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        pools.proposeCollector(address(v4), address(morpho));
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        pools.proposeCollector(address(v4), address(pools));
        address module = pools.aux();
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        pools.proposeCollector(address(v4), module);
        // The lifecycle refuses an address that is not a custodian.
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(alice);
        vm.expectRevert(IndexPoolsState.NotCustodian.selector);
        pools.cancelCollector(alice);
        vm.expectRevert(IndexPoolsState.NotCustodian.selector);
        pools.revokeCollector(alice);
    }

    function _activate(address custodian, address who) internal {
        pools.proposeCollector(custodian, who);
        (,, uint256 activeAt) = pools.collectorOf(custodian);
        vm.warp(activeAt);
        pools.activateCollector(custodian);
    }

    // ---------------------------------------------------------------- 6. construction

    function testIsCustodian() public view {
        assertTrue(pools.isCustodian(address(v4)));
        assertTrue(pools.isCustodian(address(morpho)));
        assertFalse(pools.isCustodian(address(0)));
        assertFalse(pools.isCustodian(alice));
        assertFalse(pools.isCustodian(address(pools)));
    }

    function testDefaultDeploymentHasNoCustodian() public {
        _deployPools(_none(), _none());
        assertFalse(pools.isCustodian(address(0)));
        assertFalse(pools.isCustodian(address(v4)));
    }

    function testConstructorRefusals() public {
        address c3 = address(new MockV4Custodian());
        address c4 = address(new MockV4Custodian());
        address c5 = address(new MockV4Custodian());
        address[] memory five = new address[](5);
        five[0] = address(v4);
        five[1] = address(morpho);
        five[2] = c3;
        five[3] = c4;
        five[4] = c5;
        _refuseAux(five);
        _refuseAux(_two(address(v4), address(0)));
        _refuseAux(_two(address(v4), address(v4)));
        _refuseAux(_one(alice));
        // The protocol, when it has code, and the module itself.
        vm.expectRevert(IndexPoolsState.InvalidCustodian.selector);
        new IndexPoolsAux(ISzrLiquidity(address(liquidity)), address(v4), _one(address(v4)));
        address nextAux = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        _refuseAux(_one(nextAux));
        // Four is the most.
        address[] memory four = new address[](4);
        for (uint256 i; i < 4; i++) {
            four[i] = five[i];
        }
        _deployPools(four, new address[](4));
        for (uint256 i; i < 4; i++) {
            assertTrue(pools.isCustodian(four[i]));
        }
        assertFalse(pools.isCustodian(c5));
        assertFalse(pools.isCustodian(address(0)));
    }

    function testMainRefusesOwnAddressAndMismatchedModule() public {
        address[] memory list = _one(address(v4));
        IndexPoolsAux aux = new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, list);
        // The handshake compares the custodian list.
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(ISzrLiquidity(address(liquidity)), protocol, aux, _none(), _none());
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            aux,
            _one(address(morpho)),
            _one(address(0))
        );
        address nextMain = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(IndexPoolsState.InvalidCustodian.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, aux, _one(nextMain), _one(address(0))
        );
        IndexPools ok = new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, aux, list, _one(address(0))
        );
        assertTrue(ok.isCustodian(address(v4)));
    }

    function _refuseAux(address[] memory list) internal {
        vm.expectRevert(IndexPoolsState.InvalidCustodian.selector);
        new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, list);
    }

    // ---------------------------------------------------------------- F1. initial collectors

    function testInitialCollectorIsActiveAtOnce() public {
        _deployPools(_two(address(v4), address(morpho)), _two(collector, address(0)));
        (address active, address pending, uint256 activeAt) = pools.collectorOf(address(v4));
        assertEq(active, collector);
        assertEq(pending, address(0));
        assertEq(activeAt, 0);
        (active,,) = pools.collectorOf(address(morpho));
        assertEq(active, address(0), "a zero entry is no collector");
        // Replacement still needs the delay.
        address next = makeAddr("next");
        pools.proposeCollector(address(v4), next);
        vm.expectRevert(IndexPoolsState.CollectorNotReady.selector);
        pools.activateCollector(address(v4));
        vm.warp(block.timestamp + 7 days);
        pools.activateCollector(address(v4));
        (active,,) = pools.collectorOf(address(v4));
        assertEq(active, next);
    }

    function testInitialCollectorCollectsAndZeroEntryGivesBack() public {
        _deployPools(_two(address(v4), address(morpho)), _two(collector, address(0)));
        (uint256 id, address[] memory list) = _plainForActor();
        _seed(id, address(v4), 1e23);
        _seed(id, address(morpho), 1e23);
        _swapSingle(id, list[0], list[1], 1e21, true);
        uint256 due = _earnedOf(id, address(v4), 0);
        vm.prank(collector);
        pools.collectFor(id, address(v4), list);
        assertEq(ERC20(list[0]).balanceOf(collector), due);
        vm.expectRevert(IndexPoolsState.CollectorActive.selector);
        pools.giveBack(id, address(v4), list);
        uint256 morphoDue = _earnedOf(id, address(morpho), 0);
        pools.giveBack(id, address(morpho), list);
        assertEq(pools.unreleased(id, list[0]), morphoDue);
    }

    function testInitialCollectorRefusals() public {
        address[] memory custodians = _two(address(v4), address(morpho));
        vm.prank(makeAddr("auxDeployer"));
        IndexPoolsAux aux =
            new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, custodians);
        vm.expectRevert(IndexPoolsState.LengthMismatch.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)), protocol, aux, custodians, _one(collector)
        );
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            aux,
            custodians,
            _two(address(morpho), address(0))
        );
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            aux,
            custodians,
            _two(address(0), address(aux))
        );
        address nextMain = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(IndexPoolsState.InvalidCollector.selector);
        new IndexPools(
            ISzrLiquidity(address(liquidity)),
            protocol,
            aux,
            custodians,
            _two(address(0), nextMain)
        );
    }

    /// `Collected` from `collectFor` names the custodian as the holder.
    function testCollectedEventNamesCustodian() public {
        _activate(address(v4), collector);
        uint256 due = pools.earned(idB, address(v4))[0];
        vm.expectEmit(true, true, true, true, address(pools));
        emit IndexPoolsState.Collected(idB, address(v4), bToks[0], due);
        vm.prank(collector);
        pools.collectFor(idB, address(v4), bToks);
    }

    /// A zero initial collector emits no `CollectorActivated`.
    function testZeroInitialCollectorEmitsNothing() public {
        vm.recordLogs();
        _deployPools(_two(address(v4), address(morpho)), _two(collector, address(0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IndexPoolsState.CollectorActivated.selector) n++;
        }
        assertEq(n, 1);
    }

    /// The handshake compares the fourth custodian too.
    function testHandshakeComparesFourthCustodian() public {
        address[] memory a = new address[](4);
        address[] memory b = new address[](4);
        for (uint256 i; i < 4; i++) {
            a[i] = address(new MockV4Custodian());
            b[i] = a[i];
        }
        b[3] = address(new MockV4Custodian());
        IndexPoolsAux aux = new IndexPoolsAux(ISzrLiquidity(address(liquidity)), protocol, a);
        vm.expectRevert(IndexPoolsState.WrongModule.selector);
        new IndexPools(ISzrLiquidity(address(liquidity)), protocol, aux, b, new address[](4));
        new IndexPools(ISzrLiquidity(address(liquidity)), protocol, aux, a, new address[](4));
    }
}
