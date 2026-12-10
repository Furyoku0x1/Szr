// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISzrLiquidity } from "../../interfaces/ISzrModules.sol";

interface IIndexPoolsCustodianFees {
    function liquidity() external view returns (ISzrLiquidity);
    function collect(uint256 id, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
    function collectFor(uint256 id, address custodian, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
}

/// @notice Holds the fees earned on index shares held by custodians (the v4 pool manager,
/// Morpho), as their collector, until the manager decides where they go.
/// @dev Spec: `docs/specs/index-custodians-v3.md` F2. Deployed before the pools contract,
/// which needs its address; the deployer then points it at the pools contract once.
contract IndexCustodianFees {
    using SafeTransferLib for address;

    address public immutable deployer;
    IIndexPoolsCustodianFees public pools;

    error NotDeployer();
    error PoolsAlreadySet();
    error PoolsNotSet();
    error InvalidPools();
    error NotManager();
    error InvalidRecipient();

    event PoolsSet(address indexed pools);
    event Sent(address indexed token, address indexed to, uint256 amount);

    constructor() {
        deployer = msg.sender;
    }

    function setPools(address pools_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(pools) != address(0)) revert PoolsAlreadySet();
        if (pools_ == address(0)) revert InvalidPools();
        if (pools_ == address(this)) revert InvalidPools();
        if (pools_.code.length == 0) revert InvalidPools();
        // A pools contract answers `liquidity()` with a module whose `manager()` is non-zero
        // (what `send` needs); refusing anything else keeps a wrong address from being locked
        // in for good.
        try IIndexPoolsCustodianFees(pools_).liquidity() returns (ISzrLiquidity found) {
            if (address(found) == address(0)) revert InvalidPools();
            try found.manager() returns (address m) {
                if (m == address(0)) revert InvalidPools();
            } catch {
                revert InvalidPools();
            }
        } catch {
            revert InvalidPools();
        }
        pools = IIndexPoolsCustodianFees(pools_);
        emit PoolsSet(pools_);
    }

    /// @notice Collects `custodian`'s fees of pool `id` into this contract. Anyone may call it.
    function pull(uint256 id, address custodian, address[] calldata tokenList)
        external
        returns (uint256[] memory)
    {
        return _pools().collectFor(id, custodian, tokenList);
    }

    /// @notice Collects fees this contract itself earns on index shares it holds.
    function collectOwn(uint256 id, address[] calldata tokenList)
        external
        returns (uint256[] memory)
    {
        return _pools().collect(id, tokenList);
    }

    /// @notice Sends held fees wherever the manager decides.
    function send(address token, address to, uint256 amount) external {
        IIndexPoolsCustodianFees set = _pools();
        if (msg.sender != set.liquidity().manager()) revert NotManager();
        if (to == address(0)) revert InvalidRecipient();
        token.safeTransfer(to, amount);
        emit Sent(token, to, amount);
    }

    function _pools() internal view returns (IIndexPoolsCustodianFees set) {
        set = pools;
        if (address(set) == address(0)) revert PoolsNotSet();
    }
}
