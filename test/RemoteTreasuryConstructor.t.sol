// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { HookAuthority } from "../src/HookAuthority.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";

/// @dev Built through `maker` (`new`), so the exact error of each refusal can be checked.
contract RemoteTreasuryConstructorTest is RemoteWorld {
    function _pairedPools(ISzrLiquidity auth) internal returns (ITreasuryPools) {
        address[] memory none = new address[](0);
        address predicted = vm.computeCreateAddress(address(maker), vm.getNonce(address(maker)));
        address aux =
            deployCode("IndexPoolsAux.sol:IndexPoolsAux", abi.encode(auth, predicted, none));
        address made = deployCode(
            "IndexPools.sol:IndexPools", abi.encode(auth, predicted, aux, none, none)
        );
        return ITreasuryPools(made);
    }

    function _make(
        ISzrLiquidity auth,
        address pm,
        address wrapped,
        ITreasuryPools pool_,
        address homeTr,
        uint256 chain
    ) internal {
        maker.make(
            auth, IPoolManager(pm), wrapped, IMetricFactory(address(0)), pool_, homeTr, chain
        );
    }

    function test_eachZeroIsRefusedWithItsError() public {
        ISzrLiquidity auth = ISzrLiquidity(address(authority));
        address pm = address(manager);
        address w = address(weth);

        ITreasuryPools p1 = _pairedPools(auth);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        _make(auth, address(0), w, p1, home, HOME_CHAIN);

        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        _make(auth, pm, w, ITreasuryPools(address(0)), home, HOME_CHAIN);

        ITreasuryPools p2 = _pairedPools(auth);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        _make(auth, pm, address(0), p2, home, HOME_CHAIN);

        ITreasuryPools p3 = _pairedPools(auth);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        _make(auth, pm, w, p3, address(0), HOME_CHAIN);

        ITreasuryPools p4 = _pairedPools(auth);
        vm.expectRevert(RemoteTreasury.ZeroChain.selector);
        _make(auth, pm, w, p4, home, 0);
    }

    function test_wrongPoolsIsRefused() public {
        ISzrLiquidity auth = ISzrLiquidity(address(authority));
        address pm = address(manager);
        address w = address(weth);

        // `pools` already points at `treasury`, not a newly deployed contract.
        vm.expectRevert(TreasuryPoolsRoutes.WrongPools.selector);
        _make(auth, pm, w, ITreasuryPools(address(pools)), home, HOME_CHAIN);

        // A pools singleton wired to another authority reverts `WrongPools`.
        HookAuthority other = new HookAuthority(address(manager), address(weth), address(this));
        ITreasuryPools wrongAuth = _pairedPools(ISzrLiquidity(address(other)));
        vm.expectRevert(TreasuryPoolsRoutes.WrongPools.selector);
        _make(auth, pm, w, wrongAuth, home, HOME_CHAIN);
    }
}
