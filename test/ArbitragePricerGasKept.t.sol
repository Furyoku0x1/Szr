// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { WrappedPool, WrappedPricer } from "./utils/WrappedPool.sol";
import { Vm } from "forge-std/Vm.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev 28-L-2 (docs/specs/pre-freeze-fixes-2026-11-28.md, L1): a market's `setPricerGas`
/// survives its last wrapped pool leaving, and a market with no wrapped pool is a plain one.
contract ArbitragePricerGasKeptTest is MarketsWorld {
    WrappedPool internal wrapper;

    function setUp() public override {
        super.setUp();
        wrapper = WrappedPool(payable(address(uint160(0xBEEF << 24 | 1 << 7 | 1 << 3))));
        deployCodeTo("WrappedPool.sol:WrappedPool", abi.encode(manager), address(wrapper));
        hook.setPricer(address(wrapper), address(new WrappedPricer(wrapper)));
    }

    /// The market is switched off while its wrapped pools change, as the hook requires.
    function _off() internal {
        vm.prank(team);
        hook.setLimits(id, address(backing), 0, 1e15, 1.0001e18);
    }

    function _wrappedPool(address one, address other, uint24 fee)
        internal
        returns (PoolKey memory pool)
    {
        pool = _pair(one, other, fee, address(wrapper));
        manager.initialize(pool, uint160(1 << 96));
    }

    function testPricerGasSurvivesTheOnlyWrappedPoolLeavingAndReturning() public {
        PoolKey memory one = _wrappedPool(address(backing), address(coin), 3_000);
        _off();
        vm.startPrank(team);
        hook.addVenue(id, one);
        hook.setPricerGas(id, 164_000);
        hook.untrack(id, _id(one));
        hook.addVenue(id, one);
        vm.stopPrank();
        assertEq(hook.market(id).pricerGas, 164_000, "kept across an untrack and re-add");
    }

    function testPricerGasSurvivesAConnectorSwap() public {
        PoolKey memory c1 = _wrappedPool(address(coin), address(usd), 3_000);
        PoolKey memory c2 = _wrappedPool(address(coin), address(usd), 500);
        _off();
        vm.startPrank(team);
        hook.setConnector(id, c1, true);
        hook.setPricerGas(id, 164_000);
        hook.setConnector(id, c2, true);
        vm.stopPrank();
        assertEq(
            hook.market(id).pricerGas,
            164_000,
            "kept when one wrapped connector replaces another"
        );
    }

    function testTheDefaultIsAnnouncedWhenItIsSet() public {
        PoolKey memory one = _wrappedPool(address(backing), address(coin), 3_000);
        _off();
        vm.recordLogs();
        vm.prank(team);
        hook.addVenue(id, one);
        assertEq(hook.market(id).pricerGas, 48_000, "the default");
        assertEq(_pricerGasEvents(), 1, "announced");
    }

    function _pricerGasEvents() internal returns (uint256 count) {
        bytes32 topic = keccak256("PricerGasSet(uint256,uint32)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] == topic) count++;
        }
    }

    function _noGap() internal returns (uint256 used) {
        _trade(first, address(coin), 1e15);
        _trade(first, address(coin), 1e15);
        used = gasleft();
        _trade(first, address(coin), 1e15);
        used -= gasleft();
    }

    /// With the last wrapped pool gone the market is a plain one again: it reserves nothing
    /// for asking, and a swap costs what it did before the pool was there.
    function testAMarketWithNoWrappedPoolIsPlainAgain() public {
        uint256 allowance = hook.gasForSwap(id);
        uint256 minimum = hook.minimumGasLimit(id);
        uint256 spent = _noGap();
        PoolKey memory one = _wrappedPool(address(backing), address(coin), 3_000);
        _off();
        vm.startPrank(team);
        hook.addVenue(id, one);
        hook.setPricerGas(id, 164_000);
        vm.stopPrank();
        assertGt(hook.minimumGasLimit(id), minimum, "a wrapped pool reserves more");
        vm.prank(team);
        hook.untrack(id, _id(one));
        _limits(address(backing), 1e15);
        assertEq(hook.market(id).pricerGas, 164_000, "the owner's setting is kept");
        assertEq(hook.gasForSwap(id), allowance, "the same allowance for a swap");
        assertEq(hook.minimumGasLimit(id), minimum, "and the same minimum");
        uint256 again = _noGap();
        // The one difference is reading whether the list is empty, since the owner's setting
        // is kept in `ask`: about one cold storage read.
        assertGe(again, spent, "no cheaper");
        assertLe(again, spent + 2_500, "a no-gap swap costs what it did, plus one read");
    }
}
