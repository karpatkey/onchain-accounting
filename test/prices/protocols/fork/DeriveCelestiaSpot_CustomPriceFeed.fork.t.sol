// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {etchDeriveRecordReader} from "test/balances/AttestedBalanceAdapters/derive/DeriveLibs.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter,
    IDeriveVerifiableApp
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {DeriveCelestiaSpot_CustomPriceFeed as Feed} from "src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol";
import {DeriveForkFixture} from "test/balances/AttestedBalanceAdapters/derive/DeriveForkFixture.sol";
import {DeriveSpotFixture as F} from "test/prices/protocols/derive/DeriveSpotFixture.sol";
import {aa} from "test/helpers/AdapterArray.sol";

/// @title DeriveCelestiaSpotFeedFork
/// @notice The place the 2 Dec 2026 fork run stopped, passed: on the REAL deployed Ethereum NAV Calculator (no etched
///         code) at the block of the Derive batch that carried the real record of subaccount 123861, the HYPE OFT is
///         registered on `DeriveCelestiaSpot_CustomPriceFeed` as the timelock would register it, the feed is updated
///         with the real price proof from the same batch, and the Portfolio Safe's value moves by the record's HYPE
///         units times that price. Nothing between Derive's bytes and the figure is a stand-in: VAPP, the Celestia
///         commitment, both proofs, the adapter, the feed, the calculator and its ETH/USD feed are the real ones.
/// @dev Fixtures: `hype_split_123861_run.json` (the record; `derive-celestia-proof.py --subaccount 123861 --block
///      26528462`) and `spot_hype_26528462.json` (the price; `derive-celestia-price-proof.py --block 26528462`).
///      Prints one `NAVRUN|<n>|<status>` line per step. Needs `ALCHEMY_API_KEY` (read at run time, never stored).
contract DeriveCelestiaSpotFeedFork is TestEnvConfigurator {
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant VAPP = 0xd330145C17fB6EF2a21ACf1275Ce683A305F58BB;
    address internal constant PORTFOLIO_SAFE = 0x8C79753AAD88183f5747C91684d6C0CBfCB27476;
    address internal constant DERIVE_HYPE = 0x2dd469DB6ee0dBF0277F0f3021fd8a6486A751ce;
    address internal constant HYPE_OFT = 0x0762365e088Fb8D285b295d782BB7b23690713e2;
    address internal constant COUNCIL = 0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2;
    address internal constant DEFAULT_ADAPTER = 0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6;

    /// @dev Registered at the feed's own HEARTBEAT: the calculator's freshness gate is `age < heartbeat`, ADR 0025
    ///      registers at exactly the provider's declared value, and the feed reports stale from the same age.
    uint256 internal constant REGISTER_HEARTBEAT = 3600;

    INAVCalculator internal nav = INAVCalculator(NAV);
    string internal record;
    string internal spot;
    address internal keeper = makeAddr("settlement-guard");
    address internal anyone = makeAddr("anyone");

    function _step(uint256 n, string memory status, string memory detail) internal {
        emit log_named_string(string.concat("NAVRUN|", vm.toString(n), "|", status), detail);
    }

    function setUp() public {
        record = F.load("hype_split_123861_run.json");
        spot = F.load("spot_hype_26528462.json");
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), vm.parseJsonUint(record, ".forkBlock"));
        etchDeriveRecordReader(vm);
    }

    function _valueOver(address[] memory adapters) internal view returns (INAVCalculator.PartialNAV memory) {
        return nav.getAccountNavForAdapters(PORTFOLIO_SAFE, address(0), adapters);
    }

    function _usd(int256 v8) internal pure returns (string memory) {
        uint256 a = v8 < 0 ? uint256(-v8) : uint256(v8);
        uint256 cents = a / 1e6; // 8 decimals -> cents, floored
        return string.concat(
            v8 < 0 ? "-" : "", vm.toString(cents / 100), ".", cents % 100 < 10 ? "0" : "", vm.toString(cents % 100)
        );
    }

    function test_liveCalculatorValuesRealRecordAtProvenPrice() public {
        F.Batch memory batch = F.batch(spot);
        assertEq(
            vm.parseJsonUint(record, ".forkBlock"), vm.parseJsonUint(spot, ".batch.ethBlock"), "one batch, one block"
        );
        assertEq(
            IDeriveVerifiableApp(VAPP).celestiaLastCommitment(),
            batch.commitment,
            "the price proof is of VAPP's newest batch"
        );
        assertEq(
            IDeriveVerifiableApp(VAPP).celestiaLastCommitment(),
            vm.parseJsonBytes32(record, ".commitment"),
            "and so is the record's"
        );
        address[] memory dflt = new address[](1);
        dflt[0] = DEFAULT_ADAPTER;
        _step(
            0,
            "info",
            string.concat(
                "Ethereum block ",
                vm.toString(block.number),
                " time ",
                vm.toString(block.timestamp),
                "; batch maxOp ",
                vm.toString(IDeriveVerifiableApp(VAPP).lastOpTimestamp()),
                "; calculator before (default adapter): USD ",
                _usd(_valueOver(dflt).value)
            )
        );

        // 1. the Derive adapter, pinned to the live VAPP program, registered as the timelock would; the council feeds the keeper the role.
        DeriveCelestiaAttestedBalanceAdapter adapter;
        {
            address[] memory ids = new address[](1);
            address[] memory toks = new address[](1);
            (ids[0], toks[0]) = (DERIVE_HYPE, HYPE_OFT);
            adapter = new DeriveCelestiaAttestedBalanceAdapter(
                VAPP,
                NAV,
                COUNCIL,
                IDeriveVerifiableApp(VAPP).programVKey(),
                IDeriveVerifiableApp(VAPP).verifier(),
                ids,
                toks,
                address(0),
                address(0)
            );
        }
        vm.prank(TIMELOCK);
        nav.addBalanceAdapters(aa(address(adapter)));
        bytes32 role = adapter.SUBMITTER_ROLE();
        vm.prank(COUNCIL);
        adapter.grantRole(role, keeper);
        _step(
            1,
            "done",
            string.concat(
                "adapter ", vm.toString(address(adapter)), " registered by the timelock, SUBMITTER_ROLE to the keeper"
            )
        );

        // 2. the keeper posts the real record of 123861 from the newest batch.
        vm.prank(keeper);
        adapter.submit(PORTFOLIO_SAFE, DeriveForkFixture.payload(record));
        (uint256 hype,) = adapter.getAdapterBalanceForAsset(PORTFOLIO_SAFE, HYPE_OFT);
        assertEq(hype, vm.parseJsonUint(record, ".expected[0].amount"), "attested HYPE units");
        assertGt(hype, 0, "the record holds HYPE");
        address[] memory both = new address[](2);
        both[0] = DEFAULT_ADAPTER;
        both[1] = address(adapter);
        INAVCalculator.PartialNAV memory before = _valueOver(both);
        _step(
            2,
            "done",
            string.concat(
                "record posted: attested HYPE (wei) ",
                vm.toString(hype),
                "; calculator over default + Derive adapter: USD ",
                _usd(before.value),
                ", HYPE leg invisible (asset not registered)"
            )
        );

        // 3. the price source: deployed with the live VAPP's pins, updated by anyone with the real proof of the same batch.
        Feed feed = new Feed(
            VAPP,
            IDeriveVerifiableApp(VAPP).programVKey(),
            IDeriveVerifiableApp(VAPP).verifier(),
            HYPE_OFT,
            bytes16("HYPE")
        );
        uint256 g = gasleft();
        vm.prank(anyone);
        feed.update(F.firstShare(spot), F.priceProof(spot, ".price"));
        g -= gasleft();
        (uint256 price8, uint256 t1,) = feed.latest();
        assertEq(price8, batch.price18 / 1e10, "stored price is the proven price, floored to 8 decimals");
        assertEq(t1, batch.timestamp);
        _step(
            3,
            "done",
            string.concat(
                "feed ",
                vm.toString(address(feed)),
                " updated, gas ",
                vm.toString(g),
                "; HYPE/USD(8) ",
                vm.toString(price8),
                " (USD ",
                _usd(int256(price8)),
                ") item time ",
                vm.toString(t1),
                ", ",
                vm.toString(block.timestamp - t1),
                " s before the block"
            )
        );

        // 4. the timelock registers the HYPE OFT on the feed.
        vm.prank(TIMELOCK);
        nav.registerAsset(HYPE_OFT, address(feed), IPrices.PriceType.Custom, REGISTER_HEARTBEAT);
        _step(
            4,
            "done",
            string.concat(
                "registerAsset(HYPE OFT, feed, Custom, ", vm.toString(REGISTER_HEARTBEAT), ") as the timelock"
            )
        );

        // 5. the calculator now values the leg at HYPE units x the proven price.
        INAVCalculator.PartialNAV memory afterNav = _valueOver(both);
        int256 delta = afterNav.value - before.value;
        uint256 expected = hype * price8 / 1 ether;
        assertGt(delta, 0, "the HYPE leg is no longer invisible");
        assertApproxEqAbs(
            uint256(delta), expected, 1, "Safe value moves by HYPE units x price, to the calculator's rounding"
        );
        assertEq(afterNav.stalePriceAssets.length, before.stalePriceAssets.length, "the proven price is not stale");
        _step(
            5,
            "done",
            string.concat(
                "calculator over default + Derive adapter: USD ",
                _usd(afterNav.value),
                "; HYPE leg USD(8) ",
                vm.toString(delta),
                " = USD ",
                _usd(delta),
                "; expected ",
                vm.toString(expected),
                " = ",
                vm.toString(hype),
                " wei x ",
                vm.toString(price8),
                " / 1e18"
            )
        );

        // 6. the calculator's own read of the asset, and the age rule: fresh at the block, stale (price kept) an hour after the item.
        (int256 p, uint8 dec, bool stale,) = IPrices(NAV).latestPrice(HYPE_OFT);
        assertEq(uint256(p), price8);
        assertEq(dec, 8);
        assertFalse(stale);
        vm.warp(t1 + REGISTER_HEARTBEAT);
        (p,, stale,) = IPrices(NAV).latestPrice(HYPE_OFT);
        assertTrue(stale, "an hour after the item the calculator flags it stale");
        assertEq(uint256(p), price8, "and keeps the price (ADR 0029)");
        _step(
            6,
            "done",
            string.concat(
                "latestPrice(HYPE OFT) = ",
                vm.toString(price8),
                ", 8 decimals, fresh; an hour after the item: stale, price kept"
            )
        );
    }

    /// @notice No stand-in anywhere in the path: the source files the run uses name no mock.
    function test_noMockInThePath() public view {
        string memory needle = string.concat("Mo", "ck_");
        string[3] memory files = [
            "src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol",
            "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol",
            "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol"
        ];
        for (uint256 i; i < files.length; ++i) {
            string memory src = vm.readFile(string.concat(vm.projectRoot(), "/", files[i]));
            assertFalse(_contains(bytes(src), bytes(needle)), files[i]);
        }
    }

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i + needle.length <= hay.length; ++i) {
            uint256 j;
            while (j < needle.length && hay[i + j] == needle[j]) ++j;
            if (j == needle.length) return true;
        }
        return false;
    }
}
