// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {AttestedValueCache} from "src/balances/AttestedBalanceAdapters/AttestedValueCache.sol";
import {DeriveRecordReader} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecordReader.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {IDeriveRecordProofs} from "src/balances/AttestedBalanceAdapters/derive/IDeriveRecordProofs.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";

/// @notice The parts of Derive v3's `VerifiableApp` (VAPP) this adapter reads.
interface IDeriveVerifiableApp {
    function celestiaLastCommitment() external view returns (bytes32);
    /// @notice The trusted Celestia head and the newest batch's blob commitment. Every batch raises `height`; the
    ///         owner's `setCelestiaAnchor` writes all three.
    function getCelestiaAnchor() external view returns (uint64 height, bytes32 headerHash, bytes32 lastCommitment);
    function programVKey() external view returns (bytes32);
    function verifier() external view returns (address);
    /// @notice The newest proven batch's `maxOpTimestamp` (an SP1 public input); 0 after an owner `setRoot`.
    function lastOpTimestamp() external view returns (uint64);
    /// @notice The state root. Written at `initialize`, by `submitBatch` and by the owner's `setRoot`.
    function stateRoot() external view returns (bytes32);
}

/// @title Derive v3 Balance Adapter (attested from Derive's Celestia batch data)
/// @author KPK
/// @notice Reports a fund Safe's collateral and option positions on Derive v3. Derive keeps account state on its
///         sequencer; Ethereum holds the `VerifiableApp` (VAPP), which stores the Celestia share commitment of the
///         newest batch's data blob (`celestiaLastCommitment()`). Each blob carries the full record of every
///         subaccount that changed in that batch. A submitter proves the shares holding the fund's records against
///         that commitment; this adapter decodes the records and caches one value per token: collateral, plus every
///         option at Derive's mark, less USDC debt, as credit-only legs (see the dev note).
///
/// @dev **What the proof binds — the statement ADR 0022 requires of every member.** The cached amount is bound to the
///      bytes Derive posted to Celestia for the newest batch. It is NOT bound to `VAPP.stateRoot()`: whether Derive's
///      SP1 program proves that blob equals the state transition is not public. The owner and subaccount id come from
///      the same bytes. The Derive-asset → token table, the option market table and decimals are constructor
///      constants, not attested.
///
///      **Valuation: Derive's mark and spot, from Derive's signed feeds.** Options are cash-settled in Derive's USDC
///      cash asset, so 1 cash token = 1 USD. A submit carries Derive's signed spot, forward, rate and vol feed items;
///      {PRICER} (a separate immutable contract, see `derive/DeriveOptionPricer.sol`) verifies them against its fixed
///      signer set and values every option of every submitted subaccount at Derive's mark (Black-76 on Derive's SVI
///      slice for a live option, intrinsic value at Derive's 30-minute settlement TWAP for an expired one), long
///      rounded down, short rounded up. It also returns the signed spot of every non-cash collateral asset the
///      adapter asks for. Perps are not valued and refuse the submit ({PerpsNotAllowed}).
///
///      **Debt and covered options: equity per subaccount.** A subaccount that holds options or a negative balance
///      (Derive auto-borrows USDC to buy an option) has its equity worked out in USD, 12 decimals: cash at 1, every
///      other collateral asset at the signed spot (positive balances rounded down, a debt rounded up), options as
///      above; a positive balance of an asset {PRICER} has no spot for counts as 0 (see the legs). **The equity must
///      be at least 0 on its own** ({NegativeEquity}). A contract cannot prove the submitter showed every subaccount
///      of the wallet, so this, with every submit rewriting all the account's cached tokens (see Freshness), is what
///      keeps omission safe: leaving a subaccount out can only lower the figure, never keep its legs from an earlier
///      submit. Netting a deficit in one subaccount against another's surplus would let a submitter drop the
///      deficit's subaccount and over-report. This assumes Derive has no recourse from one subaccount to another
///      (each is its own margin account; ADR 0031 lists the confirmation as open).
///
///      **Legs are credit-only** (ADR 0022 refuses debt legs), in this order: (1) a non-cash asset with a positive
///      balance stays in its own units, so a fund denominated in that asset keeps its legs in that asset; (2) cash,
///      options and every debt, a non-cash debt at spot rounded up, net into {CASH_TOKEN}; (3) if that net is
///      negative, the subaccount's spot-priced non-cash legs shrink by the shortfall, in record order, each by the
///      units worth it at spot rounded up (against the fund), so they are worth at most the equity at the signed
///      spot. A non-cash asset {PRICER} has no spot for (`isSpotAsset`, read at deployment) is booked whole when
///      positive and neither priced nor shrunk: it stays out of the equity, so the priced legs alone must cover the
///      shortfall ({NegativeEquity}); a debt in it is refused by the pricer. The shortfall is never covered by another
///      subaccount's cash: each subaccount's legs are its own. A subaccount with only non-negative collateral and no
///      options needs no price and books as is. The NAV Calculator then prices each leg at its own feed, so the USD
///      total differs from the equity by that feed's spread to Derive's.
///
///      **Acceptance rules,** each fail-loud in {_verifyPayload}: the blob's first share must verify at index 0 (it
///      fixes the share count, and so the tree shape); every record share must verify at its stated blob index, and
///      a record's shares must be consecutive, so the decoded bytes are exactly the posted bytes; the record's owner
///      must be the account; the subaccount must hold no perps; options and negative balances need a {PRICER}, which
///      applies its own feed rules (every item signed by every signer, within its deadline, fresh, and used); every
///      non-zero balance must be in a mapped asset at `subId` 0 (the asset table ignores `subId`); each priced
///      subaccount's equity must be at least 0; subaccount ids must be strictly ascending, and each record must start
///      at or after the end of the previous one in the blob, so no bytes are read twice (a multi-byte id's head also
///      decodes, a few bytes in, as a record with a smaller id); VAPP's `programVKey()` and `verifier()` must equal
///      the reviewed pair passed to the constructor, and its newest batch must be at most {MAX_ATTESTATION_AGE} old.
///      A later rotation or an older batch also makes cached entries read 0 ({_isLive}).
///
///      **Freshness.** Only the newest batch's commitment is on Ethereum, and a blob only carries subaccounts that
///      changed, so a submit needs the fund's records in the newest batch. The intended flow touches the account
///      first (a dust transfer between the fund's own subaccounts) and submits in the settlement transaction.
///      The epoch ({_anchor}) moves at every batch, one without a blob included, so cached entries read 0 after the
///      next batch (about 10 minutes). VAPP does not require the commitment to change, so after a blob-less batch
///      the old shares still prove and a submitter can replay them under the new epoch (ADR 0031, Before
///      acceptance 3). Cached entries also read 0 once the newest batch is older than {MAX_ATTESTATION_AGE} by VAPP's
///      proven `lastOpTimestamp`: if Derive stops posting batches while its sequencer keeps trading, neither a late
///      first submit nor a replay can make the stalled batch count again. An earlier anchor the owner's
///      `setCelestiaAnchor` writes back revives an entry only while VAPP's `stateRoot` and `lastOpTimestamp` equal
///      their values at the submit ({_anchor}). A submit
///      replaces the account's whole Derive figure: every token the account has cached is settled again with those
///      its records cover, and a token that comes to 0 is removed from the cache ({_dropsZeroValues}) rather than
///      kept as a live 0 a third party could clear. So legs of a subaccount left out of a later submit in the same
///      batch read 0 instead of staying at an older valuation, and a value that fell to zero replaces the old one.
///      Every subaccount holding value must therefore be in one submit, so {MAX_SUBACCOUNTS} bounds them per fund.
///
///      **Framing is a consistency check, not a proof.** The record's offset is chosen by the submitter; the adapter
///      requires the next record's head right after it, or the previous record ending exactly where it starts.
///      Framing by the previous record needs that record's shares too, from the one it starts in (the proof's
///      first), and it may belong to anyone and be large: its shares have their own cap ({MAX_PREVIOUS_SHARES}).
///      The fund should still hold two adjacent subaccount ids and touch both, so each frames the other with its own
///      small record.
///
///      Trust model and alternatives: `docs/decisions/0031-derive-celestia-attested-adapter.md`. Family: ADR 0022.
contract DeriveCelestiaAttestedBalanceAdapter is AttestedValueCache, IDeriveRecordProofs {
    //
    // Constants & immutables
    //

    /// @notice Derive's Celestia namespace (share version 0). Defined in {DeriveRecordReader}, which proves against it.
    bytes29 public constant NAMESPACE = DeriveRecordReader.NAMESPACE;

    /// @notice Upper bound on subaccounts per submit. A submit replaces the account's whole figure, so this also
    ///         bounds the subaccounts holding value a fund can have read.
    uint256 public constant MAX_SUBACCOUNTS = 8;

    /// @notice Upper bound on the shares that hold a subaccount's record, from the one it starts in to the one holding
    ///         its last byte; enforced in {DeriveRecordReader}. A proof may carry one share past them, for the next
    ///         record's head. A collateral-only record fits in one or two. An option takes 30 to 46 bytes, so 32
    ///         shares hold a record of about 330 options; a larger record is refused by size ({TooManyShares}).
    uint256 public constant MAX_SHARES_PER_SUBACCOUNT = DeriveRecordReader.MAX_SHARES_PER_SUBACCOUNT;

    /// @notice Upper bound on the shares a framing previous record spans (`usePrevious`), the one the record starts
    ///         in included: about 1,150 options. That record may be anyone's; 400 options span 39 shares. The
    ///         per-transaction gas cap, not these share caps, bounds a submit first (ADR 0031, Implementation).
    uint256 public constant MAX_PREVIOUS_SHARES = DeriveRecordReader.MAX_PREVIOUS_SHARES;

    /// @notice Upper bound on distinct tokens cached per account.
    uint256 public constant MAX_TOKENS_PER_ACCOUNT = 8;

    /// @notice How old the newest batch may be, by VAPP's proven `lastOpTimestamp`, for its records to be submitted
    ///         or read. Batches land about every 10 minutes and the intended flow submits and reads in one
    ///         transaction, so this only bites when Derive stops posting batches: its sequencer can keep settling
    ///         trades that spend the collateral while the anchor, and so the epoch, stays put.
    uint256 public constant MAX_ATTESTATION_AGE = 30 minutes;

    /// @dev Derive amounts are 12-decimal fixed point.
    uint8 private constant _DERIVE_DECIMALS = 12;

    IDeriveVerifiableApp public immutable VAPP;

    /// @notice The reviewed SP1 program key. Reads and writes refuse once VAPP reports another.
    bytes32 public immutable PINNED_VKEY;

    /// @notice The reviewed SP1 verifier. Reads and writes refuse once VAPP reports another.
    address public immutable PINNED_VERIFIER;

    /// @notice The token options settle into and USDC debt is owed in (Derive's USDC cash asset, mapped). Zero when
    ///         there is no {PRICER}.
    address public immutable CASH_TOKEN;

    /// @notice Values options and non-cash collateral from Derive's signed feeds. Zero: any record holding options or
    ///         a negative balance is refused.
    IDeriveOptionPricer public immutable PRICER;

    /// @notice Derive protocol asset id → Ethereum token. Set once in the constructor.
    mapping(address deriveAsset => address token) public tokenOf;

    /// @dev Token decimals, read once in the constructor.
    mapping(address token => uint8) private _decimals;

    /// @dev Whether {PRICER} has a spot for a mapped non-cash Derive asset, read once in the constructor. A positive
    ///      balance of one it has none for is booked whole and kept out of the equity.
    mapping(address deriveAsset => bool) private _hasSpot;

    address[] private _deriveAssets;

    //
    // Errors
    //

    error ProgramChanged(bytes32 vkey, address verifier);
    error EmptyPayload();
    error TooManySubaccounts(uint256 count);
    error SubaccountsNotAscending(uint256 subaccountId);
    /// @notice The record starts before the previous proof's record ends: the same blob bytes read twice.
    error RecordsOverlap(uint256 subaccountId);
    error WrongOwner(uint256 subaccountId, address found);
    error PerpsNotAllowed(uint256 subaccountId, uint256 perps);
    /// @notice The record holds options and the adapter has no {PRICER}.
    error UnmappedOption(uint256 subaccountId, address optionAsset);
    /// @notice A subaccount's own equity is below 0: its debt and short options exceed its own collateral and long
    ///         options at Derive's marks. Never netted against another subaccount.
    error NegativeEquity(uint256 subaccountId);
    /// @notice The newest batch is older than {MAX_ATTESTATION_AGE}.
    error BatchTooOld(uint256 lastOpTimestamp);
    /// @notice A negative collateral balance and no {PRICER} to value the debt.
    error NegativeBalance(uint256 subaccountId, address deriveAsset);
    /// @notice A non-zero balance in an unmapped asset, or in a mapped one under a non-zero `subId`.
    error UnmappedAsset(uint256 subaccountId, address deriveAsset);

    //
    // Constructor
    //

    /// @param vapp_           Derive's `VerifiableApp` proxy.
    /// @param navCalculator_  The NAVCalculator (validated by {AttestedValueCache}).
    /// @param admin_          Holder of `DEFAULT_ADMIN_ROLE`, which grants `SUBMITTER_ROLE`.
    /// @param pinnedVKey_     The reviewed `programVKey`. Must equal VAPP's at deployment.
    /// @param pinnedVerifier_ The reviewed `verifier`. Must equal VAPP's at deployment.
    /// @param deriveAssets_   Derive protocol asset ids (as `WithdrawalOutbox.resolveAsset` knows them).
    /// @param tokens_         The Ethereum token for each Derive asset id.
    /// @param cashAsset_      Derive asset id options settle into (USDC). Must be mapped when `pricer_` is set, and
    ///                        then be the only asset mapped to its token (another would be valued at $1, never priced).
    /// @param pricer_         The pricer, or zero to refuse records holding options or debt.
    constructor(
        address vapp_,
        address navCalculator_,
        address admin_,
        bytes32 pinnedVKey_,
        address pinnedVerifier_,
        address[] memory deriveAssets_,
        address[] memory tokens_,
        address cashAsset_,
        address pricer_
    ) AttestedValueCache(navCalculator_, admin_) {
        if (vapp_ == address(0) || pinnedVKey_ == bytes32(0) || pinnedVerifier_ == address(0)) {
            revert InvalidArguments();
        }
        AddressCheckLib.requireContract(vapp_, "VerifiableApp");
        uint256 n = deriveAssets_.length;
        if (n == 0 || n != tokens_.length || n > MAX_TOKENS_PER_ACCOUNT) revert InvalidArguments();

        VAPP = IDeriveVerifiableApp(vapp_);
        PINNED_VKEY = pinnedVKey_;
        PINNED_VERIFIER = pinnedVerifier_;
        // A pair that does not match the live VAPP would deploy an adapter that can never read.
        if (!_programPinned()) revert ProgramChanged(VAPP.programVKey(), VAPP.verifier());

        for (uint256 i; i < n; ++i) {
            address asset = deriveAssets_[i];
            address token = tokens_[i];
            if (asset == address(0) || token == address(0) || tokenOf[asset] != address(0)) revert InvalidArguments();
            AddressCheckLib.requireContract(token, "Token");
            tokenOf[asset] = token;
            _decimals[token] = IERC20Metadata(token).decimals();
            _deriveAssets.push(asset);
        }

        if (pricer_ != address(0)) {
            AddressCheckLib.requireContract(pricer_, "DeriveOptionPricer");
            address cash = tokenOf[cashAsset_];
            if (cash == address(0)) revert InvalidArguments();
            CASH_TOKEN = cash;
            PRICER = IDeriveOptionPricer(pricer_);
            for (uint256 i; i < n; ++i) {
                address asset = deriveAssets_[i];
                if (asset == cashAsset_) continue;
                if (tokens_[i] == cash) revert InvalidArguments();
                _hasSpot[asset] = IDeriveOptionPricer(pricer_).isSpotAsset(asset);
            }
        }
    }

    //
    // Mutators
    //

    /// @notice Typed convenience over {IAttestedBalanceAdapter.submit}. Requires `SUBMITTER_ROLE`.
    /// @param firstShare The blob's share 0 with its proof; it fixes the blob's share count.
    /// @param feeds      `abi.encode(IDeriveOptionPricer.Feeds)`: the signed feed items that price the options.
    /// @dev Funnels through `_submitPayload`, the family's single write path.
    function submitSubaccounts(
        address account,
        ShareProof calldata firstShare,
        SubaccountProof[] calldata proofs,
        bytes calldata feeds
    ) external {
        _submitPayload(account, abi.encode(firstShare, proofs, feeds));
    }

    //
    // Reads
    //

    /// @notice The mapped Derive asset ids, in constructor order.
    function deriveAssets() external view returns (address[] memory) {
        return _deriveAssets;
    }

    function protocolName() external pure returns (string memory) {
        return ProtocolNames.DERIVE_V3;
    }

    /// @inheritdoc IPositionDescribable
    /// @dev `["Collateral"]` — the token is in `balanceAsset`; the argument is ignored. The amount is net of
    ///      options and debt (contract NatSpec).
    function positionLabels(bytes calldata) external pure override returns (string[] memory out) {
        out = new string[](1);
        out[0] = "Collateral";
    }

    //
    // Hooks — the attested family contract
    //

    /// @inheritdoc AttestedValueCache
    /// @dev Decodes `abi.encode(ShareProof firstShare, SubaccountProof[], bytes feeds)`, verifies the first share and
    ///      every subaccount record against the commitment of the anchor `epoch` hashes, has {PRICER} value their
    ///      options and non-cash collateral from `feeds`, and returns one value per token. The returned `ctxs` are
    ///      empty: this member keeps no state beside the attestation and {_assetLegs} ignores `ctx`.
    function _verifyPayload(bytes32 epoch, address account, bytes memory data)
        internal
        view
        override
        returns (address[] memory assets, uint256[] memory values, bytes[] memory ctxs)
    {
        if (!_programPinned()) revert ProgramChanged(VAPP.programVKey(), VAPP.verifier());
        (bytes32 live, bytes32 commitment, uint256 lastOp) = _anchor();
        if (!_fresh(lastOp)) revert BatchTooOld(lastOp);
        (ShareProof memory first, SubaccountProof[] memory proofs, bytes memory feeds) =
            abi.decode(data, (ShareProof, SubaccountProof[], bytes));
        // The base read `epoch` earlier in this call, so this is the same anchor: the shares are proven against the
        // commitment the cached epoch hashes. Keep `epoch` used: without it via_ir emits about 4.4 kB more runtime
        // code, past EIP-170.
        assert(live == epoch);
        (assets, values) = _settle(_collect(commitment, account, first, proofs, feeds));
        ctxs = new bytes[](assets.length);
    }

    /// @dev Verifies the first share and every subaccount record, then books them: without a {PRICER}, collateral
    ///      only; with one, {_bookPriced}.
    function _collect(
        bytes32 commitment,
        address account,
        ShareProof memory first,
        SubaccountProof[] memory proofs,
        bytes memory feeds
    ) private view returns (Book memory book) {
        uint256 n = proofs.length;
        if (n == 0) revert EmptyPayload();
        if (n > MAX_SUBACCOUNTS) revert TooManySubaccounts(n);
        uint256 numShares = DeriveRecordReader.provenShareCount(commitment, first);
        book = _newBook(account);

        DeriveRecord.Record[] memory recs = new DeriveRecord.Record[](n);
        uint256 total;
        uint256 prevEnd; // blob data offset just past the previous proof's record
        for (uint256 i; i < n; ++i) {
            SubaccountProof memory p = proofs[i];
            if (i != 0 && p.subaccountId <= proofs[i - 1].subaccountId) revert SubaccountsNotAscending(p.subaccountId);

            (DeriveRecord.Record memory rec, uint256 start, uint256 end) =
                DeriveRecordReader.readRecord(commitment, numShares, p);
            // Ascending ids alone let one record be read twice, once through an alias head inside its own bytes.
            if (start < prevEnd) revert RecordsOverlap(p.subaccountId);
            prevEnd = end;
            if (rec.owner != account) revert WrongOwner(p.subaccountId, rec.owner);
            if (rec.perpCount != 0) revert PerpsNotAllowed(p.subaccountId, rec.perpCount);
            if (rec.options.length != 0 && address(PRICER) == address(0)) {
                revert UnmappedOption(p.subaccountId, rec.options[0].asset);
            }
            recs[i] = rec;
            total += rec.options.length;
        }
        if (address(PRICER) == address(0)) {
            for (uint256 i; i < n; ++i) {
                _addCollateral(recs[i], book);
            }
        } else {
            _bookPriced(recs, total, feeds, book);
        }
    }

    /// @dev With a {PRICER}. A subaccount that holds options or debt needs its equity: it is priced and booked by
    ///      {_addEquity}. Any other holds only non-negative collateral, which cannot be below 0 and is booked as is.
    ///      One pricer call covers every option and every spot asset of the submit, so the pricer can reject unused
    ///      feed items; no call is made when nothing needs a price.
    function _bookPriced(DeriveRecord.Record[] memory recs, uint256 total, bytes memory feeds, Book memory book)
        private
        view
    {
        uint256 n = recs.length;
        bool[] memory needs = new bool[](n);
        address[] memory spotAssets = new address[](_deriveAssets.length);
        uint256 ns;
        for (uint256 i; i < n; ++i) {
            needs[i] = recs[i].options.length != 0 || _hasDebt(recs[i]);
            if (needs[i]) ns = _addSpotAssets(recs[i], spotAssets, ns);
        }

        int256[] memory v;
        uint256[] memory spots;
        if (total != 0 || ns != 0) {
            DeriveRecord.Option[] memory all = new DeriveRecord.Option[](total);
            uint256 k;
            for (uint256 i; i < n; ++i) {
                for (uint256 j; j < recs[i].options.length; ++j) {
                    all[k++] = recs[i].options[j];
                }
            }
            assembly ("memory-safe") {
                mstore(spotAssets, ns)
            }
            (v, spots) = PRICER.values(feeds, all, spotAssets);
        }

        uint256 at;
        for (uint256 i; i < n; ++i) {
            if (!needs[i]) {
                _addCollateral(recs[i], book);
                continue;
            }
            _addEquity(recs[i], v, at, spotAssets, spots, book);
            at += recs[i].options.length;
        }
    }

    function _hasDebt(DeriveRecord.Record memory rec) private pure returns (bool) {
        for (uint256 c; c < rec.collateral.length; ++c) {
            if (rec.collateral[c].balance < 0) return true;
        }
        return false;
    }

    /// @dev Appends to `assets` (length `ns`) each asset of `rec` valued at spot ({_needsSpot}), once.
    function _addSpotAssets(DeriveRecord.Record memory rec, address[] memory assets, uint256 ns)
        private
        view
        returns (uint256)
    {
        for (uint256 c; c < rec.collateral.length; ++c) {
            DeriveRecord.Collateral memory col = rec.collateral[c];
            if (!_needsSpot(col, _tokenOf(col))) continue;
            uint256 j;
            while (j < ns && assets[j] != col.asset) ++j;
            if (j == ns) assets[ns++] = col.asset;
        }
        return ns;
    }

    /// @dev Books one subaccount from its equity in USD (12 decimals): cash at 1, every other collateral asset at its
    ///      signed spot, long options at their value, short options and debt at theirs rounded up; a positive balance
    ///      with no spot counts as 0. The equity must be at least 0. It is booked as credit-only legs, in this order:
    ///      1. each non-cash asset with a positive balance stays in its own units;
    ///      2. cash, options and debts (including a non-cash debt, at spot rounded up) net into {CASH_TOKEN};
    ///      3. if that net is negative, the spot-priced non-cash legs shrink by the shortfall, in record order, each
    ///         by the units worth it at spot, rounded up (against the fund). A leg with no spot is booked whole.
    ///      The subaccount's own non-cash legs bear its own debt: they are never reduced by another subaccount's cash.
    function _addEquity(
        DeriveRecord.Record memory rec,
        int256[] memory v,
        uint256 from,
        address[] memory spotAssets,
        uint256[] memory spots,
        Book memory book
    ) private view {
        int256 net; // cash, options and debts, USD
        uint256 nonCash; // positive non-cash collateral with a spot, USD rounded down
        for (uint256 j; j < rec.options.length; ++j) {
            net += v[from + j];
        }
        for (uint256 c; c < rec.collateral.length; ++c) {
            DeriveRecord.Collateral memory col = rec.collateral[c];
            address token = _tokenOf(col);
            if (token == address(0)) {
                if (col.balance == 0) continue;
                revert UnmappedAsset(rec.subaccountId, col.asset);
            }
            if (token == CASH_TOKEN) {
                net += col.balance;
                continue;
            }
            if (!_needsSpot(col, token)) continue;
            uint256 spot = _spotOf(rec, col.asset, spotAssets, spots);
            if (col.balance > 0) nonCash += _usd(col.balance, spot, false);
            else net -= SafeCast.toInt256(_usd(col.balance, spot, true));
        }

        uint256 shortfall;
        if (net < 0) {
            shortfall = SafeCast.toUint256(-net);
            if (shortfall > nonCash) revert NegativeEquity(rec.subaccountId);
        } else if (net > 0) {
            book.credit[_slot(book, CASH_TOKEN)] += SafeCast.toUint256(net);
        }

        for (uint256 c; c < rec.collateral.length; ++c) {
            DeriveRecord.Collateral memory col = rec.collateral[c];
            if (col.balance <= 0) continue;
            address token = _tokenOf(col);
            if (token == address(0) || token == CASH_TOKEN) continue;
            uint256 units = SafeCast.toUint256(col.balance);
            if (shortfall != 0 && _hasSpot[col.asset]) {
                uint256 spot = _spotOf(rec, col.asset, spotAssets, spots);
                uint256 take = Math.min(shortfall, _usd(col.balance, spot, false));
                units -= Math.mulDiv(take, 1e18, spot, Math.Rounding.Ceil);
                shortfall -= take;
            }
            if (units != 0) book.credit[_slot(book, token)] += units;
        }
    }

    /// @dev Whether `col` is valued at {PRICER}'s spot: a mapped non-cash asset held as a debt, or held positive with
    ///      a spot. `token` is `_tokenOf(col)`.
    function _needsSpot(DeriveRecord.Collateral memory col, address token) private view returns (bool) {
        if (token == address(0) || token == CASH_TOKEN) return false;
        return col.balance < 0 || (col.balance > 0 && _hasSpot[col.asset]);
    }

    /// @dev `balance`'s USD value at `spot` (1e18), 12 decimals: `|balance| × spot / 1e18`, rounded up or down.
    function _usd(int256 balance, uint256 spot, bool up) private pure returns (uint256) {
        return Math.mulDiv(SignedMath.abs(balance), spot, 1e18, up ? Math.Rounding.Ceil : Math.Rounding.Floor);
    }

    /// @dev The verified spot the pricer returned for `asset`. Every balance this is called for was requested, so a
    ///      miss is a pricer fault, refused as an unpriced asset.
    function _spotOf(DeriveRecord.Record memory rec, address asset, address[] memory spotAssets, uint256[] memory spots)
        private
        pure
        returns (uint256)
    {
        for (uint256 j; j < spotAssets.length; ++j) {
            if (spotAssets[j] == asset) return spots[j];
        }
        revert UnmappedAsset(rec.subaccountId, asset);
    }

    /// @dev The token `col` is booked as. The table keys on the asset alone, so a balance under a non-zero `subId`
    ///      is treated as unmapped.
    function _tokenOf(DeriveRecord.Collateral memory col) private view returns (address) {
        return col.subId == 0 ? tokenOf[col.asset] : address(0);
    }

    /// @dev Every token in the book, zero included (a zero removes an earlier positive value of the same batch from
    ///      the cache), rounded down to the token's decimals.
    function _settle(Book memory book) private view returns (address[] memory assets, uint256[] memory values) {
        assets = new address[](book.count);
        values = new uint256[](book.count);
        for (uint256 t; t < book.count; ++t) {
            assets[t] = book.tokens[t];
            values[t] = _toTokenUnits(book.credit[t], _decimals[book.tokens[t]]);
        }
    }

    /// @inheritdoc AttestedValueCache
    /// @dev {_anchor}'s epoch; the base refuses a zero epoch.
    function _liveEpoch() internal view override returns (bytes32 epoch) {
        (epoch,,) = _anchor();
    }

    /// @dev The epoch, the hash of `(height, headerHash, lastCommitment, stateRoot, lastOpTimestamp)` (zero while the
    ///      commitment is zero), with the commitment and `lastOpTimestamp`. Every batch raises the height, so the
    ///      epoch moves at every batch, one that posts no new blob included. The owner's `setCelestiaAnchor` writes
    ///      any anchor and leaves `stateRoot` and `lastOpTimestamp` as they are, so an earlier anchor written back
    ///      revives an entry cached under it only while both equal their values at the submit: VAPP's root is the
    ///      same, so no batch has changed the state since the submit, and the entry is still inside its own batch's
    ///      {MAX_ATTESTATION_AGE}. Each is needed: VAPP accepts a batch with `minOp == maxOp == lastOpTimestamp`,
    ///      which moves the root but not the timestamp, and one with `newRoot == oldRoot`, which moves the timestamp
    ///      but not the root and would otherwise keep the entry live past its own batch's age (option marks move with
    ///      time). `stateRoot` is written only by `initialize` (before any entry), `submitBatch` (which raises the
    ///      height anyway) and `setRoot` (which zeroes `lastOpTimestamp`, already a 0 read), so no fresh entry reads 0
    ///      early.
    function _anchor() private view returns (bytes32 epoch, bytes32 commitment, uint256 lastOp) {
        uint64 height;
        bytes32 headerHash;
        (height, headerHash, commitment) = VAPP.getCelestiaAnchor();
        lastOp = VAPP.lastOpTimestamp();
        if (commitment != bytes32(0)) {
            epoch = keccak256(abi.encode(height, headerHash, commitment, VAPP.stateRoot(), lastOp));
        }
    }

    /// @inheritdoc AttestedValueCache
    /// @dev Live iff the epoch is current, the batch is at most {MAX_ATTESTATION_AGE} old by VAPP's proven
    ///      `lastOpTimestamp` (not by when the entry was written, which a replay could refresh), and VAPP still runs
    ///      the reviewed program and verifier. A batch since the submit moves the epoch, and so does the owner's
    ///      `setCelestiaAnchor` writing another anchor; one writing back the submit's anchor revives the entry only as
    ///      {_anchor} allows. VAPP's owner can rotate the program or verifier without a new batch; this turns that into
    ///      a 0 read rather than a figure from a program nobody reviewed.
    function _isLive(Attestation memory a, address) internal view override returns (bool) {
        (bytes32 epoch,, uint256 lastOp) = _anchor();
        return a.epoch == epoch && _fresh(lastOp) && _programPinned();
    }

    /// @dev Whether a batch at `lastOp` is at most {MAX_ATTESTATION_AGE} old. VAPP keeps `lastOpTimestamp <=
    ///      block.timestamp` (it rejects batches from the future).
    function _fresh(uint256 lastOp) private view returns (bool) {
        return block.timestamp - lastOp <= MAX_ATTESTATION_AGE;
    }

    /// @inheritdoc AttestedValueCache
    /// @dev The attested balance as is. A collateral balance has no on-chain component to subtract, so the
    ///      postcondition (never above the attested figure) holds trivially.
    function _liveValue(address, address, uint256 attestedValue) internal pure override returns (uint256) {
        return attestedValue;
    }

    /// @inheritdoc AttestedValueCache
    /// @dev One `Collateral` leg per token; positionId is the VAPP, the trust anchor.
    function _assetLegs(
        address,
        address,
        INAVCalculator.Asset memory meta,
        uint256 liveValue,
        uint256,
        bytes memory,
        bool
    ) internal view override returns (INAVCalculator.PositionBalance[] memory legs) {
        legs = new INAVCalculator.PositionBalance[](1);
        legs[0] = _row(meta, liveValue, abi.encode(address(VAPP)), bytes32(0));
    }

    function _maxAssetsPerAccount() internal pure override returns (uint256) {
        return MAX_TOKENS_PER_ACCOUNT;
    }

    /// @inheritdoc AttestedValueCache
    function _dropsZeroValues() internal pure override returns (bool) {
        return true;
    }

    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.DERIVE;
    }

    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.DERIVE_V3;
    }

    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.DERIVE_V3_SUBACCOUNTS;
    }

    function _positionKind() internal pure override returns (PositionKind) {
        return PositionKind.Collateral;
    }

    //
    // Internal
    //

    function _programPinned() internal view returns (bool) {
        return VAPP.programVKey() == PINNED_VKEY && VAPP.verifier() == PINNED_VERIFIER;
    }

    /// @dev Per-token credits of one submit, in Derive's 12 decimals (the cash token's are USD). Debts are netted per
    ///      subaccount before they reach the book, so there are no debits.
    struct Book {
        address[] tokens;
        uint256[] credit;
        uint256 count;
    }

    /// @dev The tokens the account has cached start in the book, so the submit settles each again (a zero removes
    ///      it) and replaces the account's whole Derive figure. Every token booked is mapped, so a book holds at most
    ///      `_deriveAssets.length` distinct tokens, which the constructor caps at {MAX_TOKENS_PER_ACCOUNT}.
    function _newBook(address account) private view returns (Book memory b) {
        uint256 n = _deriveAssets.length;
        b.tokens = new address[](n);
        b.credit = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            address token = tokenOf[_deriveAssets[i]];
            if (_attestationOf(account, token).epoch != bytes32(0)) _slot(b, token);
        }
    }

    /// @dev Index of `token` in `b`, added if new.
    function _slot(Book memory b, address token) private pure returns (uint256 t) {
        while (t < b.count && b.tokens[t] != token) ++t;
        if (t == b.count) b.tokens[b.count++] = token;
    }

    /// @dev Credits `rec`'s collateral as is. A negative balance is refused: only {_addEquity} values debt.
    function _addCollateral(DeriveRecord.Record memory rec, Book memory b) private view {
        for (uint256 c; c < rec.collateral.length; ++c) {
            DeriveRecord.Collateral memory col = rec.collateral[c];
            if (col.balance < 0) revert NegativeBalance(rec.subaccountId, col.asset);
            if (col.balance == 0) continue;
            address token = _tokenOf(col);
            if (token == address(0)) revert UnmappedAsset(rec.subaccountId, col.asset);
            b.credit[_slot(b, token)] += uint256(col.balance);
        }
    }

    /// @dev 12-decimal Derive amount → token units. Rounds down when the token has fewer decimals.
    function _toTokenUnits(uint256 amount, uint8 decimals) private pure returns (uint256) {
        if (decimals >= _DERIVE_DECIMALS) return amount * 10 ** (decimals - _DERIVE_DECIMALS);
        return amount / 10 ** (_DERIVE_DECIMALS - decimals);
    }
}
