// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexVenueAdapter } from "../../interfaces/IIndexVenueAdapter.sol";

interface IIndexPoolsVenueAccess {
    function liquidity() external view returns (ISzrLiquidityVenueAccess);
    function protocol() external view returns (address);
    function idOf(address share) external view returns (uint256);
    function totalSupply(uint256 id) external view returns (uint256);
    function isVenue(address venue) external view returns (bool);
    function venueOf(address venue) external view returns (address adapter, uint256 since);
    function isAdapter(address adapter) external view returns (bool);
}

interface ISzrLiquidityVenueAccess {
    function manager() external view returns (address);
}

interface IIndexPoolsVenueAux {
    function feeTokens(uint256 id) external view returns (address[] memory);
    function collectFor(uint256 id, address venue, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
}

interface IUniswapV2PairVenue {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
}

interface IUniswapV2FactoryVenue {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/// @notice V2 LP staking and fee distribution for registered IndexPools venues.
/// @dev Spec: `docs/specs/uniswap-v2-venue-adapter.md`.
contract UniswapVenueAdapter is IIndexVenueAdapter, ReentrancyGuard {
    error InvalidIndexPools();
    error InvalidFactory();
    error NotManager();
    error InvalidVenue();
    error AdapterNotApproved();
    error InvalidAmount();
    error InvalidIndexId();
    error InexactTransfer();
    error InvalidAmounts();

    uint256 private constant Q128 = 1 << 128;

    IIndexPoolsVenueAccess public immutable indexPools;
    address public immutable protocol;

    mapping(address factory => bool approved) public v2FactoryApproved;
    mapping(address pair => mapping(address holder => uint256 amount)) public staked;
    mapping(address pair => uint256 amount) public totalStaked;
    mapping(address token => uint256 amount) public protocolOwed;

    mapping(address pair => mapping(uint256 id => mapping(address token => uint256 acc))) public
        rewardPerStake;
    mapping(
        address pair
            => mapping(
            uint256 id => mapping(address holder => mapping(address token => uint256))
        )
    ) public rewardCheckpoint;
    mapping(
        address pair
            => mapping(
            uint256 id => mapping(address holder => mapping(address token => uint256))
        )
    ) public accruedScaled;

    event V2FactorySet(address indexed factory, bool approved);
    event Staked(address indexed pair, address indexed holder, uint256 amount);
    event Unstaked(address indexed pair, address indexed holder, uint256 amount);
    event Harvested(address indexed pair, uint256 indexed id, address token, uint256 amount);
    event Claimed(address indexed pair, uint256 indexed id, address indexed holder);
    event ProtocolPaid(address indexed token, uint256 amount);

    constructor(IIndexPoolsVenueAccess indexPools_) {
        if (address(indexPools_).code.length == 0) revert InvalidIndexPools();
        address protocol_ = indexPools_.protocol();
        if (protocol_ == address(0)) revert InvalidIndexPools();
        indexPools = indexPools_;
        protocol = protocol_;
    }

    function isVenue(address pair) external view returns (bool) {
        if (pair.code.length == 0) return false;
        address factory = IUniswapV2PairVenue(pair).factory();
        if (!v2FactoryApproved[factory]) return false;
        address token0 = IUniswapV2PairVenue(pair).token0();
        address token1 = IUniswapV2PairVenue(pair).token1();
        if (_shareId(token0) == 0) {
            if (_shareId(token1) == 0) return false;
        }
        return IUniswapV2FactoryVenue(factory).getPair(token0, token1) == pair;
    }

    function setV2Factory(address factory, bool approved) external {
        if (msg.sender != indexPools.liquidity().manager()) revert NotManager();
        if (factory == address(0)) revert InvalidFactory();
        if (factory.code.length == 0) revert InvalidFactory();
        v2FactoryApproved[factory] = approved;
        emit V2FactorySet(factory, approved);
    }

    function stake(address pair, uint256 amount) external nonReentrant {
        _requireRegisteredVenue(pair, true);
        if (!indexPools.isAdapter(address(this))) revert AdapterNotApproved();
        if (amount == 0) revert InvalidAmount();
        _checkpoint(pair);
        _settle(pair, _pairIds(pair), msg.sender);
        uint256 beforeBalance = SafeTransferLib.balanceOf(pair, address(this));
        SafeTransferLib.safeTransferFrom(pair, msg.sender, address(this), amount);
        if (SafeTransferLib.balanceOf(pair, address(this)) != beforeBalance + amount) {
            revert InexactTransfer();
        }
        staked[pair][msg.sender] += amount;
        totalStaked[pair] += amount;
        emit Staked(pair, msg.sender, amount);
    }

    /// @notice Leaving needs only a registered pair, so a move or a revoke never traps a
    /// stake. Collects the pair's fees first while this adapter still owns it.
    function unstake(address pair, uint256 amount) external nonReentrant {
        if (!indexPools.isVenue(pair)) revert InvalidVenue();
        if (amount == 0) revert InvalidAmount();
        _checkpoint(pair);
        _unstake(pair, amount);
    }

    /// @notice `unstake` without collecting, for when a fee token blocks the collect. The
    /// caller gives up their part of fees not yet collected to the remaining stakers.
    function unstakeWithoutHarvest(address pair, uint256 amount) external nonReentrant {
        if (!indexPools.isVenue(pair)) revert InvalidVenue();
        if (amount == 0) revert InvalidAmount();
        _unstake(pair, amount);
    }

    function harvest(address pair) external nonReentrant {
        _requireRegisteredVenue(pair, false);
        _checkpoint(pair);
    }

    function claim(address pair, uint256 indexId)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        if (!indexPools.isVenue(pair)) revert InvalidVenue();
        _checkpoint(pair);
        uint256[] memory ids = _pairIds(pair);
        if (!_contains(ids, indexId)) revert InvalidIndexId();
        _settleOne(pair, indexId, msg.sender);
        address[] memory tokens = IIndexPoolsVenueAux(address(indexPools)).feeTokens(indexId);
        amounts = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; i++) {
            uint256 scaled = accruedScaled[pair][indexId][msg.sender][tokens[i]];
            uint256 amount = scaled / Q128;
            if (amount == 0) continue;
            accruedScaled[pair][indexId][msg.sender][tokens[i]] = scaled - amount * Q128;
            amounts[i] = amount;
            SafeTransferLib.safeTransfer(tokens[i], msg.sender, amount);
        }
        emit Claimed(pair, indexId, msg.sender);
    }

    function earned(address pair, uint256 indexId, address holder)
        external
        view
        returns (address[] memory tokens, uint256[] memory amounts)
    {
        tokens = IIndexPoolsVenueAux(address(indexPools)).feeTokens(indexId);
        amounts = new uint256[](tokens.length);
        uint256 balance = staked[pair][holder];
        for (uint256 i; i < tokens.length; i++) {
            address token = tokens[i];
            uint256 acc = rewardPerStake[pair][indexId][token];
            uint256 paid = rewardCheckpoint[pair][indexId][holder][token];
            uint256 scaled = accruedScaled[pair][indexId][holder][token];
            if (acc > paid) scaled += FixedPointMathLib.fullMulDiv(balance, acc - paid, 1);
            amounts[i] = scaled / Q128;
        }
    }

    function payProtocol(address token) external nonReentrant {
        uint256 amount = protocolOwed[token];
        if (amount == 0) return;
        protocolOwed[token] = 0;
        SafeTransferLib.safeTransfer(token, protocol, amount);
        emit ProtocolPaid(token, amount);
    }

    function _checkpoint(address pair) private {
        if (!indexPools.isAdapter(address(this))) return;
        // After a move the fees not yet collected belong to the pair's new adapter.
        (address adapter,) = _venueOf(pair);
        if (adapter != address(this)) return;
        uint256[] memory ids = _pairIds(pair);
        uint256 stakers = totalStaked[pair];
        for (uint256 i; i < ids.length; i++) {
            if (indexPools.totalSupply(ids[i]) == 0) continue;
            _collectOne(pair, ids[i], stakers);
        }
    }

    /// Credits what arrived rather than what `collectFor` reports, so a token that takes a
    /// fee on transfer never leaves this adapter owing more than it holds. Measuring around
    /// this one call also keeps staked LP principal out when a fee token is the LP token.
    function _collectOne(address pair, uint256 id, uint256 stakers) private {
        address[] memory tokens = IIndexPoolsVenueAux(address(indexPools)).feeTokens(id);
        uint256[] memory before = new uint256[](tokens.length);
        for (uint256 j; j < tokens.length; j++) {
            before[j] = SafeTransferLib.balanceOf(tokens[j], address(this));
        }
        uint256[] memory amounts =
            IIndexPoolsVenueAux(address(indexPools)).collectFor(id, pair, tokens);
        if (amounts.length != tokens.length) revert InvalidAmounts();
        for (uint256 j; j < tokens.length; j++) {
            // A token listed twice arrived once; its first entry takes the whole difference.
            if (_listedBefore(tokens, j)) continue;
            uint256 afterBalance = SafeTransferLib.balanceOf(tokens[j], address(this));
            if (afterBalance <= before[j]) continue;
            uint256 amount = afterBalance - before[j];
            if (stakers == 0) {
                protocolOwed[tokens[j]] += amount;
            } else {
                rewardPerStake[
                    pair
                ][id][tokens[j]] += FixedPointMathLib.fullMulDiv(amount, Q128, stakers);
            }
            emit Harvested(pair, id, tokens[j], amount);
        }
    }

    function _listedBefore(address[] memory tokens, uint256 index) private pure returns (bool) {
        for (uint256 k; k < index; k++) {
            if (tokens[k] == tokens[index]) return true;
        }
        return false;
    }

    function _unstake(address pair, uint256 amount) private {
        _settle(pair, _pairIds(pair), msg.sender);
        uint256 balance = staked[pair][msg.sender];
        if (amount > balance) revert InvalidAmount();
        staked[pair][msg.sender] = balance - amount;
        totalStaked[pair] -= amount;
        uint256 beforeBalance = SafeTransferLib.balanceOf(pair, msg.sender);
        SafeTransferLib.safeTransfer(pair, msg.sender, amount);
        if (SafeTransferLib.balanceOf(pair, msg.sender) != beforeBalance + amount) {
            revert InexactTransfer();
        }
        emit Unstaked(pair, msg.sender, amount);
    }

    function _settle(address pair, uint256[] memory ids, address holder) private {
        for (uint256 i; i < ids.length; i++) _settleOne(pair, ids[i], holder);
    }

    function _settleOne(address pair, uint256 id, address holder) private {
        address[] memory tokens = IIndexPoolsVenueAux(address(indexPools)).feeTokens(id);
        uint256 balance = staked[pair][holder];
        for (uint256 i; i < tokens.length; i++) {
            address token = tokens[i];
            uint256 acc = rewardPerStake[pair][id][token];
            uint256 paid = rewardCheckpoint[pair][id][holder][token];
            if (acc > paid) {
                accruedScaled[
                    pair
                ][id][holder][token] += FixedPointMathLib.fullMulDiv(balance, acc - paid, 1);
                rewardCheckpoint[pair][id][holder][token] = acc;
            }
        }
    }

    function _pairIds(address pair) private view returns (uint256[] memory ids) {
        ids = new uint256[](2);
        uint256 count;
        uint256 first = _shareId(IUniswapV2PairVenue(pair).token0());
        uint256 second = _shareId(IUniswapV2PairVenue(pair).token1());
        if (first != 0) ids[count++] = first;
        if (second != 0) {
            if (second != first) ids[count++] = second;
        }
        assembly ("memory-safe") {
            mstore(ids, count)
        }
    }

    function _shareId(address token) private view returns (uint256) {
        return indexPools.idOf(token);
    }

    function _requireRegisteredVenue(address pair, bool requireApprovedFactory) private view {
        if (requireApprovedFactory) {
            if (!this.isVenue(pair)) revert InvalidVenue();
        }
        (address adapter,) = _venueOf(pair);
        if (adapter != address(this)) revert InvalidVenue();
        if (!indexPools.isVenue(pair)) revert InvalidVenue();
    }

    function _venueOf(address pair) private view returns (address adapter, uint256 since) {
        return indexPools.venueOf(pair);
    }

    function _contains(uint256[] memory ids, uint256 target) private pure returns (bool) {
        for (uint256 i; i < ids.length; i++) {
            if (ids[i] == target) return true;
        }
        return false;
    }
}
