// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexToken, MockIndexHook } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev Spends every unit of gas it is given.
contract Spinner {
    fallback() external {
        while (true) { }
    }
}

/// @dev Claims to be a pool of the balancer, so that `sweep` would read its tokens if it
/// did not ask the factory first.
contract PosingPool {
    address public hook;

    constructor(address hook_) {
        hook = hook_;
    }

    function tokens() external pure returns (address[] memory) {
        return new address[](2);
    }
}

/// @dev `sweep(pool)` of `docs/specs/index-audit-ready.md`, section 5.
contract IndexBalancerSweepTest is BalancerWorld {
    address internal unit;
    address[] internal list;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        unit = address(new IndexToken(18));
        _readyToken(unit);
        uint8[] memory places = new uint8[](3);
        (places[0], places[1], places[2]) = (18, 18, 18);
        list = _tokens(places);
        _ready(list);
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (1600e18, 1200e18, 1200e18);
        pool = _hooked(list, _thirds(), amounts);
    }

    /// Weights that sum to one, the first heavier, all three priced alike by the amounts.
    function _thirds() internal pure returns (uint256[] memory weights) {
        weights = new uint256[](3);
        (weights[0], weights[1], weights[2]) = (4e17, 3e17, 3e17);
    }

    /// Venues for the three tokens at `prices`, deep.
    function _venues(uint256[3] memory prices) internal {
        for (uint256 index; index < 3; index++) {
            _attachRoutes(
                pool,
                unit,
                list[index],
                _routes(_venue(list[index], unit, prices[index], DEEP, 3000)),
                1e15,
                0
            );
        }
    }

    /// Gaps on two pairs: one sweep balances both, leaving the pool as the same pairs'
    /// `balance` calls in list order do, and the caller holds no more than before.
    function testASweepBalancesEveryPairAsBalanceDoes() public {
        _venues([uint256(1.05e18), 1e18, 1.05e18]);
        uint256 snapshot = vm.snapshotState();
        uint256 paid;
        for (uint256 first; first < 3; first++) {
            for (uint256 second = first + 1; second < 3; second++) {
                if (balancer.balance(address(pool), list[first], list[second]) != 0) paid++;
            }
        }
        uint256[] memory expected = pool.balances();
        vm.revertToState(snapshot);
        uint256[] memory held = _held();
        assertEq(balancer.sweep(address(pool)), paid, "the same pairs paid");
        assertGe(paid, 2, "two pairs had gaps");
        uint256[] memory after_ = pool.balances();
        for (uint256 index; index < 3; index++) {
            assertEq(after_[index], expected[index], "as the balance calls left it");
        }
        uint256[] memory heldAfter = _held();
        for (uint256 index; index < 4; index++) {
            assertEq(heldAfter[index], held[index], "the caller gained nothing");
        }
    }

    /// No gap: nothing paid and nothing changed.
    function testASweepWithNoGapChangesNothing() public {
        _venues([uint256(1e18), 1e18, 1e18]);
        uint256[] memory before = pool.balances();
        assertEq(balancer.sweep(address(pool)), 0, "nothing paid");
        uint256[] memory after_ = pool.balances();
        for (uint256 index; index < 3; index++) {
            assertEq(after_[index], before[index], "unchanged");
        }
    }

    /// A contract posing as one of the balancer's pools and a pool of the factory on another
    /// hook: zero, and neither's tokens are read.
    function testUnknownPoolsAreNotRead() public {
        PosingPool posing = new PosingPool(address(balancer));
        vm.expectCall(address(posing), abi.encodeWithSelector(PosingPool.tokens.selector), 0);
        assertEq(balancer.sweep(address(posing)), 0, "an unknown pool");
        MockIndexHook other = new MockIndexHook();
        IndexPool elsewhere = _create(list, _thirds(), FEE, address(other), HOOK_GAS);
        vm.expectCall(address(elsewhere), abi.encodeWithSelector(IndexPool.tokens.selector), 0);
        assertEq(balancer.sweep(address(elsewhere)), 0, "a pool on another hook");
    }

    /// The first token burns all the gas of any transfer of it, and a pool gives its hook
    /// 1.5M: its two pairs burn no more than that each, and the last pair is still balanced
    /// on what is left of `SWEEP_GAS`. Without the cap the first pairs take nearly all of it.
    function testAPairThatBurnsItsAllowanceDoesNotStopTheNext() public {
        pool = _create(
            list, _thirds(), FEE, address(balancer), amsterdam ? AMS_ALLOWANCE : 1_500_000
        );
        uint256[] memory amounts = new uint256[](3);
        (amounts[0], amounts[1], amounts[2]) = (1600e18, 1200e18, 1200e18);
        for (uint256 index; index < 3; index++) {
            IndexToken(list[index]).approve(address(pool), type(uint256).max);
        }
        pool.start(amounts, 1e24, FAR);
        _venues([uint256(1.1e18), 1.05e18, 1e18]);
        IndexToken(list[0]).setReenter(address(new Spinner()), "");
        vm.recordLogs();
        uint256 paid =
            balancer.sweep{ gas: amsterdam ? AMS_SWEEP_GAS : SWEEP_GAS }(address(pool));
        assertGe(paid, 1, "a pair paid");
        assertTrue(_balanced(list[1], list[2]), "the last pair was balanced");
    }

    uint256 internal constant SWEEP_GAS = 7_000_000;
    /// Under Amsterdam's rules a pair needs about 2M for its first try, so a pool's allowance
    /// of 1.5M pays nothing; the pair that is not burnt needs an allowance of 4M (3M is not
    /// enough) and the sweep room for two burnt pairs and that one.
    uint32 internal constant AMS_ALLOWANCE = 4_000_000;
    uint256 internal constant AMS_SWEEP_GAS = 16_000_000;

    /// Sent 150,000 gas, too little for a pair, a sweep returns zero without reverting and
    /// writes nothing to the balancer's storage.
    function testTooLittleGasEndsTheSweepQuietly() public {
        _venues([uint256(1.05e18), 1e18, 1.05e18]);
        vm.record();
        assertEq(balancer.sweep{ gas: 150_000 }(address(pool)), 0, "nothing paid");
        (, bytes32[] memory writes) = vm.accesses(address(balancer));
        assertEq(writes.length, 0, "nothing written");
    }

    /// From inside a balancer call, a sweep does nothing: a token of the pair calls it when
    /// the cycle moves it, and is answered zero.
    function testASweepFromInsideABalancerCallDoesNothing() public {
        _venues([uint256(1.05e18), 1e18, 1e18]);
        IndexToken(list[0])
            .setReenter(address(balancer), abi.encodeCall(IndexBalancer.sweep, (address(pool))));
        assertGt(balancer.balance(address(pool), list[0], list[1]), 0, "balanced");
        assertTrue(IndexToken(list[0]).reentered(), "called from inside");
        assertTrue(IndexToken(list[0]).reenterOk(), "no revert");
        assertEq(abi.decode(IndexToken(list[0]).reenterResult(), (uint256)), 0, "nothing");
    }

    /// The caller's balances of the pool's tokens and the unit.
    function _held() internal view returns (uint256[] memory held) {
        held = new uint256[](4);
        for (uint256 index; index < 3; index++) {
            held[index] = IndexToken(list[index]).balanceOf(address(this));
        }
        held[3] = IndexToken(unit).balanceOf(address(this));
    }

    /// Whether a cycle on `one` and `two` was balanced since recording began.
    function _balanced(address one, address two) internal returns (bool found) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            address pay = address(uint160(uint256(logs[index].topics[2])));
            address take = address(uint160(uint256(logs[index].topics[3])));
            if (pay == one) {
                if (take == two) found = true;
            }
            if (pay == two) {
                if (take == one) found = true;
            }
        }
    }
}
