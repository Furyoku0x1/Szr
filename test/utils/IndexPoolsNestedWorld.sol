// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexToken } from "./IndexWorld.sol";
import { IIndexPools, IndexPoolsWorld } from "./IndexPoolsWorld.sol";

/// @notice Extended ABI adding the Part 2 nested-index constants and `feeTokens` view.
interface INestedIndexPools is IIndexPools {
    function MAX_FEE_TOKENS() external view returns (uint256);
    function MAX_INNER_TOKENS() external view returns (uint256);
    function feeTokens(uint256 id) external view returns (address[] memory list);
}

/// @notice Shared helpers for nested index-of-indexes tests.
contract IndexPoolsNestedWorld is IndexPoolsWorld {
    INestedIndexPools internal nested;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public virtual override {
        super.setUp();
        nested = INestedIndexPools(address(pools));
    }

    function _sort(address[] memory list) internal pure returns (address[] memory sorted) {
        sorted = new address[](list.length);
        for (uint256 i; i < list.length; i++) {
            sorted[i] = list[i];
        }
        for (uint256 i = 1; i < sorted.length; i++) {
            address moving = sorted[i];
            uint256 at = i;
            while (at > 0) {
                if (sorted[at - 1] < moving) break;
                sorted[at] = sorted[at - 1];
                at--;
            }
            sorted[at] = moving;
        }
    }

    function _pairSorted(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        if (a < b) {
            list[0] = a;
            list[1] = b;
        } else {
            list[0] = b;
            list[1] = a;
        }
    }

    function _tripleSorted(address a, address b, address c)
        internal
        pure
        returns (address[] memory list)
    {
        list = new address[](3);
        list[0] = a;
        list[1] = b;
        list[2] = c;
        return _sort(list);
    }

    function _weights3() internal pure returns (uint256[] memory w) {
        w = new uint256[](3);
        w[0] = 3e17;
        w[1] = 3e17;
        w[2] = 4e17;
    }

    /// Creates and starts an inner 2-token plain pool B and an outer 2-token pool A holding
    /// `[S_B, plain]` sorted, approving `pools` for `address(this)`.
    function _nestedPair(uint256 innerUnits, uint256 outerShareAmt, uint256 outerPlainAmt)
        internal
        returns (uint256 idB, uint256 idA, address shareB, address plain)
    {
        idB = _pool(_pair(18, 18), _equal(2), innerUnits, address(0), 0);
        shareB = pools.pool(idB).share;
        plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);

        address[] memory listA = _pairSorted(shareB, plain);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = listA[0] == shareB ? outerShareAmt : outerPlainAmt;
        amounts[1] = listA[1] == shareB ? outerShareAmt : outerPlainAmt;
        pools.start(idA, amounts, 1e24, FAR);
        _share(idA).approve(address(pools), type(uint256).max);
    }

    /// Starts an outer pool whose tokens mix already-minted shares and `IndexToken`s.
    function _startMixed(uint256 id, uint256[] memory amounts, uint256 shares) internal {
        address[] memory list = pools.tokens(id);
        for (uint256 i; i < list.length; i++) {
            if (pools.idOf(list[i]) == 0) {
                IndexToken(list[i]).mint(address(this), amounts[i]);
            }
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        pools.start(id, amounts, shares, FAR);
    }

    function _approveAll(address who, address[] memory list) internal {
        vm.startPrank(who);
        for (uint256 i; i < list.length; i++) {
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        vm.stopPrank();
    }

    function _indexOf(address[] memory list, address target) internal pure returns (uint256) {
        for (uint256 i; i < list.length; i++) {
            if (list[i] == target) return i;
        }
        revert("not found");
    }

    function _step(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
        pure
        returns (IndexPools.Step memory)
    {
        return IndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amount,
            exactIn: true,
            limit: 0
        });
    }

    /// Asserts that `token`'s balance held by `pools` covers all booked claims across `poolIds`
    /// and `holders` (stored + unreleased + earned + owed + deferred).
    function _assertSolvent(address token, uint256[] memory poolIds, address[] memory holders)
        internal
        view
    {
        uint256 booked = pools.owed(token);
        for (uint256 h; h < holders.length; h++) {
            booked += pools.deferred(holders[h], token);
        }
        for (uint256 k; k < poolIds.length; k++) {
            uint256 id = poolIds[k];
            address[] memory own = pools.tokens(id);
            uint256[] memory bals = pools.balances(id);
            for (uint256 i; i < own.length; i++) {
                if (own[i] == token) {
                    booked += bals[i];
                    booked += pools.unreleased(id, token);
                }
            }
            address[] memory fees = nested.feeTokens(id);
            for (uint256 i; i < fees.length; i++) {
                if (fees[i] != token) continue;
                for (uint256 h; h < holders.length; h++) {
                    booked += pools.earned(id, holders[h])[i];
                }
            }
            _assertSingletonFeesZero(id);
        }
        assertLe(booked, ERC20(token).balanceOf(address(pools)), "insolvent");
    }

    /// Asserts raw storage `holderFees[id][singleton]` (slot 8) is zero for every fee slot (N6).
    function _assertSingletonFeesZero(uint256 id) internal view {
        bytes32 outer = keccak256(abi.encode(id, uint256(8)));
        uint256 base = uint256(keccak256(abi.encode(address(pools), outer)));
        for (uint256 w; w < 32; w++) {
            assertEq(
                vm.load(address(pools), bytes32(base + w)),
                bytes32(0),
                "holderFees[id][singleton] must be zero"
            );
        }
    }
}
