// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {AssistedCoordCache} from "./AssistedCoordCache.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title OriginARMWithdrawalQueueAssistedBalanceAdapter
/// @author KPK
/// @notice Values an account's OPEN redeem requests on one Origin ARM (e.g. the WETH ARM
///         `0x68025A4615407993A680102b08a23A61D11C657C`). `requestRedeem` moves the shares into the ARM and records a
///         request keyed by a global id, with no per-owner index, so the ids are cached per account (assistant-fed
///         {AssistedCoordCache}; coordinate `abi.encode(uint256 requestId)`) and every read re-verifies them live.
/// @dev **Value per request** (in the ARM's liquidity asset, e.g. WETH): `min(request.assets,
///      convertToAssets(withdrawalRequestShares(id)))`, exactly what `claimRedeem` pays, so the leg is never above the
///      claim. `isLocked` is true until the request is claimable (`claimTimestamp <= now` and
///      `queued <= claimable()`; locked while `claimable()` is unreadable). A request whose withdrawer is not the
///      account, or that is claimed, reports nothing.
///
///      **No double count with {OriginARMsMetaBalanceAdapter}.** The escrowed shares sit at the ARM, not the requester,
///      so the held-share leg excludes them; after the claim the shares are burned and the request reports zero.
///
///      **One immutable ARM.** The ARM is fixed at construction (and its `asset()` must be the reported underlying),
///      so a keeper's `submitFor` can only point at real request ids on that ARM, re-checked on every read.
///      Completeness of the cache relies on the account's roles routing `requestRedeem`/`claimRedeem` through
///      {OriginARMWithdrawalQueueAssistant}, or a keeper calling `submitFor`; a request made outside both is
///      under-reported until submitted. See ADR 0018 / 0030.
contract OriginARMWithdrawalQueueAssistedBalanceAdapter is AssistedCoordCache, IPositionDescribable {
    /// @notice Per-account cap on cached request ids: OWNER_RESERVE (32) for the owner plus 32 for the keeper.
    /// @dev Bounds the read: each matured request costs ~0.37M gas warm (`convertToAssets` and `claimable` each walk
    ///      the ARM's `totalAssets`), so a full cache stays under 30M.
    uint256 public constant MAX_REQUEST_IDS = 64;

    bytes32 private constant PROTOCOL_BRAND = ProtocolIds.ORIGIN;
    bytes32 private constant PROTOCOL_ID = ProtocolIds.ORIGIN;
    bytes32 private constant PROTOCOL_SUB_ID = ProtocolIds.ORIGIN_ARM_WITHDRAWAL;

    /// @notice The Origin ARM whose redeem requests this adapter values.
    address public immutable ARM;

    /// @param arm_             The Origin ARM. Must be a contract whose `asset()` is `underlyingToken_`.
    /// @param underlyingToken_ The ARM's liquidity asset (e.g. WETH), the reported asset.
    /// @param navCalculator_   The NAVCalculator, for asset-registry access.
    /// @param admin_           DEFAULT_ADMIN_ROLE holder (manages SUBMITTER_ROLE).
    constructor(address arm_, address underlyingToken_, address navCalculator_, address admin_)
        AssistedCoordCache(underlyingToken_, navCalculator_, admin_)
    {
        if (arm_ == address(0)) revert InvalidArguments();
        AddressCheckLib.requireContract(arm_, "OriginARM");
        if (IOriginARMQueue(arm_).asset() != underlyingToken_) revert InvalidArgumentsWithContext("ARM asset");
        ARM = arm_;
    }

    //
    // Owner path (msg.sender-keyed; used by the delegatecalled assistant)
    //

    /// @notice Track request `requestId` for the caller; it must be the caller's and unclaimed.
    function submit(uint256 requestId) external {
        _submitCoord(abi.encode(requestId));
    }

    /// @notice Stop tracking `requestId` for the caller; only once it is claimed or no longer the caller's.
    function remove(uint256 requestId) external {
        _removeCoord(abi.encode(requestId));
    }

    /// @notice The request ids cached for `account`.
    function requestIdsOf(address account) external view returns (uint256[] memory ids) {
        bytes[] memory coords = _cachedCoords(account);
        ids = new uint256[](coords.length);
        for (uint256 i; i < coords.length; ++i) {
            ids[i] = abi.decode(coords[i], (uint256));
        }
    }

    /// @notice Liquidity-asset value of request `requestId` for `account` (0 if not the account's open request).
    function requestValue(address account, uint256 requestId) public view returns (uint256 owed, bool claimable) {
        IOriginARMQueue arm = IOriginARMQueue(ARM);
        (address withdrawer, bool claimed, uint40 claimTimestamp, uint128 assets, uint128 queued) =
            arm.withdrawalRequests(requestId);
        if (withdrawer != account || claimed || account == address(0)) return (0, false);
        uint256 atClaim = arm.convertToAssets(arm.withdrawalRequestShares(requestId));
        owed = assets < atClaim ? assets : atClaim;
        claimable = claimTimestamp <= block.timestamp && _queueCovered(arm, queued);
    }

    /// @dev An unreadable `claimable()` reports the request as locked rather than dropping its value.
    function _queueCovered(IOriginARMQueue arm, uint128 queued) private view returns (bool) {
        try arm.claimable() returns (uint256 frontier) {
            return queued <= frontier;
        } catch {
            return false;
        }
    }

    //
    // IPositionDescribable
    //

    /// @inheritdoc IPositionDescribable
    function protocolName() external pure override returns (string memory) {
        return "Origin";
    }

    /// @inheritdoc IPositionDescribable
    /// @dev `["Withdrawal Queue", <ARM symbol>]`; an unreadable symbol collapses to `["Withdrawal Queue"]`.
    function positionLabels(bytes calldata) external view override returns (string[] memory out) {
        try IOriginARMQueue(ARM).symbol() returns (string memory s) {
            if (bytes(s).length > 0) {
                out = new string[](2);
                out[0] = "Withdrawal Queue";
                out[1] = s;
                return out;
            }
        } catch {}
        out = new string[](1);
        out[0] = "Withdrawal Queue";
    }

    /// @inheritdoc AssistedCoordCache
    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return interfaceId == type(IPositionDescribable).interfaceId || super.supportsInterface(interfaceId);
    }

    //
    // AssistedCoordCache hooks
    //

    function _maxCoords() internal pure override returns (uint256) {
        return MAX_REQUEST_IDS;
    }

    function _maxLegsPerCoord() internal pure override returns (uint256) {
        return 1;
    }

    function _coordId(bytes memory coord) internal pure override returns (uint256) {
        return abi.decode(coord, (uint256));
    }

    function _coordLength() internal pure override returns (uint256) {
        return 32;
    }

    /// @dev Write-time: the request must exist, belong to `account` and be unclaimed.
    function _validateCoord(address account, bytes memory coord) internal view override {
        uint256 requestId = abi.decode(coord, (uint256));
        IOriginARMQueue arm = IOriginARMQueue(ARM);
        if (requestId >= arm.nextWithdrawalIndex()) revert CoordinateNotOwned(account, requestId);
        (address withdrawer, bool claimed,,,) = arm.withdrawalRequests(requestId);
        if (withdrawer != account || claimed) revert CoordinateNotOwned(account, requestId);
    }

    /// @dev Owner path: removable once claimed or not the account's; an unreadable request is kept.
    function _removable(address account, bytes memory coord) internal view override returns (bool) {
        return _isDead(account, coord);
    }

    /// @dev Only a successful read showing the request claimed or not the account's.
    function _isDead(address account, bytes memory coord) internal view override returns (bool) {
        uint256 requestId = abi.decode(coord, (uint256));
        try IOriginARMQueue(ARM).withdrawalRequests(requestId) returns (
            address withdrawer, bool claimed, uint40, uint128, uint128
        ) {
            return claimed || withdrawer != account;
        } catch {
            return false;
        }
    }

    /// @dev One `Supplied` leg under `positionId = abi.encode(ARM)`, `positionInstanceId = requestId`; none when zero.
    function _valueCoord(address account, bytes memory coord, INAVCalculator.Asset memory underlying)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory legs)
    {
        uint256 requestId = abi.decode(coord, (uint256));
        (uint256 owed, bool claimable) = requestValue(account, requestId);
        if (owed == 0) return new INAVCalculator.PositionBalance[](0);
        legs = new INAVCalculator.PositionBalance[](1);
        legs[0] = INAVCalculator.PositionBalance({
            balanceAsset: underlying,
            balanceAdapter: address(this),
            amount: owed,
            isDebt: false,
            protocolBrand: PROTOCOL_BRAND,
            protocolId: PROTOCOL_ID,
            protocolSubId: PROTOCOL_SUB_ID,
            positionId: abi.encode(ARM),
            positionKind: PositionKind.Supplied,
            isLocked: !claimable,
            positionInstanceId: bytes32(requestId)
        });
    }
}

/// @notice Minimal read surface of an Origin ARM's redeem queue.
interface IOriginARMQueue {
    function asset() external view returns (address);
    function symbol() external view returns (string memory);
    function nextWithdrawalIndex() external view returns (uint256);
    function withdrawalRequests(uint256 requestId)
        external
        view
        returns (address withdrawer, bool claimed, uint40 claimTimestamp, uint128 assets, uint128 queued);
    /// @dev Reverts for `requestId >= nextWithdrawalIndex`.
    function withdrawalRequestShares(uint256 requestId) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    /// @notice Cumulative queued shares the ARM can pay out now.
    function claimable() external view returns (uint256);
}
