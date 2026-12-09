// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {ISickleFactory} from "./ISickleFactory.sol";
import {SickleLib} from "./SickleLib.sol";

/// @title HolderFilingConsent
/// @author KPK
/// @notice Who may write into a holder's discovery index: the holder itself, the holder's verified vfat Sickle
///         owner, or a filer either of them approved with {setFiler}. Nobody else.
///
/// @dev **WHY FILING NEEDS CONSENT.** The discovery indexes feed a bounded walk: the adapter values at most a fixed
///      number of filed entries per (holder, pool). With open filing, a third party can gift dust positions to a
///      Sickle and file them ahead of the real ones, and every entry the read path still finds live cannot be pruned,
///      so the real positions are evicted from valuation for good. Ownership checks at write time do not help — a
///      gifted position really IS owned by the holder. The only party whose word separates a gift from a position
///      the fund opened is the fund, so writes into its buckets need the fund's consent.
///
/// @dev **WHY THE SICKLE OWNER CAN CONSENT FOR THE SICKLE.** The positions are held by the Sickle, but the Sickle is a
///      vfat proxy that cannot be made to call an arbitrary contract; the Safe that owns it can. The owner is admitted
///      only on the same two-way check the balance adapters use ({SickleLib.ownerOfSickle}), so naming yourself as a
///      Sickle's owner is not enough — the factory must map you back to it.
///
/// @dev **WHY APPROVED FILERS EXIST.** Every rebalance mints a new position that must be filed before it counts;
///      routing each of those through a Safe transaction is exactly where coverage gaps opened in practice. A principal
///      approves a keeper once, and the keeper files from then on. An approval is keyed by the approving principal,
///      so the holder's filers and the Sickle owner's filers are independent; revoking is one {setFiler} call.
abstract contract HolderFilingConsent {
    /// @notice Storage/semantics generation. The v1 indexes (open filing, one unbounded list per holder) are not
    ///         readable through the v2 interfaces; a consumer checks this before trusting an index address.
    uint256 public constant INDEX_VERSION = 2;

    /// @notice vfat's `SickleFactory`, used to verify a Sickle's owner. `address(0)` on a chain without vfat, in which
    ///         case only a holder and its own approved filers can consent.
    ISickleFactory public immutable SICKLE_FACTORY;

    /// @notice principal → filer → approved. `principal` is the holder, or a verified Sickle owner acting for its
    ///         Sickle.
    mapping(address principal => mapping(address filer => bool)) public isFiler;

    event FilerSet(address indexed principal, address indexed filer, bool approved);

    /// @notice `caller` has no standing to write into `holder`'s buckets.
    error NotAuthorised(address caller, address holder);

    /// @param sickleFactory_ vfat SickleFactory for this chain, or `address(0)` for none. Must be a contract if set.
    constructor(address sickleFactory_) {
        if (sickleFactory_ != address(0)) AddressCheckLib.requireContract(sickleFactory_, "SickleFactory");
        SICKLE_FACTORY = ISickleFactory(sickleFactory_);
    }

    /// @notice Approve or revoke `filer` to file on behalf of the caller (and, if the caller owns a Sickle, on behalf
    ///         of that Sickle).
    function setFiler(address filer, bool approved) external {
        isFiler[msg.sender][filer] = approved;
        emit FilerSet(msg.sender, filer, approved);
    }

    /// @notice Whether `caller` may file, unfile or dismiss in `holder`'s buckets.
    /// @dev The Sickle-owner branch costs two bounded staticcalls and runs only when the cheap storage checks fail.
    function canFile(address caller, address holder) public view returns (bool) {
        if (caller == holder || isFiler[holder][caller]) return true;
        address owner = SickleLib.ownerOfSickle(SICKLE_FACTORY, holder);
        return owner != address(0) && (caller == owner || isFiler[owner][caller]);
    }

    /// @dev Reverts {NotAuthorised} unless `msg.sender` may write into `holder`'s buckets.
    function _requireConsent(address holder) internal view {
        if (!canFile(msg.sender, holder)) revert NotAuthorised(msg.sender, holder);
    }
}
