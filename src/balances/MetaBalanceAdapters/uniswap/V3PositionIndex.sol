// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";
import {INonfungiblePositionManager} from "src/balances/MetaBalanceAdapters/uniswap/UniswapV3PoolLib.sol";

/// @notice The bucket a Uniswap V3 position NFT is filed under: its pool's `(token0, token1, fee)` triple, which is
///         exactly the key the v3 factory maps to one pool address.
/// @dev A free function so the index and the adapter that walks it derive the key from one definition; a mismatch
///      between the two would silently leave every filed position unread.
function v3PositionBucket(address token0, address token1, uint24 fee) pure returns (bytes32) {
    return keccak256(abi.encode(token0, token1, fee));
}

/// @title V3PositionIndex
/// @author KPK
/// @notice Consented holder → Uniswap V3 position-NFT index, bucketed per (holder, pool). Read by
///         `UniswapV3SicklePoolsMetaBalanceAdapter`, which values only what is filed here.
///
/// @dev **WHY AN ENUMERABLE NPM STILL GETS AN INDEX.** The NonfungiblePositionManager is `ERC721Enumerable`, but its
///      enumeration is the holder's whole NFT list in mint/transfer order, and anyone can mint a position to any
///      recipient. A walk bounded at a fixed number of entries per pool (which the read budget needs) can therefore
///      be pushed past a real position by gifting dust ahead of it. Filing needs the holder's consent
///      ({HolderFilingConsent}), so gifts never enter a bucket and cannot crowd out what the fund filed.
///
/// @dev **THE BUCKET IS THE POOL TRIPLE, NOT THE POOL ADDRESS.** `positions(id)` carries `(token0, token1, fee)` and
///      not the pool, and resolving the address would cost a factory hop per filing. The adapter recomputes the same
///      key from its governed pool's own `token0/token1/fee` via {bucketOf}.
contract V3PositionIndex is ConsentedNftPositionIndex {
    /// @notice The Uniswap V3 NonfungiblePositionManager whose NFTs this index files.
    INonfungiblePositionManager public immutable POSITION_MANAGER;

    /// @dev `positions(id)` returns twelve static words; token0, token1 and fee are words 2, 3 and 4.
    uint256 private constant POSITIONS_RETURN_SIZE = 12 * 32;

    /// @param positionManager_ The NonfungiblePositionManager for this chain. Must be a contract.
    /// @param sickleFactory_   vfat SickleFactory for this chain, or `address(0)` for none.
    constructor(address positionManager_, address sickleFactory_) HolderFilingConsent(sickleFactory_) {
        AddressCheckLib.requireContract(positionManager_, "PositionManager");
        POSITION_MANAGER = INonfungiblePositionManager(positionManager_);
    }

    /// @notice The bucket key for a pool triple, so off-chain tooling can read {filedIds} for a given pool.
    function bucketOf(address token0, address token1, uint24 fee) public pure returns (bytes32) {
        return v3PositionBucket(token0, token1, fee);
    }

    /// @inheritdoc ConsentedNftPositionIndex
    /// @dev `ownerOf` reverts for a burned id, the residue of every rebalance; that reads as "nobody". A dirty word is
    ///      rejected rather than masked, because a masked owner could match a holder it does not belong to.
    function _holderOf(uint256 id) internal view override returns (address) {
        (bool ok, address owner, bool malformed) = StaticCallLib.safeAddrStrict(
            address(POSITION_MANAGER), abi.encodeCall(INonfungiblePositionManager.ownerOf, (id))
        );
        return ok && !malformed ? owner : address(0);
    }

    /// @inheritdoc ConsentedNftPositionIndex
    /// @dev A hand-rolled bounded staticcall because the read must fail open (see the base hook) and `positions` is a
    ///      twelve-word tuple, which {StaticCallLib}'s one-word probes cannot reach. Only the three words used are
    ///      copied, so a hostile reply cannot grow memory. Each word must be clean for its type; a zero token means
    ///      a burned or never-minted id, which has no pool.
    function _bucketKeyOf(uint256 id) internal view override returns (bytes32 bucket, bool ok) {
        bytes memory data = abi.encodeCall(INonfungiblePositionManager.positions, (id));
        address pm = address(POSITION_MANAGER);
        uint256 gasStipend = StaticCallLib.PROBE_GAS;
        uint256 minSize = POSITIONS_RETURN_SIZE;
        uint256 t0;
        uint256 t1;
        uint256 fee;
        assembly ("memory-safe") {
            let success := staticcall(gasStipend, pm, add(data, 0x20), mload(data), 0x00, 0x00)
            if and(success, iszero(lt(returndatasize(), minSize))) {
                let out := mload(0x40)
                returndatacopy(out, 0x40, 0x60)
                t0 := mload(out)
                t1 := mload(add(out, 0x20))
                fee := mload(add(out, 0x40))
                ok := 1
            }
        }
        if (!ok || t0 >> 160 != 0 || t1 >> 160 != 0 || fee >> 24 != 0 || t0 == 0 || t1 == 0) {
            return (bytes32(0), false);
        }
        // casting is safe because each word was checked clean for its type just above
        // forge-lint: disable-next-line(unsafe-typecast)
        return (v3PositionBucket(address(uint160(t0)), address(uint160(t1)), uint24(fee)), true);
    }
}
