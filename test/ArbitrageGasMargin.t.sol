// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PartialWorld, Outcome } from "./ArbitragePartial.t.sol";

/// @dev Documents why G01, G04 and G07 of `docs/specs/hook-mutation-kills.md` are equivalent
/// while the reserves keep their margin: the minimum allowance is more than a 64th above
/// what the required chain needs, so ignoring the 64th a call holds back cannot change a
/// result. If a reserve is ever tightened below that, these tests fail and the mutants need
/// a kill. How far the hook's gas allowance can be cut, with the swap given ample gas, before
/// the search before the swap does less than at the minimum allowance.
contract ArbitrageGasMarginTest is PartialWorld {
    function _setAllowance(uint256 gas) internal {
        bytes32 slot = keccak256(abi.encode(uint256(1), uint256(4)));
        uint256 word = uint256(vm.load(address(hook), slot));
        word = (word & ~(uint256(type(uint32).max) << 160)) | (gas << 160);
        vm.store(address(hook), slot, bytes32(word));
    }

    function _margin() internal returns (uint256 margin, uint256 minimum, uint256 cycles) {
        minimum = hook.minimumGasLimit(1);
        Outcome memory base = _swap(30_000_000);
        cycles = base.arbBefore;
        uint256 low = minimum / 4;
        uint256 high = minimum;
        while (high - low > 5_000) {
            uint256 mid = (low + high) / 2;
            _setAllowance(mid);
            Outcome memory out = _swap(30_000_000);
            bool same = out.ok;
            if (same) same = out.arbBefore == base.arbBefore;
            if (same) same = out.received == base.received;
            if (same) high = mid;
            else low = mid;
        }
        _setAllowance(minimum);
        margin = minimum - high;
    }

    function testMarginCostly() public {
        _costlyLeaders();
        _stage(150, 0, 1_600_000);
        (uint256 margin, uint256 minimum, uint256 cycles) = _margin();
        emit log_named_uint("costly: minimum", minimum);
        emit log_named_uint("costly: cycles", cycles);
        emit log_named_uint("costly: margin", margin);
        emit log_named_uint("costly: a 64th", minimum / 64);
        assertGt(margin, minimum / 64, "the allowance has more than a 64th to spare");
    }

    function testMarginDust() public {
        _stage(150, 0, 1_600_000);
        (uint256 margin, uint256 minimum, uint256 cycles) = _margin();
        emit log_named_uint("dust: minimum", minimum);
        emit log_named_uint("dust: cycles", cycles);
        emit log_named_uint("dust: margin", margin);
        emit log_named_uint("dust: a 64th", minimum / 64);
        assertGt(margin, minimum / 64, "the allowance has more than a 64th to spare");
    }
}
