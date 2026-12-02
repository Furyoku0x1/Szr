// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexBalancerForkBase } from "./IndexBalancerForkBase.sol";

/// @dev What a first-ever try costs through the live NVDA and TSLA venues of the research
/// appendix, to set beside `FULL_TRY_GAS` (2,300,000; first measured on mocks). Live chain state
/// with the local profile's gas rules: run it under both, reports only:
///   FORK_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-path
///   "test/fork/IndexBalancerAmsterdamFork.t.sol" -vv
///   FOUNDRY_PROFILE=amsterdam FORK_RPC_URL=... forge test --match-path ... -vv
contract IndexBalancerAmsterdamForkTest is IndexBalancerForkBase {
    function _cool(IndexPool pool) internal {
        vm.cool(address(pool));
        vm.cool(address(balancer));
        vm.cool(address(MANAGER));
        vm.cool(NVDA);
        vm.cool(TSLA);
        vm.cool(USDG);
    }

    /// A call before a swap on a pool in line (the plan alone), and on one with a 5% gap in
    /// NVDA (the plan and the first try), each from cold accounts.
    function testFirstTryGas() public onlyFork {
        address[] memory list = _three(NVDA, TSLA);
        uint256 snapshot = vm.snapshotState();
        IndexPool quiet = _pool(list, _equalWeights(3), 1_000_000, _indexOf(list, NVDA), 0);
        _cool(quiet);
        uint256 before = gasleft();
        vm.prank(address(quiet));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), NVDA, USDG);
        uint256 plan = before - gasleft();
        vm.revertToState(snapshot);
        IndexPool gapped =
            _pool(list, _equalWeights(3), 1_000_000, _indexOf(list, NVDA), 0.05e18);
        _cool(gapped);
        before = gasleft();
        vm.prank(address(gapped));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), NVDA, USDG);
        uint256 withTry = before - gasleft();
        console.log("FORK plan only", plan);
        console.log("FORK plan and first try", withTry);
        console.log("FORK first try (difference)", withTry > plan ? withTry - plan : 0);
        console.log("FULL_TRY_GAS", uint256(2_300_000));
    }
}
