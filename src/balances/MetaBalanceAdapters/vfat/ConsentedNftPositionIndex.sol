// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {HolderFilingConsent} from "./HolderFilingConsent.sol";

/// @title ConsentedNftPositionIndex
/// @author KPK
/// @notice Holder → position-NFT discovery for position managers that cannot enumerate a holder's ids on-chain (or
///         whose enumeration a third party can flood), bucketed per (holder, pool) and written only with the
///         holder's consent ({HolderFilingConsent}). Not an adapter and values nothing: a consumer re-verifies
///         ownership and pool membership of every id before valuing it.
///
/// @dev **BUCKETS ARE PER (HOLDER, POOL) AND CAPPED AT {MAX_BUCKET}.** The adapter walks one bucket per governed pool,
///      so the cap is what bounds the walk, and per-pool buckets keep a busy pool from crowding out another. A full
///      bucket is not a dead end: {file} reclaims the first entry the holder no longer holds before refusing with
///      {BucketFull}, because every vfat rebalance burns a filed id and a filer should not need a separate {prune}
///      first.
///
/// @dev **DISMISSAL EXISTS BECAUSE GIFTS CANNOT BE REFUSED.** Anyone can transfer a position NFT to a holder, and a
///      coverage check that compares what is valued against `balanceOf` then shows a gap the holder never opened.
///      {dismiss} records, with consent, that a held id is deliberately not filed, and {heldDismissedCount} lets the
///      coverage check subtract it. A dismissal can only be recorded for an id the holder holds right now, so it
///      cannot pad the count, and {heldDismissedCount} counts only listed ids the holder STILL holds at read time,
///      so a dismissal whose id has since left the holder stops counting by itself: it cannot hide a later, real gap
///      whether or not anyone calls {undismiss}. A live dismissal comes off only with consent.
///
/// @dev **THE DISMISSED LIST IS CAPPED AT {MAX_DISMISSED}.** {heldDismissedCount} re-reads the owner of every listed
///      id, so the list must be bounded. A full list reclaims the first id the holder no longer holds (emitting
///      {Undismissed}) before refusing with {DismissedFull}; past the cap a gift simply stays undismissed, which
///      leaves the coverage gap visible rather than hiding one.
///
/// @dev **FILED AND DISMISSED ARE EXCLUSIVE.** {file} refuses a dismissed id and {dismiss} refuses a filed one, so an
///      id either counts towards valuation or towards the dismissed total, never both.
///
/// @dev **WHAT A THIRD PARTY CAN STILL DO.** Only {prune} (and {undismiss} of an id that left the holder) is open, and
///      both remove only entries the read path already treats as dead. Neither can lower what is valued.
abstract contract ConsentedNftPositionIndex is HolderFilingConsent {
    /// @notice Most ids one (holder, bucket) can hold — the bound on the consumer's per-pool walk.
    uint256 public constant MAX_BUCKET = 64;

    /// @notice Most ids one holder can have dismissed — the bound on {heldDismissedCount}'s ownership reads.
    uint256 public constant MAX_DISMISSED = 256;

    /// @dev `slot` is the 1-based position in `_buckets[holder][bucket]`; 0 means not filed. `bucket` is meaningful
    ///      only while filed. `dismissedSlot` is the 1-based position in `_dismissed[holder]`; 0 means not dismissed.
    struct Entry {
        bytes32 bucket;
        uint64 slot;
        uint64 dismissedSlot;
    }

    mapping(address holder => mapping(uint256 id => Entry)) private _entries;
    mapping(address holder => mapping(bytes32 bucket => uint256[])) private _buckets;
    mapping(address holder => uint256[]) private _dismissed;

    event Filed(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Unfiled(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Pruned(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Dismissed(address indexed holder, uint256 indexed id);
    event Undismissed(address indexed holder, uint256 indexed id);

    /// @notice `holder` does not hold `id` right now; `owner` is who does (`address(0)` if unreadable or burned).
    error NotHeld(address holder, uint256 id, address owner);
    /// @notice The bucket is at {MAX_BUCKET} and every entry in it is still held.
    error BucketFull(address holder, bytes32 bucket);
    /// @notice `holder`'s dismissed list is at {MAX_DISMISSED} and every id in it is still held.
    error DismissedFull(address holder);
    /// @notice The id's pool could not be read, so it has no bucket to go in.
    error BucketUnresolved(uint256 id);
    error NotFiled(address holder, uint256 id);
    error NotDismissed(address holder, uint256 id);
    error AlreadyDismissed(address holder, uint256 id);
    error AlreadyFiled(address holder, uint256 id);
    /// @notice `holder` still holds the id; pruning only removes dead entries.
    error EntryStillValid(address holder, uint256 id);

    /// @notice File ids `holder` holds into their pool buckets.
    /// @dev Consent-gated. Skips an id already filed; refuses a dismissed one ({undismiss} it first). When the bucket
    ///      is full, the first entry `holder` no longer holds is replaced (emitting {Pruned} for it).
    function file(address holder, uint256[] calldata ids) external {
        _requireConsent(holder);
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            Entry storage e = _entries[holder][id];
            if (e.slot != 0) continue;
            if (e.dismissedSlot != 0) revert AlreadyDismissed(holder, id);

            address owner = _holderOf(id);
            if (owner != holder) revert NotHeld(holder, id, owner);
            (bytes32 bucket, bool ok) = _bucketKeyOf(id);
            if (!ok) revert BucketUnresolved(id);

            uint256[] storage list = _buckets[holder][bucket];
            uint256 len = list.length;
            uint256 slot;
            if (len < MAX_BUCKET) {
                list.push(id);
                slot = len + 1;
            } else {
                uint256 j = _firstDead(holder, list);
                if (j == type(uint256).max) revert BucketFull(holder, bucket);
                uint256 dead = list[j];
                delete _entries[holder][dead];
                emit Pruned(holder, bucket, dead);
                list[j] = id;
                slot = j + 1;
            }
            // casting to 'uint64' is safe because a slot never exceeds MAX_BUCKET
            // forge-lint: disable-next-line(unsafe-typecast)
            e.slot = uint64(slot);
            e.bucket = bucket;
            emit Filed(holder, bucket, id);
        }
    }

    /// @notice Remove filed ids from `holder`'s buckets, live or not. Consent-gated.
    function unfile(address holder, uint256[] calldata ids) external {
        _requireConsent(holder);
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            bytes32 bucket = _remove(holder, ids[i]);
            emit Unfiled(holder, bucket, ids[i]);
        }
    }

    /// @notice Remove filed ids `holder` no longer holds. Permissionless: it can only remove entries the read path
    ///         already skips.
    /// @dev Reverts {EntryStillValid} on a held id rather than skipping it, so a caller who got the list wrong finds
    ///      out instead of quietly succeeding.
    function prune(address holder, uint256[] calldata ids) external {
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            if (_entries[holder][id].slot == 0) revert NotFiled(holder, id);
            if (_holderOf(id) == holder) revert EntryStillValid(holder, id);
            bytes32 bucket = _remove(holder, id);
            emit Pruned(holder, bucket, id);
        }
    }

    /// @notice Record held ids as deliberately not filed, so coverage stops counting them as missing.
    /// @dev Consent-gated; idempotent for an id already dismissed. Refuses a filed id ({unfile} it first) and an id
    ///      `holder` does not hold right now, which is what keeps {heldDismissedCount} from being padded. When the
    ///      list is full, the first id `holder` no longer holds is replaced (emitting {Undismissed} for it).
    function dismiss(address holder, uint256[] calldata ids) external {
        _requireConsent(holder);
        uint256[] storage list = _dismissed[holder];
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            Entry storage e = _entries[holder][id];
            if (e.slot != 0) revert AlreadyFiled(holder, id);
            if (e.dismissedSlot != 0) continue;
            address owner = _holderOf(id);
            if (owner != holder) revert NotHeld(holder, id, owner);

            uint256 len = list.length;
            uint256 slot;
            if (len < MAX_DISMISSED) {
                list.push(id);
                slot = len + 1;
            } else {
                uint256 j = _firstDead(holder, list);
                if (j == type(uint256).max) revert DismissedFull(holder);
                uint256 dead = list[j];
                delete _entries[holder][dead];
                emit Undismissed(holder, dead);
                list[j] = id;
                slot = j + 1;
            }
            // casting to 'uint64' is safe because a slot never exceeds MAX_DISMISSED
            // forge-lint: disable-next-line(unsafe-typecast)
            e.dismissedSlot = uint64(slot);
            emit Dismissed(holder, id);
        }
    }

    /// @notice Clear dismissals. Consent-gated for an id `holder` still holds; permissionless once it has left.
    /// @dev A dismissal whose id has left the holder already stops counting in {heldDismissedCount}; the open branch
    ///      lets anyone free its slot in the capped list.
    function undismiss(address holder, uint256[] calldata ids) external {
        uint256[] storage list = _dismissed[holder];
        uint256 n = ids.length;
        bool consented;
        bool consentRead;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            uint64 slot = _entries[holder][id].dismissedSlot;
            if (slot == 0) revert NotDismissed(holder, id);
            if (_holderOf(id) == holder) {
                if (!consentRead) {
                    consented = canFile(msg.sender, holder);
                    consentRead = true;
                }
                if (!consented) revert NotAuthorised(msg.sender, holder);
            }
            uint256 last = list.length;
            if (slot != last) {
                uint256 moved = list[last - 1];
                list[slot - 1] = moved;
                _entries[holder][moved].dismissedSlot = slot;
            }
            list.pop();
            delete _entries[holder][id];
            emit Undismissed(holder, id);
        }
    }

    /// @notice Every id filed for (`holder`, `bucket`), at most {MAX_BUCKET}. Includes entries no longer held.
    function filedIds(address holder, bytes32 bucket) external view returns (uint256[] memory) {
        return _buckets[holder][bucket];
    }

    /// @notice How many ids are filed for (`holder`, `bucket`).
    function bucketLength(address holder, bytes32 bucket) external view returns (uint256) {
        return _buckets[holder][bucket].length;
    }

    /// @notice Every id `holder` has dismissed, at most {MAX_DISMISSED}. Includes ids no longer held.
    function dismissedIds(address holder) external view returns (uint256[] memory) {
        return _dismissed[holder];
    }

    /// @notice How many of `holder`'s dismissed ids it still holds right now — what coverage subtracts.
    /// @dev An unreadable owner counts as not held, which can only widen the gap coverage reports.
    function heldDismissedCount(address holder) external view returns (uint256 count) {
        uint256[] storage list = _dismissed[holder];
        uint256 len = list.length;
        for (uint256 j; j < len; ++j) {
            if (_holderOf(list[j]) == holder) ++count;
        }
    }

    /// @notice The bucket an id is filed under (zero when not filed), and its filed/dismissed state.
    function entryOf(address holder, uint256 id) external view returns (bytes32 bucket, bool filed, bool dismissed) {
        Entry storage e = _entries[holder][id];
        return (e.bucket, e.slot != 0, e.dismissedSlot != 0);
    }

    /// @notice The current owner of `id`, or `address(0)` when it is burned, unminted or unreadable.
    /// @dev MUST be fail-open (a bounded staticcall that never reverts and never copies unbounded returndata): it is
    ///      called once per listed id while reclaiming and counting, so a reverting read would let one bad id block
    ///      filing, dismissal or coverage.
    function _holderOf(uint256 id) internal view virtual returns (address);

    /// @notice The bucket (pool) `id` belongs to; `ok == false` when it cannot be read.
    /// @dev Same fail-open requirement as {_holderOf}.
    function _bucketKeyOf(uint256 id) internal view virtual returns (bytes32 bucket, bool ok);

    /// @dev Index of the first entry in `ids` that `holder` no longer holds, or `type(uint256).max` if none.
    function _firstDead(address holder, uint256[] storage ids) private view returns (uint256) {
        uint256 len = ids.length;
        for (uint256 j; j < len; ++j) {
            if (_holderOf(ids[j]) != holder) return j;
        }
        return type(uint256).max;
    }

    /// @dev Swap-and-pop removal of a filed id; reverts {NotFiled} if it is not filed. Returns its bucket.
    function _remove(address holder, uint256 id) private returns (bytes32 bucket) {
        Entry storage e = _entries[holder][id];
        uint64 slot = e.slot;
        if (slot == 0) revert NotFiled(holder, id);
        bucket = e.bucket;

        uint256[] storage list = _buckets[holder][bucket];
        uint256 last = list.length;
        if (slot != last) {
            uint256 moved = list[last - 1];
            list[slot - 1] = moved;
            _entries[holder][moved].slot = slot;
        }
        list.pop();
        delete _entries[holder][id];
    }
}
