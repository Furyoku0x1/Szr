// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../../src/index/pools/IndexPoolsAux.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

interface IVenuePools {
    function setAdapter(address adapter, bool approved) external;
    function registerVenue(address venue, address adapter) external;
    function collectFor(uint256 id, address venue, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
}

/// @notice A test adapter: vouches for every address it is told to, and forwards what
/// `collectFor` pays it to a chosen recipient. It stands in for a real platform adapter.
contract TestVenueAdapter {
    using SafeTransferLib for address;

    mapping(address => bool) public isVenue;

    function allow(address venue) external {
        isVenue[venue] = true;
    }

    function collect(
        IVenuePools pools,
        uint256 id,
        address venue,
        address[] calldata tokenList,
        address to
    ) external returns (uint256[] memory amounts) {
        amounts = pools.collectFor(id, venue, tokenList);
        for (uint256 i; i < tokenList.length; i++) {
            if (amounts[i] != 0) tokenList[i].safeTransfer(to, amounts[i]);
        }
    }
}

/// @notice Builds `IndexPools` for a test that needs a constructor refusal to arrive with its
/// own selector. Deployed from its artifact, so the test does not carry the creation code.
contract IndexPoolsMaker {
    function make(
        ISzrLiquidity liquidity,
        address protocol,
        address aux,
        address adapter,
        address[] calldata venues
    ) external returns (address) {
        return address(new IndexPools(liquidity, protocol, IndexPoolsAux(aux), adapter, venues));
    }
}

Vm constant TEST_VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

/// Approves a fresh `TestVenueAdapter` at `pools` (the caller must be the manager) and
/// registers each venue under it, then moves to the next block so they all count as venues.
function registerTestVenues(address pools, address[] memory venues)
    returns (TestVenueAdapter adapter)
{
    adapter = new TestVenueAdapter();
    IVenuePools(pools).setAdapter(address(adapter), true);
    registerMoreTestVenues(pools, adapter, venues);
}

/// Registers more venues under an adapter already approved, then moves to the next block.
function registerMoreTestVenues(
    address pools,
    TestVenueAdapter adapter,
    address[] memory venues
) {
    for (uint256 i; i < venues.length; i++) {
        adapter.allow(venues[i]);
        IVenuePools(pools).registerVenue(venues[i], address(adapter));
    }
    TEST_VM.roll(block.number + 1);
}
