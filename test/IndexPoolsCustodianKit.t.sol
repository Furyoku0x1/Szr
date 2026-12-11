// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { TestVenueAdapter, registerTestVenues } from "./utils/TestVenueAdapter.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { INestedIndexPools, IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

struct Call {
    address target;
    bytes data;
}

interface ICustodianCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}

/// @notice Stands in for the Uniswap v4 pool manager: a holder whose `unlock` calls back, and
/// whose `take` sends what it holds; the caller settles by pushing tokens back.
contract MockV4Custodian {
    function unlock(bytes calldata data) external returns (bytes memory) {
        return ICustodianCallback(msg.sender).unlockCallback(data);
    }

    function take(address token, address to, uint256 amount) external {
        ERC20(token).transfer(to, amount);
    }
}

/// @notice Stands in for Morpho: a flash loan repaid by `transferFrom` after the callback,
/// and a plain withdrawal (`take`).
contract MockMorphoCustodian {
    function take(address token, address to, uint256 amount) external {
        ERC20(token).transfer(to, amount);
    }

    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        ERC20(token).transfer(msg.sender, assets);
        ICustodianCallback(msg.sender).onMorphoFlashLoan(assets, data);
        ERC20(token).transferFrom(msg.sender, address(this), assets);
    }
}

/// @notice Runs a list of calls in one transaction, directly or inside a custodian's callback,
/// bubbling any revert unchanged.
contract CustodianActor {
    function run(Call[] memory calls) external {
        _run(calls);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        _run(abi.decode(data, (Call[])));
        return "";
    }

    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        _run(abi.decode(data, (Call[])));
    }

    function _run(Call[] memory calls) internal {
        for (uint256 i; i < calls.length; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }
}

/// @notice Nested world deployed with two venues (v4 and Morpho stand-ins, registered
/// through a test adapter)
/// and two actors, plus call builders for single-transaction sequences.
abstract contract IndexPoolsCustodianWorld is IndexPoolsNestedWorld {
    MockV4Custodian internal v4;
    MockMorphoCustodian internal morpho;
    CustodianActor internal actor;
    CustodianActor internal actor2;
    TestVenueAdapter internal venueAdapter;

    function setUp() public virtual override {
        super.setUp();
        v4 = new MockV4Custodian();
        morpho = new MockMorphoCustodian();
        _deployPools();
        venueAdapter = registerTestVenues(address(pools), _two(address(v4), address(morpho)));
        nested = INestedIndexPools(address(pools));
        actor = new CustodianActor();
        actor2 = new CustodianActor();
    }

    function _two(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }

    function _one(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    // ---------------------------------------------------------------- call builders

    function _c(address target, bytes memory data) internal pure returns (Call memory) {
        return Call(target, data);
    }

    function _take(address token, address to, uint256 amount)
        internal
        view
        returns (Call memory)
    {
        return _c(address(v4), abi.encodeCall(MockV4Custodian.take, (token, to, amount)));
    }

    function _send(address token, address to, uint256 amount)
        internal
        pure
        returns (Call memory)
    {
        return _c(token, abi.encodeCall(ERC20.transfer, (to, amount)));
    }

    function _swapCall(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
        view
        returns (Call memory)
    {
        return _swapTo(id, tokenIn, tokenOut, amount, address(actor));
    }

    function _swapTo(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        address recipient
    ) internal view returns (Call memory) {
        IndexPools.Step[] memory steps = _singleStep(id, tokenIn, tokenOut, amount, true);
        return _c(address(pools), abi.encodeCall(pools.swap, (steps, recipient, FAR)));
    }

    /// Wraps `calls` in one v4 `unlock` made by `actor`.
    function _unlock(Call[] memory calls) internal view returns (Call[] memory outer) {
        outer = new Call[](1);
        outer[0] = _c(address(v4), abi.encodeCall(MockV4Custodian.unlock, (abi.encode(calls))));
    }

    function _list(Call memory a) internal pure returns (Call[] memory l) {
        l = new Call[](1);
        l[0] = a;
    }

    function _list(Call memory a, Call memory b) internal pure returns (Call[] memory l) {
        l = new Call[](2);
        l[0] = a;
        l[1] = b;
    }

    function _list(Call memory a, Call memory b, Call memory c)
        internal
        pure
        returns (Call[] memory l)
    {
        l = new Call[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    /// Mints each token to `who` and has it approve `spender`.
    function _arm(CustodianActor who, address[] memory list, address spender) internal {
        Call[] memory calls = new Call[](list.length);
        for (uint256 i; i < list.length; i++) {
            if (pools.idOf(list[i]) == 0) IndexToken(list[i]).mint(address(who), 1e40);
            calls[i] = _c(list[i], abi.encodeCall(ERC20.approve, (spender, type(uint256).max)));
        }
        who.run(calls);
    }

    function _shareOf(uint256 id) internal view returns (address) {
        return pools.pool(id).share;
    }

    function _earnedOf(uint256 id, address holder, uint256 index)
        internal
        view
        returns (uint256)
    {
        return pools.earned(id, holder)[index];
    }

    /// A plain started 2-token pool whose tokens `actor` holds and has approved.
    function _plainForActor() internal returns (uint256 id, address[] memory list) {
        id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        list = pools.tokens(id);
        _arm(actor, list, address(pools));
    }

    /// Solvency over every fee token, counting the timed release of extra fee tokens (which
    /// a give-back can fill) as well as the basket ones: stored, unreleased, earned, owed and
    /// deferred are all covered by the contract's balance, and the singleton earns nothing.
    function _assertCovered(address token, uint256[] memory ids, address[] memory holders)
        internal
        view
    {
        uint256 booked = pools.owed(token);
        for (uint256 h; h < holders.length; h++) {
            booked += pools.deferred(holders[h], token);
        }
        for (uint256 k; k < ids.length; k++) {
            booked += _bookedIn(ids[k], token, holders);
            _assertSingletonFeesZero(ids[k]);
        }
        assertLe(booked, ERC20(token).balanceOf(address(pools)), "insolvent");
    }

    function _bookedIn(uint256 id, address token, address[] memory holders)
        internal
        view
        returns (uint256 booked)
    {
        address[] memory own = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        for (uint256 i; i < own.length; i++) {
            if (own[i] == token) booked += bals[i];
        }
        address[] memory fees = nested.feeTokens(id);
        for (uint256 i; i < fees.length; i++) {
            if (fees[i] != token) continue;
            booked += pools.unreleased(id, token);
            for (uint256 h; h < holders.length; h++) {
                booked += pools.earned(id, holders[h])[i];
            }
        }
    }

    /// Gives a custodian shares of pool `id` from this contract.
    function _seed(uint256 id, address custodian, uint256 amount) internal {
        IndexShare(_shareOf(id)).transfer(custodian, amount);
    }
}
