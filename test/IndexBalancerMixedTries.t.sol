// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev A token whose transfers of more than `limit` revert with no data, as the token of a
/// venue that cannot take a large size would: a try that is given one fails not certain.
contract LimitToken is ERC20 {
    uint256 public limit;

    function name() public pure override returns (string memory) {
        return "Limit token";
    }

    function symbol() public pure override returns (string memory) {
        return "LIM";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setLimit(uint256 limit_) external {
        limit = limit_;
    }

    function _beforeTokenTransfer(address from, address to, uint256 amount)
        internal
        view
        override
    {
        if (from == address(0)) return;
        if (to == address(0)) return;
        if (limit == 0) return;
        if (amount <= limit) return;
        assembly {
            revert(0, 0)
        }
    }
}

/// @dev Stands in for the planner, which the balancer reaches by delegatecall: a plan with a
/// gap and no sizes at all (`whole` is zero), so that every fallback size is zero and no try
/// is made.
contract ScriptedPlanner {
    function plan(address pool, address tokenA, address tokenB, address[] memory, IndexSizer)
        external
        pure
        returns (Cycle memory cycle, uint256 found, uint256 first, bool short)
    {
        cycle.pool = pool;
        cycle.take = tokenA;
        cycle.pay = tokenB;
        found = 1e18;
        first = 0;
        short = false;
    }
}

/// @dev The core case of the rule (`docs/specs/index-balancer-amsterdam.md`, Tier C): a
/// certain try and a try that is not certain in one call set nothing aside, in `_tries` and
/// in `_rising`; and with no try made at all nothing is set aside either. The certain tries
/// are sizes that lose against a minimum profit (`Unprofitable`, raised by the balancer after
/// every leg returned); the others are sizes the token will not transfer.
contract IndexBalancerMixedTriesTest is BalancerWorld {
    LimitToken internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        token = new LimitToken();
        token.mint(address(this), 1e40);
        token.approve(address(provider), type(uint256).max);
        token.approve(address(swapper), type(uint256).max);
        unit = address(new IndexToken(18));
        _readyToken(unit);
        address[] memory list = new address[](2);
        (list[0], list[1]) =
            address(token) < unit ? (address(token), unit) : (unit, address(token));
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        // A minimum no size reaches: every size that gets through its legs loses against it.
        _attach(
            pool,
            unit,
            address(token),
            _venue(address(token), unit, 1.05e18, DEEP, 3000),
            1e15,
            1e30
        );
    }

    function _asides() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) count++;
        }
    }

    function _before() internal returns (uint256) {
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), unit, address(token));
        return _asides();
    }

    /// The walk gives a small first size; the sizes after it are larger.
    function _walkSays(uint256 amount) internal {
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(amount, uint256(1e36), false)
        );
    }

    /// With a first size: it loses certain, the whole gap is a size the token will not
    /// transfer. Nothing is set aside. With no limit every try loses certain and the
    /// candidate is set aside: the test is not empty.
    function testACertainTryThenANamedOneSetsNothingAsideInTries() public {
        _walkSays(1e17);
        token.setLimit(0);
        uint256 snapshot = vm.snapshotState();
        assertGe(_before(), 1, "every try certain: set aside");
        vm.revertToState(snapshot);
        token.setLimit(1e18);
        assertEq(_before(), 0, "a certain try and a named one: nothing set aside");
    }

    /// The same with the sizes that run smallest first, the walk answering nothing.
    function testACertainTryThenANamedOneSetsNothingAsideInRising() public {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        token.setLimit(0);
        uint256 snapshot = vm.snapshotState();
        assertGe(_before(), 1, "every try certain: set aside");
        vm.revertToState(snapshot);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), unit, address(token));
        // The smallest size, an eighth of the whole gap, is transferable with what the pool
        // pays back for it (a few percent more); the next size, a quarter, is not.
        uint256 smallest = balancer.whole(cycle) / 8;
        token.setLimit(smallest * 3 / 2);
        // The first try alone is certain: run as the balancer would run it, it reverts with
        // exactly `Unprofitable()` (the size lost against the minimum), and the second size
        // is not transferable at all.
        (cycle.spend, cycle.minimumProfit) = (smallest, 1e30);
        vm.prank(address(balancer));
        vm.expectRevert(IndexBalancerState.Unprofitable.selector);
        balancer.attempt(cycle);
        assertEq(_before(), 0, "a certain try and a named one: nothing set aside");
    }

    /// A plan whose every size is zero makes no try: nothing was seen, so nothing is set
    /// aside.
    function testNoTriesSetNothingAside() public {
        vm.etch(balancer.planner(), type(ScriptedPlanner).runtimeCode);
        assertEq(_before(), 0, "no try made: nothing set aside");
    }
}
