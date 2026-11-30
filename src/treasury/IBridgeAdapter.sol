// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice What `RemoteTreasury` calls to move tokens to another chain. An adapter is trusted:
/// the manager registers it with no delay, and it can take what is sent through it.
interface IBridgeAdapter {
    /// Sends `amount` of `token`, already transferred to this adapter, to `recipient` on
    /// `destinationChainId`. Refunds of a failed or expired transfer go to `refundTo`.
    /// `data` carries the bridge's own parameters, such as the minimum received and deadlines.
    /// Must forward all of `amount` and keep nothing.
    function bridge(
        address token,
        uint256 amount,
        address recipient,
        uint256 destinationChainId,
        address refundTo,
        bytes calldata data
    ) external payable;
}
