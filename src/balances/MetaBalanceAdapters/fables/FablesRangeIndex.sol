// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {IFablesHook, FablesUserPosition} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";

/// @title FablesRangeIndex
/// @author KPK
/// @notice Holder → Fables rangeId discovery, bucketed per (holder, Uniswap V4 pool id) and written only with the
///         holder's consent ({HolderFilingConsent}). Not an adapter and values nothing: the consumer re-reads every
///         amount from the governed hook.
///
/// @dev **WHY AN INDEX AT ALL.** A Fables position is an ERC-6909 balance. V4-core's `ERC6909` is a bare
///      `mapping(owner => mapping(id => balance))` with no enumeration and, unlike ERC-721, no per-holder count, so
///      nothing on chain says which ranges a holder has. A `view` on the NAV path therefore cannot discover them, and
///      an index is the only way to name them.
///
/// @dev **WHY FILING NEEDS CONSENT (v2).** The v1 index filed any range the hook confirmed the holder held. Shares are
///      transferable, so a third party could gift dust shares in real ranges to a Sickle and file them; live entries
///      cannot be pruned, so they sat ahead of the real ranges in the bounded walk forever. Only the fund can tell a
///      gift from a range it opened, so only the holder, its verified Sickle owner, or a filer one of them approved
///      may write a bucket. {prune} stays permissionless because it can only remove entries the read path skips.
///
/// @dev **BUCKETS ARE PER (HOLDER, POOL) AND CAPPED AT {MAX_BUCKET}.** The adapter walks one bucket per governed
///      pool, so the cap bounds the walk and a busy pool cannot crowd out another on the same hook. A full bucket is
///      not a dead end: {file} reclaims the first dead entry (no shares and nothing owed) before refusing with
///      {BucketFull}, because every vfat re-centre leaves one behind.
///
/// @dev **AN ENTRY IS LIVE WHILE THE HOLDER HAS SHARES OR FEES OWED.** A full withdraw zeroes the balance but can
///      leave `owed0/owed1` behind until `claimFees`; those fees are the holder's money, so {file} accepts such a
///      range and {prune} refuses it.
///
/// @dev **THE BUCKET KEY IS ATTESTED BY THE PREIMAGE, NOT BY THE FILER.** {file} derives the pool id from the key the
///      hook returns and requires `key.hooks` to be the hook it asked. A contract that returns a real pool's key
///      therefore fails unless it IS that pool's hook, and {hookOf} — the only hook {prune} and the adapter ever call
///      for a pool — is fixed by the first such filing, by keccak256 rather than by anyone's word.
///
///      The v1 index (one list per holder, open filing) is not readable through this interface; {INDEX_VERSION} lets
///      a deploy script refuse it.
contract FablesRangeIndex is HolderFilingConsent {
    /// @notice Storage/semantics generation; v1 had open filing and one unbounded list per holder.
    uint256 public constant INDEX_VERSION = 2;

    /// @notice Most ranges one (holder, pool) bucket holds — the bound on the adapter's per-pool walk.
    uint256 public constant MAX_BUCKET = 64;

    /// @notice Gas a fail-open liveness read must be able to forward in full.
    /// @dev A permissionless {prune} reads a failed probe as "dead". If the caller could pick a gas limit that starves
    ///      the probe, an out-of-gas would read as dead and evict a live entry, so the probe refuses to run unless the
    ///      whole {StaticCallLib.PROBE_GAS} stipend can be forwarded (63/64 rule, plus the cold-account surcharge).
    uint256 internal constant PROBE_FLOOR = StaticCallLib.PROBE_GAS + StaticCallLib.PROBE_GAS / 63 + 5000;

    /// @notice Pool id → the hook that pool's PoolKey names. Written once, by the first {file} into that pool.
    mapping(bytes32 poolId => address) public hookOf;

    mapping(address holder => mapping(bytes32 poolId => uint256[])) private _buckets;

    /// @dev 1-based position of a rangeId in its bucket; 0 = not filed.
    mapping(address holder => mapping(bytes32 poolId => mapping(uint256 rangeId => uint256))) private _slotOf;

    event Filed(address indexed holder, bytes32 indexed poolId, uint256 indexed rangeId);
    event Unfiled(address indexed holder, bytes32 indexed poolId, uint256 indexed rangeId);
    event Pruned(address indexed holder, bytes32 indexed poolId, uint256 indexed rangeId);
    event HookRecorded(bytes32 indexed poolId, address indexed hook);

    /// @notice The hook has no preimage for this id: it was never deposited into.
    error UnknownRange(address hook, uint256 rangeId);
    /// @notice The range's PoolKey names a different hook from the one asked.
    error HookMismatch(address hook, uint256 rangeId, address keyHook);
    /// @notice `holder` has neither shares nor owed fees in this range.
    error NothingHeld(address holder, address hook, uint256 rangeId);
    /// @notice The bucket is at {MAX_BUCKET} and every entry in it is still live.
    error BucketFull(address holder, bytes32 poolId);
    error NotFiled(address holder, bytes32 poolId, uint256 rangeId);
    /// @notice The holder still has shares or owed fees in the range; pruning only removes dead entries.
    error EntryStillValid(address holder, bytes32 poolId, uint256 rangeId);
    /// @notice Too little gas left to forward a full liveness probe; retry with more.
    error ProbeGasTooLow(uint256 gasLeft);

    /// @param sickleFactory_ vfat SickleFactory for this chain, or `address(0)` for none (only holders and their
    ///                       filers can then consent).
    constructor(address sickleFactory_) HolderFilingConsent(sickleFactory_) {}

    /// @notice File ranges of `hook` that `holder` holds shares or owed fees in, each into its pool's bucket.
    /// @dev Consent-gated. Typed reads on purpose: a write with a human behind it should see a hook that will not
    ///      answer as an error, not as a silently skipped range. Skips a range already filed; reverts the whole batch
    ///      on the first range the chain does not confirm, so a wrong list never half-succeeds.
    /// @param holder The address holding the shares — for a deployed portfolio, the Sickle.
    /// @param hook The Fables hook the ranges live on.
    /// @param rangeIds The ranges to file.
    function file(address holder, address hook, uint256[] calldata rangeIds) external {
        _requireConsent(holder);
        uint256 n = rangeIds.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = rangeIds[i];
            (PoolKey memory key,,, bool set) = IFablesHook(hook).rangeKey(id);
            if (!set) revert UnknownRange(hook, id);
            if (key.hooks != hook) revert HookMismatch(hook, id, key.hooks);
            bytes32 poolId = keccak256(abi.encode(key));
            if (_slotOf[holder][poolId][id] != 0) continue;

            if (IFablesHook(hook).balanceOf(holder, id) == 0) {
                FablesUserPosition memory pos = IFablesHook(hook).userPosition(id, holder);
                if (pos.owed0 == 0 && pos.owed1 == 0) revert NothingHeld(holder, hook, id);
            }

            // `poolId` commits to `key.hooks == hook`, so a recorded hook can only ever equal this one.
            if (hookOf[poolId] == address(0)) {
                hookOf[poolId] = hook;
                emit HookRecorded(poolId, hook);
            }

            uint256[] storage list = _buckets[holder][poolId];
            uint256 len = list.length;
            if (len < MAX_BUCKET) {
                list.push(id);
                _slotOf[holder][poolId][id] = len + 1;
            } else {
                uint256 j = _firstDead(holder, hook, list);
                if (j == type(uint256).max) revert BucketFull(holder, poolId);
                uint256 dead = list[j];
                delete _slotOf[holder][poolId][dead];
                emit Pruned(holder, poolId, dead);
                list[j] = id;
                _slotOf[holder][poolId][id] = j + 1;
            }
            emit Filed(holder, poolId, id);
        }
    }

    /// @notice Remove filed ranges from `holder`'s `poolId` bucket, live or not. Consent-gated.
    function unfile(address holder, bytes32 poolId, uint256[] calldata rangeIds) external {
        _requireConsent(holder);
        uint256 n = rangeIds.length;
        for (uint256 i; i < n; ++i) {
            _remove(holder, poolId, rangeIds[i]);
            emit Unfiled(holder, poolId, rangeIds[i]);
        }
    }

    /// @notice Remove filed ranges in which `holder` has neither shares nor owed fees left. Permissionless: it can only
    ///         remove entries the adapter would value at nothing.
    /// @dev Reverts {EntryStillValid} on a live entry rather than skipping it, so a caller who got the list wrong finds
    ///      out. The liveness read is fail-open (a hook that will not answer reads as dead) and refuses to run on a
    ///      starved stipend ({PROBE_FLOOR}), so the caller's gas limit cannot make a live entry look dead.
    function prune(address holder, bytes32 poolId, uint256[] calldata rangeIds) external {
        address hook = hookOf[poolId];
        uint256 n = rangeIds.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = rangeIds[i];
            if (_slotOf[holder][poolId][id] == 0) revert NotFiled(holder, poolId, id);
            if (_isLive(hook, holder, id)) revert EntryStillValid(holder, poolId, id);
            _remove(holder, poolId, id);
            emit Pruned(holder, poolId, id);
        }
    }

    /// @notice Every range filed for (`holder`, `poolId`), at most {MAX_BUCKET}, dead entries included.
    function filedRanges(address holder, bytes32 poolId) external view returns (uint256[] memory) {
        return _buckets[holder][poolId];
    }

    /// @notice How many ranges are filed for (`holder`, `poolId`).
    function bucketLength(address holder, bytes32 poolId) external view returns (uint256) {
        return _buckets[holder][poolId].length;
    }

    /// @notice Whether `rangeId` is filed in (`holder`, `poolId`). Does not check liveness.
    function isFiled(address holder, bytes32 poolId, uint256 rangeId) external view returns (bool) {
        return _slotOf[holder][poolId][rangeId] != 0;
    }

    /// @dev Index of the first entry with nothing left for `holder`, or `type(uint256).max` if all are live.
    function _firstDead(address holder, address hook, uint256[] storage list) private view returns (uint256) {
        uint256 len = list.length;
        for (uint256 j; j < len; ++j) {
            if (!_isLive(hook, holder, list[j])) return j;
        }
        return type(uint256).max;
    }

    /// @dev Swap-and-pop removal; reverts {NotFiled} when the range is not in the bucket.
    function _remove(address holder, bytes32 poolId, uint256 rangeId) private {
        uint256 slot = _slotOf[holder][poolId][rangeId];
        if (slot == 0) revert NotFiled(holder, poolId, rangeId);
        uint256[] storage list = _buckets[holder][poolId];
        uint256 last = list.length;
        if (slot != last) {
            uint256 moved = list[last - 1];
            list[slot - 1] = moved;
            _slotOf[holder][poolId][moved] = slot;
        }
        list.pop();
        delete _slotOf[holder][poolId][rangeId];
    }

    /// @dev True while `holder` has shares or owed fees in the range. Fail-open: a read that fails or answers short
    ///      counts as zero. Each read is a bounded staticcall into a fixed output window, so a hostile reply can
    ///      neither burn more than {StaticCallLib.PROBE_GAS} nor make this frame copy its returndata.
    function _isLive(address hook, address holder, uint256 rangeId) private view returns (bool) {
        _requireProbeGas();
        (,, uint256 balance) = StaticCallLib.probeWord(hook, abi.encodeCall(IFablesHook.balanceOf, (holder, rangeId)));
        if (balance != 0) return true;

        _requireProbeGas();
        bytes memory data = abi.encodeCall(IFablesHook.userPosition, (rangeId, holder));
        uint256 gasStipend = StaticCallLib.PROBE_GAS;
        bool ok;
        uint256 size;
        uint256 owed0;
        uint256 owed1;
        assembly ("memory-safe") {
            // Scratch past the free-memory pointer: the reply's first three words (staked, owed0, owed1) only.
            let out := mload(0x40)
            ok := staticcall(gasStipend, hook, add(data, 0x20), mload(data), out, 0x60)
            size := returndatasize()
            owed0 := mload(add(out, 0x20))
            owed1 := mload(add(out, 0x40))
        }
        // `UserPosition` is nine static words; anything shorter is not one.
        if (!ok || size < 0x120) return false;
        return owed0 != 0 || owed1 != 0;
    }

    function _requireProbeGas() private view {
        if (gasleft() < PROBE_FLOOR) revert ProbeGasTooLow(gasleft());
    }
}
