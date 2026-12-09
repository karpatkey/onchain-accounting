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
///      {dismiss} records, with consent, that a held id is deliberately not filed, and {dismissedCount} lets the
///      coverage check subtract it. A dismissal can only be recorded for an id the holder holds right now, so it
///      cannot be used to pad the count; once the id leaves the holder anyone may {undismiss} it, so a stale
///      dismissal cannot hide a later, real gap. A live dismissal comes off only with consent.
///
/// @dev **FILED AND DISMISSED ARE EXCLUSIVE.** {file} refuses a dismissed id and {dismiss} refuses a filed one, so an
///      id either counts towards valuation or towards the dismissed total, never both.
///
/// @dev **WHAT A THIRD PARTY CAN STILL DO.** Only {prune} (and {undismiss} of an id that left the holder) is open, and
///      both remove only entries the read path already treats as dead. Neither can lower what is valued.
abstract contract ConsentedNftPositionIndex is HolderFilingConsent {
    /// @notice Storage/semantics generation. The v1 indexes (open filing, one unbounded list per holder) are not
    ///         readable through this interface; a consumer checks this before trusting an index address.
    uint256 public constant INDEX_VERSION = 2;

    /// @notice Most ids one (holder, bucket) can hold — the bound on the consumer's per-pool walk.
    uint256 public constant MAX_BUCKET = 64;

    /// @dev `slot` is the 1-based position in `_buckets[holder][bucket]`; 0 means not filed. `bucket` is meaningful
    ///      only while filed.
    struct Entry {
        bytes32 bucket;
        uint64 slot;
        bool dismissed;
    }

    mapping(address holder => mapping(uint256 id => Entry)) private _entries;
    mapping(address holder => mapping(bytes32 bucket => uint256[])) private _buckets;

    /// @notice Ids `holder` has dismissed (held, deliberately not filed). The coverage check subtracts this.
    mapping(address holder => uint256) public dismissedCount;

    event Filed(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Unfiled(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Pruned(address indexed holder, bytes32 indexed bucket, uint256 indexed id);
    event Dismissed(address indexed holder, uint256 indexed id);
    event Undismissed(address indexed holder, uint256 indexed id);

    /// @notice `holder` does not hold `id` right now; `owner` is who does (`address(0)` if unreadable or burned).
    error NotHeld(address holder, uint256 id, address owner);
    /// @notice The bucket is at {MAX_BUCKET} and every entry in it is still held.
    error BucketFull(address holder, bytes32 bucket);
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
            if (e.dismissed) revert AlreadyDismissed(holder, id);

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
    ///      `holder` does not hold right now, which is what keeps {dismissedCount} from being padded.
    function dismiss(address holder, uint256[] calldata ids) external {
        _requireConsent(holder);
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            Entry storage e = _entries[holder][id];
            if (e.slot != 0) revert AlreadyFiled(holder, id);
            if (e.dismissed) continue;
            address owner = _holderOf(id);
            if (owner != holder) revert NotHeld(holder, id, owner);
            e.dismissed = true;
            ++dismissedCount[holder];
            emit Dismissed(holder, id);
        }
    }

    /// @notice Clear dismissals. Consent-gated for an id `holder` still holds; permissionless once it has left.
    /// @dev The open branch exists so a dismissal cannot outlive the gift it covered: if the holder later gives a
    ///      dismissed id away, the stale count would otherwise mask a real, unfiled position in coverage.
    function undismiss(address holder, uint256[] calldata ids) external {
        uint256 n = ids.length;
        bool consented;
        bool consentRead;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            if (!_entries[holder][id].dismissed) revert NotDismissed(holder, id);
            if (_holderOf(id) == holder) {
                if (!consentRead) {
                    consented = canFile(msg.sender, holder);
                    consentRead = true;
                }
                if (!consented) revert NotAuthorised(msg.sender, holder);
            }
            delete _entries[holder][id];
            --dismissedCount[holder];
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

    /// @notice The bucket an id is filed under (zero when not filed), and its filed/dismissed state.
    function entryOf(address holder, uint256 id) external view returns (bytes32 bucket, bool filed, bool dismissed) {
        Entry storage e = _entries[holder][id];
        return (e.bucket, e.slot != 0, e.dismissed);
    }

    /// @notice The current owner of `id`, or `address(0)` when it is burned, unminted or unreadable.
    /// @dev MUST be fail-open (a bounded staticcall that never reverts and never copies unbounded returndata): it is
    ///      called once per bucket entry while reclaiming, so a reverting read would let one bad id block filing.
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
