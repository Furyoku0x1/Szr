// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageRetireGasTest, MeterCycle, RetireMeter } from "./ArbitrageRetireGas.t.sol";
import { BurnWrapAsset } from "./utils/ArbitrageNative.sol";
import { ArbitrageHook } from "../src/ArbitrageHook.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { V4Read } from "../src/arbitrage/lib/V4Read.sol";

/// @dev 28-L-3 (docs/specs/pre-freeze-fixes-2026-11-28.md, L3): a WETH deposit that runs out of
/// gas while paying an ETH profit reads as too little gas, not as a named error that a search
/// limited by its own gas would only undo quietly. The ETH payout is run through the real hook
/// by `RetireMeter` with a WETH whose `deposit` burns 700k gas first, at every gas from 400k to
/// 1.3M.
contract ArbitrageWethDepositTest is ArbitrageRetireGasTest {
    function _has(bytes memory data, bytes4 wanted) internal pure returns (bool) {
        for (uint256 index; index + 4 <= data.length; index++) {
            bytes4 found = bytes4(
                bytes.concat(data[index], data[index + 1], data[index + 2], data[index + 3])
            );
            if (found == wanted) return true;
        }
        return false;
    }

    function testADepositThatRunsOutOfGasIsEmptyNotNamed() public {
        vm.etch(address(backing), address(new BurnWrapAsset()).code);
        hook.setProfitToken(address(0), desk);
        address cycle = ArbitrageHook(payable(address(hook))).cycleModule();
        vm.etch(cycle, address(new MeterCycle(hook.liquidity())).code);
        vm.store(address(hook), bytes32(uint256(0xC0FFEE)), bytes32(id));
        vm.store(address(hook), bytes32(uint256(0xC0FFEE) + 1), bytes32(0));
        RetireMeter meter =
            new RetireMeter{ value: 1e18 }(manager, ArbitrageHook(payable(address(hook))));
        address[] memory cold = new address[](1);
        cold[0] = address(backing);
        bytes memory call = abi.encodeCall(meter.measure, (address(0), 1e18, cold));
        uint256 ranOut;
        uint256 paid;
        for (uint256 gas = 400_000; gas <= 1_300_000; gas += 25_000) {
            uint256 snapshot = vm.snapshotState();
            (bool ok, bytes memory reason) = address(meter).call{ gas: gas }(call);
            vm.revertToState(snapshot);
            if (ok) {
                paid++;
                continue;
            }
            assertFalse(_has(reason, V4Read.Unsettled.selector), "named while out of gas");
            ranOut++;
        }
        assertGt(ranOut, 0, "some gas runs the deposit out");
        assertGt(paid, 0, "and enough pays");
    }
}
