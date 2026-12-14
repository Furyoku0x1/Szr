// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";

contract AuditV2Factory {
    mapping(address => mapping(address => address)) public getPair;

    function set(address a, address b, address pair) external {
        getPair[a][b] = pair;
        getPair[b][a] = pair;
    }
}

/// A stand-in V2 pair: an LP ERC-20 that reports its factory and tokens.
contract AuditV2Pair is ERC20 {
    address public factory;
    address public token0;
    address public token1;

    constructor(address factory_, address token0_, address token1_) {
        factory = factory_;
        token0 = token0_;
        token1 = token1_;
    }

    function name() public pure override returns (string memory) {
        return "LP";
    }

    function symbol() public pure override returns (string memory) {
        return "LP";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
