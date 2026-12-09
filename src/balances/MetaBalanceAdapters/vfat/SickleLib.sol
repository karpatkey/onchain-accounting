// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {ISickle, ISickleFactory} from "./ISickleFactory.sol";

/// @title SickleLib
/// @author KPK
/// @notice The two-way vfat Sickle check, in both directions of lookup: account → its admitted Sickle
///         ({sickleOf}, used by the balance adapters) and Sickle → its verified owner ({ownerOfSickle}, used by the
///         filing indexes to let a Sickle's owner consent on the Sickle's behalf).
/// @dev Both directions apply the same rule: an (owner, sickle) pair counts only when `factory.sickles(owner) ==
///      sickle` AND `ISickle(sickle).owner() == owner`. The forward map alone would make the factory an authority
///      over what an account owns; the reverse attestation alone would admit any contract that returns the right
///      address. See [ADR 0026](../../../../docs/decisions/0026-sickle-held-positions.md).
///
///      Every read is a bounded {StaticCallLib} probe with the STRICT address decode, and nothing here reverts: any
///      failure — a factory or Sickle that does not answer, a malformed word, a mismatch — resolves to
///      `address(0)`, which every caller reads as "no pair". A dirty word is rejected rather than masked because
///      `address(0)` is a meaningful branch value here, so masking garbage down to an address would admit a pair
///      nobody attested to.
library SickleLib {
    /// @notice The Sickle whose positions count as `account`'s, or `address(0)` when there is none to admit.
    /// @dev Returns `address(0)` when the factory does not answer, when no Sickle is recorded, when the recorded
    ///      address holds no code, when the Sickle does not answer `owner()`, or when it names a different owner.
    ///      Also returns `address(0)` when the Sickle IS the account (querying a Sickle directly is supported — it
    ///      is its own holder and has no Sickle of its own), so no holder is ever read twice.
    function sickleOf(ISickleFactory factory, address account) internal view returns (address) {
        (bool okFwd, address sickle, bool badFwd) =
            StaticCallLib.safeAddrStrict(address(factory), abi.encodeCall(ISickleFactory.sickles, (account)));
        if (!okFwd || badFwd || sickle == address(0) || sickle == account || sickle.code.length == 0) {
            return address(0);
        }

        (bool okRev, address owner, bool badRev) =
            StaticCallLib.safeAddrStrict(sickle, abi.encodeCall(ISickle.owner, ()));
        if (!okRev || badRev || owner == address(0) || owner != account) return address(0);

        return sickle;
    }

    /// @notice The verified owner of `sickle`, or `address(0)` when `sickle` is not a Sickle the factory attests
    ///         to that owner.
    /// @dev The reverse of {sickleOf}: the Sickle's own `owner()` is the starting point, and it is accepted only
    ///      when it is non-zero, is not the Sickle itself, and the factory maps it back to exactly this Sickle. A
    ///      zero `factory` (an index deployed on a chain without vfat) therefore resolves every address to
    ///      `address(0)`, so only a holder and its own approved filers can consent for it.
    function ownerOfSickle(ISickleFactory factory, address sickle) internal view returns (address) {
        if (address(factory) == address(0)) return address(0);

        (bool okRev, address owner, bool badRev) =
            StaticCallLib.safeAddrStrict(sickle, abi.encodeCall(ISickle.owner, ()));
        if (!okRev || badRev || owner == address(0) || owner == sickle) return address(0);

        (bool okFwd, address recorded, bool badFwd) =
            StaticCallLib.safeAddrStrict(address(factory), abi.encodeCall(ISickleFactory.sickles, (owner)));
        if (!okFwd || badFwd || recorded != sickle) return address(0);

        return owner;
    }
}
