// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {
    DeriveCelestiaAttestedBalanceAdapter,
    IDeriveVerifiableApp
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {NAV_DECIMALS} from "src/constants.sol";
import {ICustomPriceFeed} from "src/prices/ICustomPriceFeed.sol";
import {INavSourcedPriceFeed} from "src/prices/INavSourcedPriceFeed.sol";
import {OracleArgumentChecks} from "src/utils/OracleArgumentChecks.sol";

/// @title Derive spot price (proven from the Celestia batch) Custom Price Oracle
/// @author KPK
/// @notice The USD price of one asset (HYPE, for the Ethereum HYPE OFT) as Derive's engine holds it in its own batch,
///         read out of the same Celestia batch blob that `DeriveCelestiaAttestedBalanceAdapter` proves a fund's
///         record against.
///         Anyone can {update} it with a share proof; the NAV Calculator then reads the stored price like any custom
///         feed. Chainlink has no HYPE/USD feed on Ethereum; this gives the calculator one without a second oracle
///         or a new party to trust beyond Derive's own batch.
///
/// @dev **What is proven.** Every Derive batch blob carries, near its end, the engine's oracle-feed map: one entry
///      per currency, sorted by a 16-byte name. The entry is the engine's own copy of its HYPE spot, stored in the
///      layout of a signed spot item (price, confidence 1e18, timestamp, deadline = timestamp + 3600). **Nobody signed
///      this number**, and it equals none of the signed items the public API serves (it is within a few bp of
///      them). {update} proves, against
///      `VAPP.celestiaLastCommitment()`, the shares that hold the entry (the same share proof the balance adapter
///      uses), and decodes it. So the price is bound to the blob whose commitment VAPP stores: the newest batch's, or
///      one VAPP's owner set with `setCelestiaAnchor`, which no pin here catches (ADR 0031, decision 2).
///
/// @dev **What is not proven.** The blob is not bound to `VAPP.stateRoot()`: whether Derive's SP1 program proves that
///      blob equals the state transition is not public (ADR 0031, decision 2). The entry carries no signature: the batch
///      is the trust, Derive's sequencer authors the blob, as for the records. **Derive publishes no layout for the
///      blob**; the entry's byte layout (below) is reverse engineered from 70 consecutive real batches, and a layout change
///      makes {update} revert (the checks fail), it never produces a wrong price silently. The residual risk is a
///      verifier that accepts "an entry" at a prover-chosen offset: a hostile submitter cannot alter blob bytes, but
///      could point at misaligned real bytes. The decode therefore pins ~60 bytes: the previous entry's 18-byte
///      trailer, the 16-byte name, the Some tag, the price and confidence tags, confidence exactly 1e18, three
///      `0xfc` timestamps and deadline = timestamp + 3600; a misaligned read needs that many attacker-controlled
///      contiguous bytes in the blob.
///
/// @dev **Entry layout** (Rust bincode varints: a tag byte < 251 is the value; 0xfc u32, 0xfd u64, 0xfe u128, little
///      endian). With `o` the start of the 16-byte name:
///      `o-18..o` the 18-byte trailer every table entry ends with ‖ `o..o+16` name, zero padded ‖ `0x01` (Some) ‖
///      price varint (0xfd or 0xfe), USD scaled 1e18 ‖ confidence varint = 1e18 ‖ `0xfc`+u32 t1 (the entry's own
///      timestamp) ‖ `0xfc`+u32 t2 (deadline, t1 + 3600) ‖ `0xfc`+u32 t3 (t1 + 180, not checked).
///
/// @dev **Who chooses the price.** Derive's sequencer, once per batch (the spot held about a minute before the
///      batch's last operation; inside the minute's index candle in all 70 batches measured). The submitter chooses only *when* to {update}, and only among batches Ethereum still
///      holds: VAPP keeps one commitment, so at most the newest batch, and a price must be newer than the stored one.
///      Derive's sequencer, or its owner turned hostile, can post any price (the same trust as the records).
///
/// @dev **Age is the price's own.** Never the block of the submit. {update} requires `t1 <= lastOpTimestamp` (the
///      proven maxOpTimestamp of the batch) and `lastOpTimestamp - t1 <= {MAX_PRICE_LAG}`; the batch itself must be
///      at most {MAX_BATCH_AGE} old, the adapter's own limit; `t1` must be newer than the stored price (replay and
///      older-price refusal). Reads then age the price by `t1`: {getLatestPrice} is `stale` once `t1` is
///      {HEARTBEAT} old but still returns the price (ADR 0029: staleness never changes the value); {latestRoundData}
///      reports `updatedAt = t1`, which is never in the future (`t1 <= lastOpTimestamp <= block.timestamp` at update),
///      so it cannot win the freshness race by clamping (audit finding M-01), and `answer = 0` while stale.
///
/// @dev No owner, no setter, no upgrade: VAPP, the program key, the verifier, the asset and the currency are
///      immutable. A VAPP program or verifier rotation makes {update} revert ({ProgramChanged}); the stored price
///      then ages to stale and, after 7 days, out of use. Family: ADR 0031 ("A HYPE price from the same batch").
/* solhint-disable contract-name-camelcase */
contract DeriveCelestiaSpot_CustomPriceFeed is ICustomPriceFeed, INavSourcedPriceFeed {
    /// @notice The shares that hold the price entry, and where it starts in their joined payloads.
    /// @param entryOffset Offset of the entry's 16-byte name in the concatenated share payloads (headers stripped).
    /// @param shares      Consecutive shares covering the 18 bytes before the name up to the end of t3.
    struct PriceProof {
        uint256 entryOffset;
        DeriveCelestiaAttestedBalanceAdapter.ShareProof[] shares;
    }

    /// @notice The stored price, packed in two slots.
    /// @param price8     USD price, 8 decimals (price18 floored).
    /// @param timestamp  t1, the price item's own timestamp.
    /// @param epoch      The batch commitment the price was proven against.
    struct Latest {
        uint128 price8;
        uint64 timestamp;
        bytes32 epoch;
    }

    /// @inheritdoc INavSourcedPriceFeed
    /// @dev `address(0)`: no NAV dependency (nothing is read back out of the NAV).
    address public constant override BASE_ASSET = address(0);

    /// @notice Age of the stored price, by its own timestamp, at which {getLatestPrice} reports it stale. Register the
    ///         asset with the same heartbeat (the calculator's freshness gate is `age < heartbeat`).
    uint256 public constant HEARTBEAT = 1 hours;

    /// @notice How old the newest batch may be, by VAPP's proven `lastOpTimestamp`, for {update}: the adapter's limit.
    uint256 public constant MAX_BATCH_AGE = 30 minutes;

    /// @notice How far before the batch's `lastOpTimestamp` the price's timestamp may be. Real batches: 1 to 8 s.
    uint256 public constant MAX_PRICE_LAG = 300;

    /// @notice Derive's Celestia namespace (share version 0), the one `DeriveCelestiaAttestedBalanceAdapter.NAMESPACE`
    ///         holds. Real-batch proofs only verify under it.
    bytes29 public constant NAMESPACE = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");

    /// @notice Share proofs a price proof may carry. The entry head is 76 bytes at most, so at most two shares.
    uint256 public constant MAX_SHARES = 2;

    /// @notice The deadline the entry carries, in the layout of a signed spot item: `t2 = t1 + ITEM_DEADLINE`.
    uint256 public constant ITEM_DEADLINE = 3600;

    /// @notice Every entry of the feed table ends with these 18 bytes (40 of 40 entries in each of 4 consecutive blobs
    ///         checked), so here they mark that a table entry ends at `o`, not which one: a market listed before HYPE
    ///         does not move them.
    ///         u64 `fd 004a4d220f000000`, u64 `fd 00a0db215d000000`.
    bytes18 public constant PREVIOUS_ENTRY_TRAILER = hex"fd004a4d220f000000fd00a0db215d000000";

    uint256 private constant _CONFIDENCE = 1e18;
    uint256 private constant _FIRST_HEADER = 34;
    uint256 private constant _CONT_HEADER = 30;
    uint256 private constant _TRAILER = 18;
    /// @dev Price8 = price18 / 1e10.
    uint256 private constant _SCALE = 1e10;

    /// @notice Derive's VerifiableApp (VAPP).
    IDeriveVerifiableApp public immutable VAPP;
    /// @notice The reviewed SP1 program key; {update} reverts if VAPP's differs.
    bytes32 public immutable PINNED_VKEY;
    /// @notice The reviewed SP1 verifier; {update} reverts if VAPP's differs.
    address public immutable PINNED_VERIFIER;
    /// @notice The Ethereum token this feed prices (the HYPE OFT).
    address public immutable ASSET;
    /// @notice The entry's 16-byte currency name as it sits in the blob (`"HYPE"` padded with zero bytes).
    bytes16 public immutable CURRENCY;

    Latest private _latest;

    /// @notice The price stored by {update}.
    event PriceUpdated(uint256 price8, uint256 timestamp, bytes32 indexed epoch);

    error InvalidShareProof();
    error ProgramChanged(bytes32 programVKey, address verifier);
    /// @notice VAPP's `lastOpTimestamp` is more than {MAX_BATCH_AGE} before now, or after it.
    error BatchNotCurrent(uint256 lastOpTimestamp);
    error BadShareCount(uint256 count);
    error SharesNotContiguous();
    /// @notice The entry or its head lies outside the joined shares.
    error BadOffset(uint256 offset, uint256 length);
    error WrongMarket(bytes16 found);
    error MissingTrailer(bytes18 found);
    error BadEncoding(uint256 at, uint8 tag);
    error BadConfidence(uint256 confidence);
    error BadDeadline(uint256 timestamp, uint256 deadline);
    error ZeroPrice();
    /// @notice The price's timestamp is after the batch's `lastOpTimestamp`.
    error PriceFromFuture(uint256 timestamp, uint256 lastOpTimestamp);
    /// @notice The price's timestamp is more than {MAX_PRICE_LAG} before the batch's `lastOpTimestamp`.
    error PriceTooOld(uint256 timestamp, uint256 lastOpTimestamp);
    /// @notice The price is not newer than the stored one (a replay, or an older price).
    error NotNewer(uint256 timestamp, uint256 stored);

    /// @param vapp_     Derive's VerifiableApp.
    /// @param vkey_     The reviewed SP1 program key.
    /// @param verifier_ The reviewed SP1 verifier.
    /// @param asset_    The ERC-20 this feed prices.
    /// @param currency_ The 16-byte currency name of the entry (`bytes16("HYPE")`).
    constructor(address vapp_, bytes32 vkey_, address verifier_, address asset_, bytes16 currency_) {
        VAPP = IDeriveVerifiableApp(OracleArgumentChecks.assertNonZeroAddress(vapp_));
        PINNED_VKEY = vkey_;
        PINNED_VERIFIER = OracleArgumentChecks.assertNonZeroAddress(verifier_);
        ASSET = OracleArgumentChecks.assertERC20Address(asset_);
        OracleArgumentChecks.assertNotZeroNumber(uint128(currency_));
        CURRENCY = currency_;
    }

    //
    // Update
    //

    /// @notice Stores the HYPE price proven from VAPP's newest batch. Permissionless.
    /// @param first The blob's share 0 (it fixes the share count, and so the tree shape).
    /// @param p     The shares holding the price entry and the entry's offset.
    function update(DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first, PriceProof memory p) external {
        if (VAPP.programVKey() != PINNED_VKEY || VAPP.verifier() != PINNED_VERIFIER) {
            revert ProgramChanged(VAPP.programVKey(), VAPP.verifier());
        }
        uint256 lastOp = VAPP.lastOpTimestamp();
        // forge-lint: disable-next-line(block-timestamp)
        if (lastOp > block.timestamp || block.timestamp - lastOp > MAX_BATCH_AGE) revert BatchNotCurrent(lastOp);

        bytes32 epoch = VAPP.celestiaLastCommitment();
        uint256 numShares = _provenShareCount(epoch, first);
        bytes memory data = _join(epoch, numShares, p.shares);
        (uint256 price18, uint256 t1) = _decode(data, p.entryOffset);

        uint256 price8 = price18 / _SCALE;
        if (price8 == 0) revert ZeroPrice();
        if (t1 > lastOp) revert PriceFromFuture(t1, lastOp);
        if (lastOp - t1 > MAX_PRICE_LAG) revert PriceTooOld(t1, lastOp);
        uint256 stored = _latest.timestamp;
        if (t1 <= stored) revert NotNewer(t1, stored);

        // price18 < 2^128 (u128 at most) so price8 fits; t1 < 2^32.
        // forge-lint: disable-next-line(unsafe-typecast)
        _latest = Latest({price8: uint128(price8), timestamp: uint64(t1), epoch: epoch});
        emit PriceUpdated(price8, t1, epoch);
    }

    /// @notice The stored price: USD (8 decimals), its own timestamp, and the batch commitment it was proven against.
    function latest() external view returns (uint256 price8, uint256 timestamp, bytes32 epoch) {
        Latest memory l = _latest;
        return (l.price8, l.timestamp, l.epoch);
    }

    //
    // ICustomPriceFeed
    //

    /// @inheritdoc ICustomPriceFeed
    /// @dev The stored price, stale once its own timestamp is {HEARTBEAT} old (the price is still returned: ADR 0029).
    ///      `(0, true)` only before the first {update}.
    function getLatestPrice() external view override returns (uint256 price, bool stale) {
        Latest memory l = _latest;
        if (l.timestamp == 0) return (0, true);
        // forge-lint: disable-next-line(block-timestamp)
        return (l.price8, block.timestamp - l.timestamp >= HEARTBEAT);
    }

    /// @inheritdoc ICustomPriceFeed
    function decimals() external pure override returns (uint8) {
        return NAV_DECIMALS;
    }

    /// @inheritdoc ICustomPriceFeed
    function underlyingAssetSupported() external view override returns (address) {
        return ASSET;
    }

    /// @inheritdoc ICustomPriceFeed
    /// @dev `updatedAt` and `startedAt` are the price's own timestamp t1, never `block.timestamp` and never in the
    ///      future; `answer` is 0 while stale. All zero before the first {update}.
    function latestRoundData() external view override returns (uint80, int256, uint256, uint256, uint80) {
        Latest memory l = _latest;
        if (l.timestamp == 0) return (0, 0, 0, 0, 0);
        // forge-lint: disable-next-line(block-timestamp)
        bool stale = block.timestamp - l.timestamp >= HEARTBEAT;
        // forge-lint: disable-next-line(unsafe-typecast)
        return (0, stale ? int256(0) : int256(uint256(l.price8)), l.timestamp, l.timestamp, 0);
    }

    /// @inheritdoc ICustomPriceFeed
    /// @dev The one input is the price itself: `(t1, HEARTBEAT)`; `(0, HEARTBEAT)` before the first {update}.
    function governingFeedFreshness() external view override returns (uint256 updatedAt, uint256 heartbeat) {
        return (_latest.timestamp, HEARTBEAT);
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId) external pure override returns (bool) {
        return interfaceId == type(ICustomPriceFeed).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    //
    // Proof and decode
    //

    /// @dev Verifies the blob's first share at index 0 and returns the share count it records.
    function _provenShareCount(bytes32 epoch, DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first)
        private
        pure
        returns (uint256 numShares)
    {
        if (first.index != 0) revert CelestiaShareProof.NotFirstShare();
        numShares = CelestiaShareProof.numSharesOf(first.share);
        bytes32 root =
            CelestiaShareProof.commitmentOf(first.share, NAMESPACE, 0, numShares, first.nmtSiblings, first.rfcSiblings);
        if (root != epoch) revert InvalidShareProof();
    }

    /// @dev Verifies each share against `epoch` at its blob index (consecutive, tree shape from the proven share
    ///      count) and joins the payloads, so the bytes are exactly the ones Derive posted.
    function _join(bytes32 epoch, uint256 numShares, DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory shares)
        private
        pure
        returns (bytes memory data)
    {
        uint256 k = shares.length;
        if (k == 0 || k > MAX_SHARES) revert BadShareCount(k);
        data = new bytes(k * (CelestiaShareProof.SHARE_SIZE - _CONT_HEADER));
        uint256 len;
        for (uint256 j; j < k; ++j) {
            DeriveCelestiaAttestedBalanceAdapter.ShareProof memory s = shares[j];
            if (s.index != shares[0].index + j) revert SharesNotContiguous();
            bytes32 root =
                CelestiaShareProof.commitmentOf(s.share, NAMESPACE, s.index, numShares, s.nmtSiblings, s.rfcSiblings);
            if (root != epoch) revert InvalidShareProof();
            uint256 header = s.index == 0 ? _FIRST_HEADER : _CONT_HEADER;
            uint256 size = CelestiaShareProof.SHARE_SIZE - header; // share length checked = 512 by commitmentOf
            bytes memory share = s.share;
            assembly ("memory-safe") {
                mcopy(add(add(data, 32), len), add(add(share, 32), header), size)
            }
            len += size;
        }
        assembly ("memory-safe") {
            mstore(data, len)
        }
    }

    /// @dev Decodes the entry whose name starts at `o`: every check of the layout, in byte order. Returns the price
    ///      (1e18) and the item's timestamp t1.
    function _decode(bytes memory d, uint256 o) private view returns (uint256 price18, uint256 t1) {
        uint256 len = d.length;
        if (o < _TRAILER || o + 17 > len) revert BadOffset(o, len);
        bytes16 name;
        bytes18 trailer;
        assembly ("memory-safe") {
            name := mload(add(add(d, 32), o))
            trailer := mload(add(add(d, 32), sub(o, 18)))
        }
        if (name != CURRENCY) revert WrongMarket(name);
        if (trailer != PREVIOUS_ENTRY_TRAILER) revert MissingTrailer(trailer);
        if (uint8(d[o + 16]) != 1) revert BadEncoding(o + 16, uint8(d[o + 16]));

        uint256 i = o + 17;
        uint8 tag = _tag(d, i);
        if (tag != 0xfd && tag != 0xfe) revert BadEncoding(i, tag);
        uint256 width = tag == 0xfd ? 8 : 16;
        price18 = _le(d, i + 1, width);
        i += 1 + width;

        tag = _tag(d, i);
        uint256 confidence = tag == 0xfd ? _le(d, i + 1, 8) : 0;
        if (confidence != _CONFIDENCE) revert BadConfidence(confidence);
        i += 9;

        t1 = _u32(d, i);
        uint256 t2 = _u32(d, i + 5);
        _u32(d, i + 10); // t3: the tag and width are checked, the value is not used
        if (t2 != t1 + ITEM_DEADLINE) revert BadDeadline(t1, t2);
    }

    function _tag(bytes memory d, uint256 i) private pure returns (uint8) {
        if (i >= d.length) revert BadOffset(i, d.length);
        return uint8(d[i]);
    }

    /// @dev Little-endian unsigned integer of `n` bytes at `i`.
    function _le(bytes memory d, uint256 i, uint256 n) private pure returns (uint256 v) {
        if (i + n > d.length) revert BadOffset(i + n, d.length);
        for (uint256 j = n; j > 0; --j) {
            v = (v << 8) | uint8(d[i + j - 1]);
        }
    }

    /// @dev A `0xfc` varint (u32) at `i`.
    function _u32(bytes memory d, uint256 i) private pure returns (uint256) {
        uint8 tag = _tag(d, i);
        if (tag != 0xfc) revert BadEncoding(i, tag);
        return _le(d, i + 1, 4);
    }
}
