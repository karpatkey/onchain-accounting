// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MetaBalanceAdapter} from "../MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title Flex Trove Managers Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter for Flex (flexmeow/flex-contracts) troves. The instance coordinate is a Flex
///         `TroveManager` address (e.g. the wstETH/WETH market `0x5fF405CC51705D609F7F2CCc2Bb36a66675938fC`). Per
///         trove the account owns, it reports two legs under `positionId = abi.encode(troveManager)`, with the trove
///         id in `positionInstanceId`:
///           - **collateral**: `Collateral`, `isDebt = false`, `troves(id).collateral` in `collateral_token()`;
///           - **debt**: `Borrowed`, `isDebt = true`, `get_trove_debt_after_interest(id)` in `borrow_token()`, i.e.
///             the stored debt (which already includes the non-refundable upfront fee) plus interest accrued up to
///             this block. That is the exact amount `close_trove` pulls to repay the trove.
/// @dev **How troves are found, with no index.** Flex keeps no owner-to-troves list. A trove id is
///      `uint256(keccak256(abi.encode(opener, owner_index)))`, where `opener` is the `open_trove` caller. Each
///      `(opener, owner_index)` pair is single-use: `open_trove` requires `status == empty`, and a closed or liquidated
///      trove keeps its CLOSED / LIQUIDATED status forever. Troves cannot be transferred. So for `account` this
///      adapter derives the ids for `owner_index = 0 .. MAX_OWNER_INDEX - 1` and reads each one.
///
///      A trove counts only when `owner == account` and its status is ACTIVE or ZOMBIE. A zombie trove (redeemed
///      below `min_debt`, out of the sorted list) still holds the owner's collateral and any remaining debt until
///      `close_zombie_trove`, so it is valued like an active one. A CLOSED or LIQUIDATED trove has an empty struct:
///      its collateral went back to the closer, or to the owner's wallet after a liquidation, where the wallet
///      adapter sees it.
///
///      **What this does NOT see, by construction.** (1) A trove `account` opened at `owner_index >= MAX_OWNER_INDEX`.
///      That trove's borrowed tokens sit in the wallet while its debt is invisible, so the account would be
///      OVERSTATED by the debt. (2) A trove another address opened with `owner = account`: its id is keyed by the
///      opener, not by `account`. That is an under-report (a gift the NAV does not count). Both are closed one layer
///      up, in the portfolio Safe's roles: `open_trove` must be scoped to `owner_index < MAX_OWNER_INDEX` and to
///      `owner == avatar` (or the default). This repo cannot enforce that.
///
///      **Fail closed.** Every TroveManager read is a plain high-level call. A revert drops the whole instance,
///      collateral and debt together, through the base's per-instance isolation; since a trove holds more
///      collateral than debt (CR >= `minimum_collateral_ratio` at open), that is an under-report. A debt this adapter
///      cannot price never leaves the collateral standing alone: if `borrow_token()` is not a registered NAV asset
///      and any counted trove carries debt, the instance reports nothing (the Morpho markets rule).
contract FlexTroveManagersMetaBalanceAdapter is MetaBalanceAdapter {
    /// @notice Number of `owner_index` values scanned per account per TroveManager: ids for indices `0 .. 31`.
    /// @dev Each index costs one `troves(id)` read: about 8 cold SLOADs (~19k gas) for an unused index. A larger
    ///      window costs gas on every NAV read; a smaller one runs out sooner, since indices are single-use.
    uint256 public constant MAX_OWNER_INDEX = 32;

    /// @dev Flex `Status` flag values (Vyper `flag`: 1 << declaration order).
    uint256 internal constant STATUS_ACTIVE = 1;
    uint256 internal constant STATUS_ZOMBIE = 2;

    /// @param navCalculator_ The NAVCalculator contract for asset-registry access.
    constructor(address navCalculator_) MetaBalanceAdapter(navCalculator_) {}

    //
    // Discovery and valuation (public views, for monitoring and tests)
    //

    /// @notice The trove id `opener` gets for `ownerIndex` on any Flex TroveManager.
    function troveId(address opener, uint256 ownerIndex) public pure returns (uint256) {
        return uint256(keccak256(abi.encode(opener, ownerIndex)));
    }

    /// @notice Ids, collateral and debt (after interest) of every live trove `account` opened and owns on
    ///         `troveManager`, for `owner_index < MAX_OWNER_INDEX`. Zero account → empty.
    function accountTroves(address troveManager, address account)
        public
        view
        returns (uint256[] memory ids, uint256[] memory collateral, uint256[] memory debt)
    {
        uint256[] memory tIds = new uint256[](MAX_OWNER_INDEX);
        uint256[] memory tColl = new uint256[](MAX_OWNER_INDEX);
        uint256[] memory tDebt = new uint256[](MAX_OWNER_INDEX);
        uint256 n;
        if (account != address(0)) {
            IFlexTroveManager tm = IFlexTroveManager(troveManager);
            for (uint256 i; i < MAX_OWNER_INDEX; ++i) {
                uint256 id = troveId(account, i);
                IFlexTroveManager.Trove memory t = tm.troves(id);
                if (t.owner != account) continue;
                if (t.status != STATUS_ACTIVE && t.status != STATUS_ZOMBIE) continue;
                tIds[n] = id;
                tColl[n] = t.collateral;
                tDebt[n] = tm.get_trove_debt_after_interest(id);
                ++n;
            }
        }
        ids = new uint256[](n);
        collateral = new uint256[](n);
        debt = new uint256[](n);
        for (uint256 j; j < n; ++j) {
            ids[j] = tIds[j];
            collateral[j] = tColl[j];
            debt[j] = tDebt[j];
        }
    }

    //
    // MetaBalanceAdapter hooks
    //

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Per counted trove: a `Collateral` leg and a `Borrowed` debt leg, zero amounts omitted, the trove id in
    ///      `positionInstanceId`. `assetFilter` is a projection only (the NAV always passes `address(0)`): it selects
    ///      the legs in that asset and does not trigger the unpriceable-debt guard, which keys on registration.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        address tm = _toAddress(instance);
        address collToken = IFlexTroveManager(tm).collateral_token();
        address debtToken = IFlexTroveManager(tm).borrow_token();

        (INAVCalculator.Asset memory collAsset, bool collReg) = _getAssetInfo(collToken);
        (INAVCalculator.Asset memory debtAsset, bool debtReg) = _getAssetInfo(debtToken);
        bool collEligible = collReg && (assetFilter == address(0) || assetFilter == collToken);
        bool debtEligible = debtReg && (assetFilter == address(0) || assetFilter == debtToken);
        if (!collEligible && !debtEligible) return positions;

        (uint256[] memory ids, uint256[] memory coll, uint256[] memory debt) = accountTroves(tm, account);

        // Never report collateral without the debt against it: an unpriceable debt drops the whole instance.
        if (!debtReg) {
            for (uint256 j; j < ids.length; ++j) {
                if (debt[j] > 0) return new INAVCalculator.PositionBalance[](0);
            }
        }

        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](ids.length * 2);
        bytes memory pid = _instancePositionId(instance);
        uint256 count;
        for (uint256 j; j < ids.length; ++j) {
            if (collEligible && coll[j] > 0) {
                temp[count] = _leg(collAsset, coll[j], false, pid, PositionKind.Collateral);
                temp[count++].positionInstanceId = bytes32(ids[j]);
            }
            if (debtEligible && debt[j] > 0) {
                temp[count] = _leg(debtAsset, debt[j], true, pid, PositionKind.Borrowed);
                temp[count++].positionInstanceId = bytes32(ids[j]);
            }
        }
        positions = new INAVCalculator.PositionBalance[](count);
        for (uint256 k; k < count; ++k) {
            positions[k] = temp[k];
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        address tm = _toAddress(instance);
        assets = new address[](2);
        assets[0] = IFlexTroveManager(tm).collateral_token();
        assets[1] = IFlexTroveManager(tm).borrow_token();
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `["Market", "<collateral symbol>/<borrow symbol>"]` (e.g. `["Market", "wstETH/WETH"]`). Fail-open: an
    ///      unreadable TroveManager collapses to `["Market"]`, an unreadable token symbol to `"?"`.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        (address tm, bool ok) = _pidAddress(pid);
        if (!ok) return new string[](0);
        // A call to an address with no code fails in this frame (empty return data), where `catch` cannot see it.
        if (tm.code.length == 0) return _labels("Market", "");
        address[] memory tokens = new address[](2);
        try IFlexTroveManager(tm).collateral_token() returns (address c) {
            tokens[0] = c;
        } catch {
            return _labels("Market", "");
        }
        try IFlexTroveManager(tm).borrow_token() returns (address b) {
            tokens[1] = b;
        } catch {
            return _labels("Market", "");
        }
        return _labels("Market", _joinTokenSymbols(tokens));
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.FLEX;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.FLEX;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.FLEX_TROVES;
    }
}

/// @notice Minimal read surface of a Flex TroveManager (Vyper 0.4.3, `src/trove_manager.vy` at flex-contracts
///         commit ac0835f).
interface IFlexTroveManager {
    /// @dev Field order of the Vyper `Trove` struct; `status` is a Vyper flag (ACTIVE=1, ZOMBIE=2, CLOSED=4,
    ///      LIQUIDATED=8), ABI-encoded as uint256.
    struct Trove {
        uint256 debt;
        uint256 collateral;
        uint256 annual_interest_rate;
        uint64 last_debt_update_time;
        uint64 last_debt_increase_time;
        uint64 last_interest_rate_adj_time;
        address owner;
        uint256 status;
    }

    function troves(uint256 troveId) external view returns (Trove memory);
    /// @notice Stored debt plus interest accrued since `last_debt_update_time`, rounded down.
    function get_trove_debt_after_interest(uint256 troveId) external view returns (uint256);
    function collateral_token() external view returns (address);
    function borrow_token() external view returns (address);
}
