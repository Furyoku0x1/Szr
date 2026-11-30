// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IBridgeAdapter } from "./IBridgeAdapter.sol";

/// @dev The SpokePool's current `deposit`, with `bytes32` addresses (checked against the live
/// Robinhood Chain SpokePool, which also still exposes the older `depositV3`).
interface IAcrossSpokePool {
    function deposit(
        bytes32 depositor,
        bytes32 recipient,
        bytes32 inputToken,
        bytes32 outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        bytes32 exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter,
        bytes calldata message
    ) external payable;
}

/// @notice Bridges through Across. `data` is
/// `abi.encode(outputToken, outputAmount, quoteTimestamp, fillDeadline)`: the token received on
/// the destination chain, the least the recipient gets (the relayer fee is the difference), and
/// Across's own timestamps. The depositor is `refundTo`, so an expired deposit refunds there.
/// @dev Holds nothing between calls: the approval is exactly `amount` and is reset.
contract AcrossAdapter is IBridgeAdapter {
    address public immutable spokePool;

    error MissingCode();
    error NativeFeeNotUsed();

    constructor(address spokePool_) {
        if (spokePool_.code.length == 0) revert MissingCode();
        spokePool = spokePool_;
    }

    function bridge(
        address token,
        uint256 amount,
        address recipient,
        uint256 destinationChainId,
        address refundTo,
        bytes calldata data
    ) external payable {
        // Across charges no native fee, and ETH sent here would be stuck.
        if (msg.value != 0) revert NativeFeeNotUsed();
        (
            address outputToken,
            uint256 outputAmount,
            uint32 quoteTimestamp,
            uint32 fillDeadline
        ) = abi.decode(data, (address, uint256, uint32, uint32));
        SafeTransferLib.safeApprove(token, spokePool, amount);
        IAcrossSpokePool(spokePool)
            .deposit(
                bytes32(uint256(uint160(refundTo))),
                bytes32(uint256(uint160(recipient))),
                bytes32(uint256(uint160(token))),
                bytes32(uint256(uint160(outputToken))),
                amount,
                outputAmount,
                destinationChainId,
                bytes32(0),
                quoteTimestamp,
                fillDeadline,
                0,
                ""
            );
        SafeTransferLib.safeApprove(token, spokePool, 0);
    }
}
