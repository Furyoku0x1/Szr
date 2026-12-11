// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexVenueAdapter } from "../../interfaces/IIndexVenueAdapter.sol";

/// @notice The placeholder adapter for venues whose platform adapter is not built yet (the
/// v4 PoolManager, Metric): it vouches for up to four addresses fixed at construction and has
/// no other function. It never collects, so those venues' fees wait in their record until
/// the manager moves each venue to the real adapter with `setVenueAdapter`.
/// @dev Spec: `docs/specs/index-venue-adapters.md`, D9.
contract FixedVenueAdapter is IIndexVenueAdapter {
    error InvalidVenues();

    address private immutable _venue0;
    address private immutable _venue1;
    address private immutable _venue2;
    address private immutable _venue3;

    constructor(address[] memory venues) {
        if (venues.length > 4) revert InvalidVenues();
        for (uint256 i; i < venues.length; i++) {
            if (venues[i] == address(0)) revert InvalidVenues();
        }
        _venue0 = _at(venues, 0);
        _venue1 = _at(venues, 1);
        _venue2 = _at(venues, 2);
        _venue3 = _at(venues, 3);
    }

    function isVenue(address venue) external view returns (bool) {
        if (venue == address(0)) return false;
        if (venue == _venue0) return true;
        if (venue == _venue1) return true;
        if (venue == _venue2) return true;
        return venue == _venue3;
    }

    function _at(address[] memory list, uint256 i) private pure returns (address) {
        if (i >= list.length) return address(0);
        return list[i];
    }
}
