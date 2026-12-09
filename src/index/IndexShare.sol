// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";

interface IIndexPoolsShare {
    function idOf(address share) external view returns (uint256);
    function totalSupply(uint256 id) external view returns (uint256);
    function shareMoved(
        address from,
        uint256 fromBalance,
        address to,
        uint256 toBalance,
        uint256 amount
    ) external;
}

/// @notice Per-pool ERC-20 share deployed as a minimal-proxy clone by `IndexPools`.
/// @dev Supply lives in `IndexPools`, so `totalSupply()` reads from it under its read-reentrancy
/// guard. Transfers settle both sides' claimable fees and move the sender's proportional fees
/// before balances move; mints and burns are settled inside `IndexPools` before calling in, so
/// they do not call back.
contract IndexShare is ERC20 {
    address public immutable pools;
    uint256 internal poolId;
    string internal tokenName;
    string internal tokenSymbol;

    error NotPools();
    error AlreadyInitialized();
    error InvalidRecipient();

    constructor() {
        pools = msg.sender;
        // Lock the implementation so it can never be initialized.
        poolId = type(uint256).max;
    }

    function initialize(string calldata name_, string calldata symbol_) external {
        if (msg.sender != pools) revert NotPools();
        if (poolId != 0) revert AlreadyInitialized();
        poolId = IIndexPoolsShare(pools).idOf(address(this));
        tokenName = name_;
        tokenSymbol = symbol_;
    }

    function name() public view override returns (string memory) {
        return tokenName;
    }

    function symbol() public view override returns (string memory) {
        return tokenSymbol;
    }

    /// @notice Share supply, read from `IndexPools` so it is refused mid-operation.
    function totalSupply() public view override returns (uint256) {
        return IIndexPoolsShare(pools).totalSupply(poolId);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (to == address(0)) revert InvalidRecipient();
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount)
        public
        override
        returns (bool)
    {
        if (to == address(0)) revert InvalidRecipient();
        return super.transferFrom(from, to, amount);
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != pools) revert NotPools();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != pools) revert NotPools();
        _burn(from, amount);
    }

    /// Shares carry no built-in Permit2 allowance, as with `Szr` and `IndexPool`.
    function _givePermit2InfiniteAllowance() internal pure override returns (bool) {
        return false;
    }

    /// Settles both sides in `IndexPools` with their pre-transfer balances and moves the
    /// transferred shares' proportion of the sender's uncollected fees to the receiver.
    function _beforeTokenTransfer(address from, address to, uint256 amount) internal override {
        if (from == address(0)) return;
        if (to == address(0)) return;
        if (from == to) return;
        IIndexPoolsShare(pools).shareMoved(from, balanceOf(from), to, balanceOf(to), amount);
    }
}
