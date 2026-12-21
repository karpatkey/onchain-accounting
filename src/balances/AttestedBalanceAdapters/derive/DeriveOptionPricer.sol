// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SignedMath} from "@openzeppelin/contracts/utils/math/SignedMath.sol";

import {DeriveOptionMath} from "src/balances/AttestedBalanceAdapters/derive/DeriveOptionMath.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @title DeriveOptionPricer
/// @author KPK
/// @notice Stateless, immutable pricer for `DeriveCelestiaAttestedBalanceAdapter`: verifies Derive's signed oracle
///         feeds, values options at Derive's mark and prices collateral at Derive's spot (see
///         {IDeriveOptionPricer-values}).
/// @dev **Feed signatures.** Derive signs its feeds with the Lyra v2 `BaseLyraFeed` scheme, unchanged: EIP-712
///      `FeedData(bytes data,uint256 deadline,uint64 timestamp)` under the domain (name `Lyra{Spot,Forward,Rate,Vol}Feed`,
///      version "1", chain 957 = Derive chain, verifyingContract = that feed's Derive-chain contract). Recovered from
///      live `public/get_latest_signed_feeds` data on 2026-11-20 (derive-spike); not documented by Derive.
///      `data` is re-encoded here from the item's fields, so what is verified is exactly what is priced.
///
///      **Trust.** The signer set is fixed at deployment; every item must carry one signature from each signer.
///      Rotating Derive's signers means deploying a new pricer and a new adapter. The resulting mark is Derive's own
///      model price at the feed timestamps; it is not proven by Derive's state root.
contract DeriveOptionPricer is IDeriveOptionPricer {
    /// @notice Upper bound on signers.
    uint256 public constant MAX_SIGNERS = 8;

    /// @notice Upper bound on configured markets.
    uint256 public constant MAX_MARKETS = 8;

    /// @notice Upper bound on collateral assets priced at a spot feed.
    uint256 public constant MAX_COLLATERAL_SPOTS = 8;

    /// @notice Upper bound on items of each feed kind per call.
    uint256 public constant MAX_FEED_ITEMS = 32;

    /// @notice Maximum age of a spot, forward, rate or vol item used to price a live option.
    uint256 public constant MAX_FEED_AGE = 5 minutes;

    /// @notice Maximum spread between the oldest and newest of the four items (spot, forward, rate, vol) that price one
    ///         live option. Without it a submitter could mix items from different moments of the {MAX_FEED_AGE} window
    ///         (the highest spot with the highest vol); with it each option is valued from one snapshot. Checked per
    ///         option, not per call, so markets are independent of each other. The expiries of one market share its
    ///         one spot item (a second item would be unused), so each expiry's items must lie within
    ///         `MAX_FEED_SPREAD` of that item; the proof builder refetches the feeds when they don't.
    ///         Derive's four kinds sit within 22 s of each other for every option in the recorded fetches, hence 60 s.
    uint256 public constant MAX_FEED_SPREAD = 60 seconds;

    /// @notice How far an item's timestamp may run ahead of `block.timestamp`. Derive stamps items with its own clock,
    ///         and a submit simulated against the latest block sees a `block.timestamp` up to one slot behind wall
    ///         time, so a just-fetched item would otherwise revert the same-slot submit. An item from the future is
    ///         treated as age 0 by the freshness checks, so the skew adds at most 30 s to an item's usable life.
    uint256 public constant MAX_FEED_CLOCK_SKEW = 30 seconds;

    /// @notice Lowest accepted `confidence` of a vol item. Every vol item in the recorded fetches carries 0.95e18;
    ///         spot, forward and rate items carry 1e18 and must carry exactly that (as the HYPE spot feed requires).
    ///         Derive signs the field but its mark does not use it, so a lower value means Derive flagged the item as
    ///         doubtful: the submit is refused rather than priced from it.
    uint256 public constant MIN_VOL_CONFIDENCE = 0.95e18;

    uint256 private constant _FULL_CONFIDENCE = 1e18;

    /// @dev A strike is 8-decimal USD; prices are 1e18.
    uint256 private constant _STRIKE_TO_WAD = 1e10;

    /// @dev Settlement price = (currentSpotAggregate − settlementStartAggregate) / 1800 (a 30-minute TWAP; checked
    ///      against Derive's published settlement of ETH-20261116: 1819.511710943306, all digits). 1800 s is also the
    ///      settlement window in which a live option is refused (see {IDeriveOptionPricer-InSettlementWindow}).
    uint256 private constant _SETTLEMENT_SAMPLES = 1800;

    /// @dev Expiry occupies bits 0-31 of an option's `subId`; strike bits 32-94; bit 95 marks a call.
    uint256 private constant _EXPIRY_MASK = 0xffffffff;
    uint256 private constant _STRIKE_MASK = (1 << 63) - 1;
    uint256 private constant _CALL_BIT = 95;

    uint256 private constant _NONE = type(uint256).max;

    uint256 private constant _DERIVE_CHAIN_ID = 957;
    bytes32 private constant _DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant _FEED_TYPEHASH = keccak256("FeedData(bytes data,uint256 deadline,uint64 timestamp)");
    bytes32 private constant _VERSION_HASH = keccak256("1");
    bytes32 private constant _SPOT_NAME = keccak256("LyraSpotFeed");
    bytes32 private constant _FORWARD_NAME = keccak256("LyraForwardFeed");
    bytes32 private constant _RATE_NAME = keccak256("LyraRateFeed");
    bytes32 private constant _VOL_NAME = keccak256("LyraVolFeed");

    /// @notice Derive option asset id → its market (feed contracts). Set once in the constructor.
    mapping(address optionAsset => OptionMarket market) public marketOf;

    /// @notice Derive collateral asset id → the option asset whose spot feed prices it. Set once in the constructor.
    mapping(address collateralAsset => address optionAsset) public spotMarketOf;

    address[] private _optionAssets;

    /// @dev The feed signers, set once in the constructor.
    address[] private _signers;

    /// @dev The verified feed items of one call and which of them an option has used.
    struct FeedBook {
        Feeds feeds;
        bool[] spotUsed;
        bool[] forwardUsed;
        bool[] rateUsed;
        bool[] volUsed;
    }

    /// @param markets_ Option assets to value, with their Derive-chain feed contracts (1 to {MAX_MARKETS}).
    /// @param signers_ The feed signers (1 to {MAX_SIGNERS}, unique). Every feed item must carry one signature from
    ///                 each.
    /// @param collateralSpots_ Collateral assets to price at a market's spot feed (0 to {MAX_COLLATERAL_SPOTS}); each
    ///                         names a configured option market and is listed once.
    constructor(OptionMarket[] memory markets_, address[] memory signers_, CollateralSpot[] memory collateralSpots_) {
        uint256 s = signers_.length;
        if (s == 0 || s > MAX_SIGNERS) revert InvalidArguments();
        for (uint256 i; i < s; ++i) {
            address signer = signers_[i];
            if (signer == address(0)) revert InvalidArguments();
            for (uint256 j; j < i; ++j) {
                if (signers_[j] == signer) revert InvalidArguments();
            }
            _signers.push(signer);
        }

        uint256 m = markets_.length;
        if (m == 0 || m > MAX_MARKETS) revert InvalidArguments();
        // A feed item names its market only through its EIP-712 `verifyingContract`, so a feed contract shared by two
        // markets would let an item signed for one price the other: every feed address is unique.
        address[] memory feedsSeen = new address[](4 * m);
        uint256 nFeeds;
        for (uint256 i; i < m; ++i) {
            OptionMarket memory om = markets_[i];
            if (om.optionAsset == address(0) || marketOf[om.optionAsset].optionAsset != address(0)) {
                revert InvalidArguments();
            }
            address[4] memory feeds = [om.spotFeed, om.forwardFeed, om.rateFeed, om.volFeed];
            for (uint256 k; k < 4; ++k) {
                address feed = feeds[k];
                if (feed == address(0)) revert InvalidArguments();
                for (uint256 j; j < nFeeds; ++j) {
                    if (feedsSeen[j] == feed) revert InvalidArguments();
                }
                feedsSeen[nFeeds++] = feed;
            }
            marketOf[om.optionAsset] = om;
            _optionAssets.push(om.optionAsset);
        }

        uint256 c = collateralSpots_.length;
        if (c > MAX_COLLATERAL_SPOTS) revert InvalidArguments();
        for (uint256 i; i < c; ++i) {
            CollateralSpot memory cs = collateralSpots_[i];
            if (
                cs.collateralAsset == address(0) || marketOf[cs.optionAsset].optionAsset == address(0)
                    || spotMarketOf[cs.collateralAsset] != address(0)
            ) revert InvalidArguments();
            spotMarketOf[cs.collateralAsset] = cs.optionAsset;
        }
    }

    /// @notice The configured option asset ids, in constructor order.
    function optionAssets() external view returns (address[] memory) {
        return _optionAssets;
    }

    /// @notice The feed signers, in constructor order.
    function signers() external view returns (address[] memory) {
        return _signers;
    }

    /// @inheritdoc IDeriveOptionPricer
    function isSpotAsset(address collateralAsset) external view returns (bool) {
        return spotMarketOf[collateralAsset] != address(0);
    }

    /// @inheritdoc IDeriveOptionPricer
    function values(bytes calldata feeds, DeriveRecord.Option[] calldata options, address[] calldata spotAssets)
        external
        view
        returns (int256[] memory out, uint256[] memory spots)
    {
        FeedBook memory fb = _verifyFeeds(abi.decode(feeds, (Feeds)));
        out = new int256[](options.length);
        for (uint256 k; k < options.length; ++k) {
            DeriveRecord.Option calldata o = options[k];
            if (o.amount == 0) continue;
            if (marketOf[o.asset].optionAsset == address(0)) revert UnmappedOption(o.asset);
            bool isShort = o.amount < 0;
            uint256 price = _optionPrice18(o.asset, o.subId, isShort, fb);
            uint256 value =
                Math.mulDiv(SignedMath.abs(o.amount), price, 1e18, isShort ? Math.Rounding.Ceil : Math.Rounding.Floor);
            out[k] = isShort ? -SafeCast.toInt256(value) : SafeCast.toInt256(value);
        }
        spots = new uint256[](spotAssets.length);
        for (uint256 k; k < spotAssets.length; ++k) {
            address market = spotMarketOf[spotAssets[k]];
            if (market == address(0)) revert UnmappedSpotAsset(spotAssets[k]);
            (spots[k],) = _spotPrice(market, fb);
        }
        _requireAllUsed(fb);
    }

    /// @dev One option's value per unit, 1e18 USD; `isShort` is the held side, which sets the rate {_livePrice18} uses.
    function _optionPrice18(address asset, uint256 subId, bool isShort, FeedBook memory fb)
        private
        view
        returns (uint256)
    {
        uint256 expiry = subId & _EXPIRY_MASK;
        uint256 strike18 = ((subId >> 32) & _STRIKE_MASK) * _STRIKE_TO_WAD;
        bool isCall = (subId >> _CALL_BIT) & 1 == 1;

        uint256 fi = _forwardIndex(fb.feeds.forwards, asset, expiry);
        if (fi == _NONE) revert MissingFeed(asset, expiry);
        fb.forwardUsed[fi] = true;
        ForwardFeed memory fw = fb.feeds.forwards[fi];

        if (expiry <= block.timestamp) {
            if (fw.timestamp != expiry) revert SettlementNotPublished(asset, expiry);
            // An empty window (equal aggregates) would settle at 0 and read a long put at its full strike.
            if (fw.currentSpotAggregate <= fw.settlementStartAggregate) {
                revert SettlementWindowInverted(asset, expiry);
            }
            uint256 settle = (fw.currentSpotAggregate - fw.settlementStartAggregate) / _SETTLEMENT_SAMPLES;
            if (isCall) return settle > strike18 ? settle - strike18 : 0;
            return strike18 > settle ? strike18 - settle : 0;
        }

        // Lyra v2's forward blends the running settlement TWAP into its last 1800 s; spot + fwdDiff alone would
        // misprice the option there, so it is refused until it expires and settles.
        if (expiry - block.timestamp < _SETTLEMENT_SAMPLES) revert InSettlementWindow(asset, expiry);

        _requireFresh(fw.timestamp);
        return _livePrice18(asset, expiry, strike18, isCall, isShort, fw, fb);
    }

    /// @dev Black-76 value of a live option from its spot, forward, rate and vol items.
    function _livePrice18(
        address asset,
        uint256 expiry,
        uint256 strike18,
        bool isCall,
        bool isShort,
        ForwardFeed memory fw,
        FeedBook memory fb
    ) private view returns (uint256) {
        (uint256 spot, uint256 spotTs) = _spotPrice(asset, fb);

        uint256 ri = _rateIndex(fb.feeds.rates, asset, expiry);
        if (ri == _NONE) revert MissingFeed(asset, expiry);
        fb.rateUsed[ri] = true;
        RateFeed memory rt = fb.feeds.rates[ri];
        _requireFresh(rt.timestamp);
        // The rate enters Black-76 only through the discount e^{-rτ}, and a larger discount raises both call and put.
        // A short takes the signed rate, so a negative one raises its liability; a long takes it floored at 0, so it
        // never reads above the figure a mark that floors the rate would give (ADR 0031, Before acceptance 4).
        int256 rate = isShort ? rt.rate : SignedMath.max(rt.rate, 0);

        uint256 vi = _volIndex(fb.feeds.vols, asset, expiry);
        if (vi == _NONE) revert MissingFeed(asset, expiry);
        fb.volUsed[vi] = true;
        VolFeed memory vf = fb.feeds.vols[vi];
        _requireFresh(vf.timestamp);
        _requireCoherent(spotTs, fw.timestamp, rt.timestamp, vf.timestamp);

        DeriveOptionMath.Svi memory svi = DeriveOptionMath.Svi({
            a: vf.a, b: vf.b, rho: vf.rho, m: vf.m, sigma: vf.sigma, sviFwd: vf.sviFwd, refTau: vf.refTau
        });
        return DeriveOptionMath.optionPrice(
            svi, strike18, spot, fw.fwdDiff, rate, DeriveOptionMath.yearsTo(expiry, block.timestamp), isCall
        );
    }

    /// @dev The verified, fresh, non-zero spot of option market `asset`'s underlying (1e18 USD) and its item's
    ///      timestamp; marks the item used.
    function _spotPrice(address asset, FeedBook memory fb) private view returns (uint256, uint256) {
        uint256 si = _spotIndex(fb.feeds.spots, asset);
        if (si == _NONE) revert MissingSpot(asset);
        fb.spotUsed[si] = true;
        SpotFeed memory sp = fb.feeds.spots[si];
        _requireFresh(sp.timestamp);
        if (sp.price == 0) revert ZeroSpot(asset);
        return (sp.price, sp.timestamp);
    }

    /// @dev Verifies every item's signatures, deadline and timestamp, and returns the usage book.
    function _verifyFeeds(Feeds memory f) private view returns (FeedBook memory fb) {
        uint256 ns = f.spots.length;
        uint256 nf = f.forwards.length;
        uint256 nr = f.rates.length;
        uint256 nv = f.vols.length;
        if (ns > MAX_FEED_ITEMS) revert TooManyFeedItems(ns);
        if (nf > MAX_FEED_ITEMS) revert TooManyFeedItems(nf);
        if (nr > MAX_FEED_ITEMS) revert TooManyFeedItems(nr);
        if (nv > MAX_FEED_ITEMS) revert TooManyFeedItems(nv);

        for (uint256 i; i < ns; ++i) {
            SpotFeed memory it = f.spots[i];
            _requireConfidence(it.confidence, _FULL_CONFIDENCE);
            _verifySigned(
                _SPOT_NAME,
                _marketFor(it.optionAsset).spotFeed,
                abi.encode(it.price, it.confidence),
                it.deadline,
                it.timestamp,
                it.signatures
            );
        }
        for (uint256 i; i < nf; ++i) {
            ForwardFeed memory it = f.forwards[i];
            _requireConfidence(it.confidence, _FULL_CONFIDENCE);
            bytes memory data =
                abi.encode(it.expiry, it.settlementStartAggregate, it.currentSpotAggregate, it.fwdDiff, it.confidence);
            _verifySigned(
                _FORWARD_NAME, _marketFor(it.optionAsset).forwardFeed, data, it.deadline, it.timestamp, it.signatures
            );
        }
        for (uint256 i; i < nr; ++i) {
            RateFeed memory it = f.rates[i];
            _requireConfidence(it.confidence, _FULL_CONFIDENCE);
            _verifySigned(
                _RATE_NAME,
                _marketFor(it.optionAsset).rateFeed,
                abi.encode(it.expiry, it.rate, it.confidence),
                it.deadline,
                it.timestamp,
                it.signatures
            );
        }
        for (uint256 i; i < nv; ++i) {
            VolFeed memory it = f.vols[i];
            _requireConfidence(it.confidence, MIN_VOL_CONFIDENCE);
            bytes memory data =
                abi.encode(it.expiry, it.a, it.b, it.rho, it.m, it.sigma, it.sviFwd, it.refTau, it.confidence);
            _verifySigned(_VOL_NAME, _marketFor(it.optionAsset).volFeed, data, it.deadline, it.timestamp, it.signatures);
        }

        fb.feeds = f;
        fb.spotUsed = new bool[](ns);
        fb.forwardUsed = new bool[](nf);
        fb.rateUsed = new bool[](nr);
        fb.volUsed = new bool[](nv);
    }

    function _marketFor(address optionAsset) private view returns (OptionMarket memory m) {
        m = marketOf[optionAsset];
        if (m.optionAsset == address(0)) revert UnmappedFeed(optionAsset);
    }

    /// @dev Checks an item's deadline and timestamp, then that every signer signed its EIP-712 digest.
    function _verifySigned(
        bytes32 nameHash,
        address feed,
        bytes memory data,
        uint256 deadline,
        uint256 timestamp,
        bytes[] memory sigs
    ) private view {
        if (block.timestamp > deadline) revert FeedExpired(deadline);
        if (timestamp > block.timestamp + MAX_FEED_CLOCK_SKEW) revert FeedFromFuture(timestamp);
        bytes32 structHash = keccak256(abi.encode(_FEED_TYPEHASH, keccak256(data), deadline, timestamp));
        bytes32 domain = keccak256(abi.encode(_DOMAIN_TYPEHASH, nameHash, _VERSION_HASH, _DERIVE_CHAIN_ID, feed));
        bytes32 digest = MessageHashUtils.toTypedDataHash(domain, structHash);

        uint256 want = _signers.length;
        if (sigs.length != want) revert FeedSignatureCount(sigs.length, want);
        uint256 seen;
        for (uint256 i; i < want; ++i) {
            address who = ECDSA.recover(digest, sigs[i]);
            uint256 idx = _signerIndex(who);
            if (seen >> idx & 1 == 1) revert DuplicateSignature(who);
            seen |= 1 << idx;
        }
    }

    function _signerIndex(address who) private view returns (uint256) {
        for (uint256 i; i < _signers.length; ++i) {
            if (_signers[i] == who) return i;
        }
        revert UnknownSigner(who);
    }

    function _requireConfidence(uint256 confidence, uint256 min) private pure {
        if (confidence < min || confidence > _FULL_CONFIDENCE) revert BadConfidence(confidence);
    }

    /// @dev Freshness of a live-pricing item. An item up to {MAX_FEED_CLOCK_SKEW} ahead of `block.timestamp` (all
    ///      `_verifySigned` lets through) counts as age 0.
    function _requireFresh(uint256 timestamp) private view {
        if (timestamp < block.timestamp && block.timestamp - timestamp > MAX_FEED_AGE) revert FeedStale(timestamp);
    }

    /// @dev The four items of one live option lie within {MAX_FEED_SPREAD} of each other.
    function _requireCoherent(uint256 a, uint256 b, uint256 c, uint256 d) private pure {
        uint256 lo = Math.min(Math.min(a, b), Math.min(c, d));
        uint256 hi = Math.max(Math.max(a, b), Math.max(c, d));
        if (hi - lo > MAX_FEED_SPREAD) revert FeedsNotCoherent(lo, hi);
    }

    function _spotIndex(SpotFeed[] memory items, address asset) private pure returns (uint256) {
        for (uint256 i; i < items.length; ++i) {
            if (items[i].optionAsset == asset) return i;
        }
        return _NONE;
    }

    function _forwardIndex(ForwardFeed[] memory items, address asset, uint256 expiry) private pure returns (uint256) {
        for (uint256 i; i < items.length; ++i) {
            if (items[i].optionAsset == asset && items[i].expiry == expiry) return i;
        }
        return _NONE;
    }

    function _rateIndex(RateFeed[] memory items, address asset, uint256 expiry) private pure returns (uint256) {
        for (uint256 i; i < items.length; ++i) {
            if (items[i].optionAsset == asset && items[i].expiry == expiry) return i;
        }
        return _NONE;
    }

    function _volIndex(VolFeed[] memory items, address asset, uint256 expiry) private pure returns (uint256) {
        for (uint256 i; i < items.length; ++i) {
            if (items[i].optionAsset == asset && items[i].expiry == expiry) return i;
        }
        return _NONE;
    }

    /// @dev Every verified feed item must have priced an option: no unused (padding or stale-substitute) items.
    function _requireAllUsed(FeedBook memory fb) private pure {
        for (uint256 i; i < fb.spotUsed.length; ++i) {
            if (!fb.spotUsed[i]) revert UnusedFeed(fb.feeds.spots[i].optionAsset);
        }
        for (uint256 i; i < fb.forwardUsed.length; ++i) {
            if (!fb.forwardUsed[i]) revert UnusedFeed(fb.feeds.forwards[i].optionAsset);
        }
        for (uint256 i; i < fb.rateUsed.length; ++i) {
            if (!fb.rateUsed[i]) revert UnusedFeed(fb.feeds.rates[i].optionAsset);
        }
        for (uint256 i; i < fb.volUsed.length; ++i) {
            if (!fb.volUsed[i]) revert UnusedFeed(fb.feeds.vols[i].optionAsset);
        }
    }
}
