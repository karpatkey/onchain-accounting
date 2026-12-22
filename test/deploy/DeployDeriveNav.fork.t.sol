// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {DeriveBlobBuilder} from "test/balances/AttestedBalanceAdapters/derive/DeriveBlobBuilder.sol";
import {aa} from "test/helpers/AdapterArray.sol";

/// @title DeployDeriveNavForkTest
/// @notice Rehearsal check for `script/deploy/12_DeployDeriveNav.s.sol`, run against a LOCAL fork (anvil) on which the
///         script has already deployed the contracts: the contracts the script put at the pinned addresses, not
///         freshly built ones, value a real Derive record (options priced through the new pricer from Derive's signed
///         items) and move the real NAV Calculator's figure.
/// @dev Driven by funds/derive `harness/bin/nav-redeploy.ts rehearsed`, which starts the fork at the block of a
///      fixture written by `script/test/derive-celestia-proof.py --block N`, runs the wrapper, and sets
///      `DERIVE_NAV_FORK_RPC` and `DERIVE_NAV_FIXTURE`. Without them every test skips, so CI and a plain `forge test`
///      run nothing here. The registration is done by `vm.prank` as the timelock and the council Safe would do it; it
///      is a model of that path on a fork, not a transaction of theirs.
contract DeployDeriveNavForkTest is Test {
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant COUNCIL = 0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2;
    address internal constant DEFAULT_ADAPTER = 0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6;
    /// @dev The EOA Richard made on the kpk-ops client of the prod portal for this role (Slack #oiv, 2026-12-21).
    address internal constant SUBMITTER = 0xE98140311B3D7BCC717986C9e335aF968d95A963;

    INAVCalculator internal nav = INAVCalculator(NAV);

    function _deployed(string memory name) internal view returns (address a) {
        string memory cfg = vm.readFile(
            string.concat(vm.projectRoot(), "/script/config/contracts-deployment-config/derive-nav/1.json")
        );
        a = vm.parseJsonAddress(cfg, string.concat(".expected.", name));
        assertGt(a.code.length, 0, string.concat(name, " has no code on the fork"));
    }

    function _fork() internal returns (bool) {
        string memory rpc = vm.envOr("DERIVE_NAV_FORK_RPC", string(""));
        if (bytes(rpc).length == 0 || bytes(vm.envOr("DERIVE_NAV_FIXTURE", string(""))).length == 0) return false;
        vm.createSelectFork(rpc);
        return true;
    }

    function _step(string memory k, string memory v) internal {
        emit log_named_string(string.concat("NAVRUN|", k), v);
    }

    /// @dev The charter's path: a deploy alone changes no figure and grants no right; the timelock registers the adapter
    ///      and the council grants `SUBMITTER_ROLE`; the submitter files the proof of a real Derive batch; the figure of
    ///      the account's Portfolio Safe moves by the attested amounts at the calculator's own prices.
    function test_deployedContractsValueARealRecordAndMoveTheFigure() public {
        if (!_fork()) {
            vm.skip(true);
            return;
        }
        string memory json = vm.readFile(vm.envString("DERIVE_NAV_FIXTURE"));
        DeriveCelestiaAttestedBalanceAdapter adapter =
            DeriveCelestiaAttestedBalanceAdapter(_deployed("DeriveCelestiaAttestedBalanceAdapter"));
        address account = vm.parseJsonAddress(json, ".account");
        // the wrapper has mined the deployments on the fork since the fixture's block
        assertGe(block.number, vm.parseJsonUint(json, ".forkBlock"), "the fork is before the fixture's block");
        assertEq(
            adapter.VAPP().celestiaLastCommitment(),
            vm.parseJsonBytes32(json, ".commitment"),
            "the fork is not at the fixture's batch"
        );
        // A fixture with signed feeds is valued at the time they were fetched (the pricer takes them for 5 minutes, VAPP's
        // newest batch must be at most 30 minutes old); a collateral-only one is read at the fork's own block time.
        if (vm.keyExistsJson(json, ".valuationTime")) vm.warp(vm.parseJsonUint(json, ".valuationTime"));

        bytes memory data = _payload(json);
        address[] memory both = new address[](2);
        both[0] = DEFAULT_ADAPTER;
        both[1] = address(adapter);
        address[] memory dflt = new address[](1);
        dflt[0] = DEFAULT_ADAPTER;
        int256 base = nav.getAccountNavForAdapters(account, address(0), dflt).value;

        // A deploy alone grants no right and changes no figure.
        bytes32 role = adapter.SUBMITTER_ROLE();
        assertFalse(adapter.hasRole(role, SUBMITTER), "the submitter holds the role before the grant");
        vm.expectRevert();
        vm.prank(SUBMITTER);
        adapter.submit(account, data);

        // The two steps that are not the deployer's: the timelock registers, the council grants.
        vm.prank(TIMELOCK);
        nav.addBalanceAdapters(aa(address(adapter)));
        vm.prank(COUNCIL);
        adapter.grantRole(role, SUBMITTER);
        assertTrue(adapter.hasRole(role, SUBMITTER));
        assertFalse(adapter.hasRole(role, address(this)), "an arbitrary address holds the role");

        assertEq(
            nav.getAccountNavForAdapters(account, address(0), both).value, base, "registered but empty moves nothing"
        );
        uint256 g = gasleft();
        vm.prank(SUBMITTER);
        adapter.submit(account, data);
        _step("submit-gas", vm.toString(g - gasleft()));

        // Every attested leg equals the proof script's reference; the figure moves by the legs whose token the
        // calculator prices, at its own price. A leg whose token the calculator has not registered is skipped by it
        // (the HYPE OFT today) and is reported, not counted.
        uint256 expectedDelta;
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".expected[", vm.toString(n), "].token"))) ++n;
        assertGt(n, 0, "the fixture expects no leg");
        for (uint256 i; i < n; ++i) {
            string memory k = string.concat(".expected[", vm.toString(i), "]");
            address token = vm.parseJsonAddress(json, string.concat(k, ".token"));
            uint256 want = vm.parseJsonUint(json, string.concat(k, ".amount"));
            (uint256 have, bool isDebt) = adapter.getAdapterBalanceForAsset(account, token);
            assertApproxEqAbs(have, want, 1, "attested amount differs from the proof script's reference");
            assertFalse(isDebt);
            _step(string.concat("leg-", vm.toString(i), "-token"), vm.toString(token));
            _step(string.concat("leg-", vm.toString(i), "-amount"), vm.toString(have));
            if (nav.isAssetRegistered(token)) {
                (int256 price, uint8 pdec,,) = IPrices(NAV).latestPrice(token);
                uint8 tdec = _decimals(token);
                uint256 usd8 = have * uint256(price) / (10 ** tdec);
                if (pdec != 8) usd8 = usd8 * 1e8 / (10 ** pdec);
                expectedDelta += usd8;
                _step(string.concat("leg-", vm.toString(i), "-counted-usd8"), vm.toString(usd8));
            } else {
                _step(
                    string.concat("leg-", vm.toString(i), "-counted-usd8"), "not registered on the calculator: skipped"
                );
            }
        }
        int256 delta = nav.getAccountNavForAdapters(account, address(0), both).value - base;
        assertApproxEqAbs(
            uint256(delta), expectedDelta, n, "the figure moved by something other than the attested legs"
        );
        if (expectedDelta > 0) assertGt(delta, 0, "the figure did not move");
        _step("nav-delta-usd8", vm.toString(delta));
        _step("nav-base-usd8", vm.toString(base));

        // And the pricer is the deployed one, with the configured signers.
        assertEq(address(adapter.PRICER()), _deployed("DeriveOptionPricer"));
    }

    function _decimals(address token) internal view returns (uint8) {
        (bool ok, bytes memory out) = token.staticcall(abi.encodeWithSignature("decimals()"));
        require(ok && out.length >= 32, "token decimals unreadable");
        return abi.decode(out, (uint8));
    }

    // ------------------------------------------------------------------------------------------------ the payload

    function _payload(string memory json) internal view returns (bytes memory) {
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps = _proofs(json);
        IDeriveOptionPricer.Feeds memory fd =
            vm.keyExistsJson(json, ".feeds.spots") ? _loadFeeds(json, ".feeds") : DeriveBlobBuilder.noFeeds();
        return abi.encode(_shareFrom(json, ".firstShare"), ps, abi.encode(fd));
    }

    function _proofs(string memory json)
        internal
        view
        returns (DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps)
    {
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".proofs[", vm.toString(n), "].subaccountId"))) ++n;
        ps = new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](n);
        for (uint256 j; j < n; ++j) {
            string memory b = string.concat(".proofs[", vm.toString(j), "]");
            ps[j].subaccountId = vm.parseJsonUint(json, string.concat(b, ".subaccountId"));
            ps[j].recordOffset = vm.parseJsonUint(json, string.concat(b, ".recordOffset"));
            ps[j].usePrevious = vm.parseJsonBool(json, string.concat(b, ".usePrevious"));
            ps[j].prevOffset = vm.parseJsonUint(json, string.concat(b, ".prevOffset"));
            uint256 m;
            while (vm.keyExistsJson(json, string.concat(b, ".shares[", vm.toString(m), "].index"))) ++m;
            ps[j].shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](m);
            for (uint256 i; i < m; ++i) {
                ps[j].shares[i] = _shareFrom(json, string.concat(b, ".shares[", vm.toString(i), "]"));
            }
        }
    }

    function _shareFrom(string memory json, string memory k)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory s)
    {
        s.index = vm.parseJsonUint(json, string.concat(k, ".index"));
        s.share = vm.parseJsonBytes(json, string.concat(k, ".share"));
        s.nmtSiblings = vm.parseJsonBytesArray(json, string.concat(k, ".nmtSiblings"));
        s.rfcSiblings = vm.parseJsonBytes32Array(json, string.concat(k, ".rfcSiblings"));
    }

    /// @dev The signed feeds at `base`: its spots, and per expiry its forward, plus a rate and a vol when the expiry is
    ///      live (has `rate`). Each feed's option asset comes from its `currency` through the fixture's `.optionAssets`.
    function _loadFeeds(string memory feeds, string memory base)
        internal
        view
        returns (IDeriveOptionPricer.Feeds memory fd)
    {
        uint256 ns;
        while (vm.keyExistsJson(feeds, string.concat(base, ".spots[", vm.toString(ns), "].price"))) ++ns;
        uint256 ne;
        uint256 nl;
        for (; vm.keyExistsJson(feeds, string.concat(base, ".expiries[", vm.toString(ne), "].currency")); ++ne) {
            if (vm.keyExistsJson(feeds, string.concat(base, ".expiries[", vm.toString(ne), "].rate"))) ++nl;
        }

        fd = DeriveBlobBuilder.noFeeds();
        fd.spots = new IDeriveOptionPricer.SpotFeed[](ns);
        for (uint256 i; i < ns; ++i) {
            string memory p = string.concat(base, ".spots[", vm.toString(i), "]");
            fd.spots[i] = _spotOf(feeds, p, _assetOf(feeds, p));
        }
        fd.forwards = new IDeriveOptionPricer.ForwardFeed[](ne);
        fd.rates = new IDeriveOptionPricer.RateFeed[](nl);
        fd.vols = new IDeriveOptionPricer.VolFeed[](nl);
        uint256 l;
        for (uint256 i; i < ne; ++i) {
            string memory e = string.concat(base, ".expiries[", vm.toString(i), "]");
            address asset = _assetOf(feeds, e);
            fd.forwards[i] = _fwdOf(feeds, string.concat(e, ".forward"), asset);
            if (!vm.keyExistsJson(feeds, string.concat(e, ".rate"))) continue;
            fd.rates[l] = _rateOf(feeds, string.concat(e, ".rate"), asset);
            fd.vols[l++] = _volOf(feeds, string.concat(e, ".vol"), asset);
        }
    }

    function _assetOf(string memory feeds, string memory p) internal view returns (address) {
        string memory sym = vm.parseJsonString(feeds, string.concat(p, ".currency"));
        return vm.parseJsonAddress(feeds, string.concat(".optionAssets.", sym));
    }

    function _spotOf(string memory feeds, string memory p, address asset)
        internal
        view
        returns (IDeriveOptionPricer.SpotFeed memory f)
    {
        f.optionAsset = asset;
        f.price = vm.parseJsonUint(feeds, string.concat(p, ".price"));
        f.confidence = vm.parseJsonUint(feeds, string.concat(p, ".confidence"));
        f.deadline = vm.parseJsonUint(feeds, string.concat(p, ".deadline"));
        f.timestamp = vm.parseJsonUint(feeds, string.concat(p, ".timestamp"));
        f.signatures = vm.parseJsonBytesArray(feeds, string.concat(p, ".signatures"));
    }

    function _fwdOf(string memory feeds, string memory p, address asset)
        internal
        view
        returns (IDeriveOptionPricer.ForwardFeed memory f)
    {
        f.optionAsset = asset;
        f.expiry = vm.parseJsonUint(feeds, string.concat(p, ".expiry"));
        f.settlementStartAggregate = vm.parseJsonUint(feeds, string.concat(p, ".start"));
        f.currentSpotAggregate = vm.parseJsonUint(feeds, string.concat(p, ".latest"));
        f.fwdDiff = vm.parseJsonInt(feeds, string.concat(p, ".fwdDiff"));
        f.confidence = vm.parseJsonUint(feeds, string.concat(p, ".confidence"));
        f.deadline = vm.parseJsonUint(feeds, string.concat(p, ".deadline"));
        f.timestamp = vm.parseJsonUint(feeds, string.concat(p, ".timestamp"));
        f.signatures = vm.parseJsonBytesArray(feeds, string.concat(p, ".signatures"));
    }

    function _rateOf(string memory feeds, string memory p, address asset)
        internal
        view
        returns (IDeriveOptionPricer.RateFeed memory f)
    {
        f.optionAsset = asset;
        f.expiry = vm.parseJsonUint(feeds, string.concat(p, ".expiry"));
        f.rate = vm.parseJsonInt(feeds, string.concat(p, ".rate"));
        f.confidence = vm.parseJsonUint(feeds, string.concat(p, ".confidence"));
        f.deadline = vm.parseJsonUint(feeds, string.concat(p, ".deadline"));
        f.timestamp = vm.parseJsonUint(feeds, string.concat(p, ".timestamp"));
        f.signatures = vm.parseJsonBytesArray(feeds, string.concat(p, ".signatures"));
    }

    function _volOf(string memory feeds, string memory p, address asset)
        internal
        view
        returns (IDeriveOptionPricer.VolFeed memory f)
    {
        f.optionAsset = asset;
        f.expiry = vm.parseJsonUint(feeds, string.concat(p, ".expiry"));
        f.a = vm.parseJsonInt(feeds, string.concat(p, ".a"));
        f.b = vm.parseJsonUint(feeds, string.concat(p, ".b"));
        f.rho = vm.parseJsonInt(feeds, string.concat(p, ".rho"));
        f.m = vm.parseJsonInt(feeds, string.concat(p, ".m"));
        f.sigma = vm.parseJsonUint(feeds, string.concat(p, ".sigma"));
        f.sviFwd = vm.parseJsonUint(feeds, string.concat(p, ".sviFwd"));
        f.refTau = vm.parseJsonUint(feeds, string.concat(p, ".refTau"));
        f.confidence = vm.parseJsonUint(feeds, string.concat(p, ".confidence"));
        f.deadline = vm.parseJsonUint(feeds, string.concat(p, ".deadline"));
        f.timestamp = vm.parseJsonUint(feeds, string.concat(p, ".timestamp"));
        f.signatures = vm.parseJsonBytesArray(feeds, string.concat(p, ".signatures"));
    }
}
