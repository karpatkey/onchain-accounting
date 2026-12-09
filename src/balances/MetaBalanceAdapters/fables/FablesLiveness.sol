// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {IFablesHook} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";

/// @title FablesLiveness
/// @author KPK
/// @notice The one reader of "does this holder still have anything in this range": shares, or fees owed.
/// @dev Shared by {FablesRangeIndex} (what {FablesRangeIndex.prune} and the full-bucket reclaim may remove) and the
///      Fables adapter's `coverage` denominator, so the two cannot drift onto different rules.
///
///      **WHY IT RETURNS `answered` AND LEAVES THE FAILURE POLICY TO THE CALLER.** The two callers must fail in
///      OPPOSITE directions, and folding a failed read into either answer here would be wrong for one of them:
///
///      - The index treats an unanswered read as DEAD. Its permissionless prune may only remove what the read path
///        values at nothing, and a hook that will not answer is valued at nothing; reading it as live would pin a
///        dead hook's entries in the bounded walk forever. The index guards against a caller starving the reads
///        into failure ({FablesRangeIndex.PROBE_FLOOR}).
///      - `coverage` treats an unanswered read as LIVE. Its `filedLive` is the denominator a settlement gate compares
///        `valued` against; a read failure that shrank it would hide exactly the gap the gate exists to see.
///
///      Every read is a bounded staticcall ({StaticCallLib.PROBE_GAS}) into a fixed output window, so a hostile reply
///      can neither burn more than the stipend, nor make the caller copy its returndata, nor revert on decode.
library FablesLiveness {
    /// @param hook The Fables hook the range lives on.
    /// @param holder The address whose shares and owed fees are read.
    /// @param rangeId The range.
    /// @return answered True when the reads settled the question: one proved the entry live, or both answered in full.
    /// @return live True when a read proved shares or owed fees. Only meaningful when `answered`.
    function read(address hook, address holder, uint256 rangeId) internal view returns (bool answered, bool live) {
        (, bool hasBalance, uint256 balance) =
            StaticCallLib.probeWord(hook, abi.encodeCall(IFablesHook.balanceOf, (holder, rangeId)));
        if (balance != 0) return (true, true);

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
        // `UserPosition` is nine static words; anything shorter is not one, and its window holds stale memory.
        bool hasPosition = ok && size >= 0x120;
        if (hasPosition && (owed0 != 0 || owed1 != 0)) return (true, true);
        return (hasBalance && hasPosition, false);
    }
}
