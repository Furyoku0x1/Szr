// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Gas of a wallet-to-wallet share transfer and a plain single-step swap, printed so
/// the cost of the venue check (two cold storage reads per transfer, none in a swap of
/// plain tokens) can be compared between trees. It uses only the default deployment, so
/// it compiles on trees from before venues too. Bounds are loose guards, not the record.
contract IndexPoolsVenuesGasTest is IndexPoolsWorld {
    /// Ethereum Amsterdam's draft rules price a first-time recipient far higher, so the same
    /// operations get their own bound; both bounds sit about 40% above what was measured.
    function _cap(uint256 normal, uint256 amsterdam) internal view returns (uint256) {
        string memory profile = vm.envOr("FOUNDRY_PROFILE", string(""));
        if (keccak256(bytes(profile)) == keccak256("amsterdam")) return amsterdam;
        return normal;
    }

    function testGasWalletTransferAndPlainSwap() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        IndexShare share = _share(id);
        address[] memory list = pools.tokens(id);
        address bob = makeAddr("gasBob");
        // Fees must exist so the transfer settles and moves something.
        _swapSingle(id, list[0], list[1], 1e18, true);
        uint256 used = gasleft();
        share.transfer(bob, 1e18);
        used -= gasleft();
        console.log("gas, share transfer to a fresh wallet", used);
        assertLt(used, _cap(250_000, 870_000));
        uint256 again = gasleft();
        share.transfer(bob, 1e18);
        again -= gasleft();
        console.log("gas, share transfer to a known wallet", again);
        assertLt(again, _cap(120_000, 150_000));

        IndexPools.Step[] memory steps = _singleStep(id, list[0], list[1], 1e18, true);
        uint256 swapGas = gasleft();
        pools.swap(steps, address(this), FAR);
        swapGas -= gasleft();
        console.log("gas, plain single swap", swapGas);
        assertLt(swapGas, _cap(200_000, 265_000));
    }
}
