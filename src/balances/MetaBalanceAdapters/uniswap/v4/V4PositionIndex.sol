// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {IV4PositionManager} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";

/// @title V4PositionIndex
/// @author KPK
/// @notice Holder → tokenId discovery for Uniswap V4 positions, bucketed per (holder, pool id) and written only with
///         the holder's consent. Not an adapter, not registered on NAVCalculator, holds no balances and values
///         nothing: `UniswapV4SicklePoolsMetaBalanceAdapter` re-verifies every id it reads from here.
///
/// @dev **WHY IT EXISTS.** V3's NonfungiblePositionManager is `ERC721Enumerable`, so the V3 adapters can walk
///      `tokenOfOwnerByIndex`. V4's PositionManager is Solmate ERC721 with no enumeration extension (measured on
///      4663: the selector is absent from `0x58daec31…4fa7`), so a holder's ids can only be recovered from
///      `Transfer` logs, which a `view` on the NAV path cannot read. Someone has to file them into storage.
///
/// @dev **WHY FILING IS CONSENTED.** Anyone can mint a V4 position to a Sickle, and a gifted position really is
///      owned by it, so an ownership check at write time cannot tell a gift from a position the fund opened. With
///      open filing a third party could fill the bucket the adapter walks with live dust it cannot prune and push
///      the fund's real positions out of valuation. The rules — who may file, the per-(holder, pool) cap, dead-slot
///      reclaim, dismissal of gifts — live in {ConsentedNftPositionIndex} and {HolderFilingConsent}; this contract
///      only says how a V4 id maps to a holder and a pool.
///
/// @dev **THE BUCKET IS THE POOL ID** `keccak256(abi.encode(PoolKey))`, the same coordinate the adapter governs as
///      its instance, so the adapter reads exactly one bucket per governed pool and positions in other pools never
///      share its walk.
///
/// @dev **NOT THE 4663 v1 INDEX.** The index deployed on 4663 at `0x025e980A…D301` is the open-filing v1 (one
///      unbounded list per holder). Its storage and views are not readable through this contract, and the adapter
///      refuses any index whose {INDEX_VERSION} is not 2.
contract V4PositionIndex is ConsentedNftPositionIndex {
    /// @notice The Uniswap V4 PositionManager whose ids this index files. Immutable; the ownership authority.
    IV4PositionManager public immutable POSITION_MANAGER;

    /// @param positionManager_ The Uniswap V4 PositionManager for this chain. Must be a contract.
    /// @param sickleFactory_   vfat SickleFactory for this chain, or `address(0)` where there is none.
    constructor(address positionManager_, address sickleFactory_) HolderFilingConsent(sickleFactory_) {
        AddressCheckLib.requireContract(positionManager_, "PositionManager");
        POSITION_MANAGER = IV4PositionManager(positionManager_);
    }

    /// @inheritdoc ConsentedNftPositionIndex
    /// @dev `ownerOf` reverts for a burned id, the residue of every vfat rebalance, so a revert reads as "nobody".
    ///      A dirty word is a broken answer, not an owner: rejected rather than masked to its low 160 bits.
    function _holderOf(uint256 id) internal view override returns (address) {
        (bool ok, address owner, bool malformed) =
            StaticCallLib.safeAddrStrict(address(POSITION_MANAGER), abi.encodeCall(IV4PositionManager.ownerOf, (id)));
        return (ok && !malformed) ? owner : address(0);
    }

    /// @inheritdoc ConsentedNftPositionIndex
    /// @dev The pool id hashed from the PoolKey `getPoolAndPositionInfo` returns. Read with a bounded staticcall into
    ///      a fixed six-word window, so neither a revert nor an oversized reply can cost more than the stipend. The
    ///      five key words are hashed only if each is canonically encoded (clean address words, a `uint24` fee, a
    ///      sign-extended `int24` tick spacing): only then does hashing the raw words equal
    ///      `keccak256(abi.encode(key))`, the id the adapter re-derives. A never-minted id returns an all-zero key
    ///      and is refused earlier by {_holderOf}.
    function _bucketKeyOf(uint256 id) internal view override returns (bytes32 bucket, bool ok) {
        bytes memory data = abi.encodeCall(IV4PositionManager.getPoolAndPositionInfo, (id));
        address target = address(POSITION_MANAGER);
        uint256 stipend = StaticCallLib.PROBE_GAS;
        assembly ("memory-safe") {
            let out := mload(0x40)
            let success := staticcall(stipend, target, add(data, 0x20), mload(data), out, 0xc0)
            if and(success, iszero(lt(returndatasize(), 0xc0))) {
                let ts := mload(add(out, 0x60))
                let dirty := or(shr(160, mload(out)), shr(160, mload(add(out, 0x20))))
                dirty := or(dirty, or(shr(24, mload(add(out, 0x40))), shr(160, mload(add(out, 0x80)))))
                dirty := or(dirty, xor(signextend(2, ts), ts))
                if iszero(dirty) {
                    bucket := keccak256(out, 0xa0)
                    ok := 1
                }
            }
        }
    }
}
