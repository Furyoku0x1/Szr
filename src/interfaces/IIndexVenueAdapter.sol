// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice A platform adapter for `IndexPools` venues (spec `index-venue-adapters.md`).
/// The manager approves an adapter; anyone may then register a venue the adapter vouches
/// for, and the adapter collects that venue's fees and pays the platform's users.
interface IIndexVenueAdapter {
    /// True if `venue` is a genuine venue of this adapter's platform.
    function isVenue(address venue) external view returns (bool);
}
