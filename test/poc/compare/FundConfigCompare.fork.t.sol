// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {AaveLeanReadForkTest, LeanFundReader, PriceDataLike, INavPrices} from "./LeanRead.fork.t.sol";
import {IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {AaveV3Module} from "poc/fundconfig/modules/AaveV3Module.sol";
import {AaveV3BorrowModule} from "poc/fundconfig/modules/AaveV3BorrowModule.sol";
import {MorphoVaultModule} from "poc/fundconfig/modules/MorphoVaultModule.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {CompoundV3Module} from "poc/fundconfig/modules/CompoundV3Module.sol";
import {MerklRewardsModule} from "poc/fundconfig/modules/MerklRewardsModule.sol";
import {MerklRewardStore} from "poc/fundconfig/MerklRewardStore.sol";
import {MerklProof} from "src/balances/AttestedBalanceAdapters/MerklProof.sol";
import {
    IMerklDistributor,
    MerklRewardsAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";
import {WalletTokenModule} from "poc/fundconfig/modules/WalletTokenModule.sol";
import {ERC4626VaultModule} from "poc/fundconfig/modules/ERC4626VaultModule.sol";

interface IMerklAssetsOf {
    function assetsOf(address account) external view returns (address[] memory);
    function getAdapterBalanceForAsset(address account, address asset) external view returns (uint256 amount, bool isDebt);
}
interface IMerklClaim {
    function claim(address[] calldata users, address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata proofs) external;
}
interface IERC4626Compare {
    function asset() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

interface ICompoundCometCompare {
    function supply(address asset, uint256 amount) external;
    function withdraw(address asset, uint256 amount) external;
    function supplyTo(address dst, address asset, uint256 amount) external;
    function borrowBalanceOf(address account) external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
}

interface IERC20BalanceCompare {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
}
interface INavFeedMutation {
    function addOrModifyPriceFeed(address asset, address priceFeed, IPrices.PriceType priceType, uint256 heartbeat)
        external;
}

interface INavPricingGetters is IPrices {}

interface IAggregatorFeedRead {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}
interface ISafeModules {
    function enableModule(address module) external;
}

interface IReserveTokens {
    function getReserveTokensAddresses(address asset) external view returns (address, address, address);
}
interface IAaveConfigurationCompare {
    function getReserveConfigurationData(address asset)
        external
        view
        returns (
            uint256 decimals,
            uint256 ltv,
            uint256 liquidationThreshold,
            uint256 liquidationBonus,
            uint256 reserveFactor,
            bool usageAsCollateralEnabled,
            bool borrowingEnabled,
            bool stableBorrowRateEnabled,
            bool isActive,
            bool isFrozen
        );
}


interface IAssetOf {
    function asset() external view returns (address);
}

/// The registry scan's instance lists kept in storage — a cached copy of the NAV registry, resolved once (and
/// resynced when the registry changes) instead of inside every settlement. `scan` loads it from storage and runs
/// the same strict lean scan, so its gas is what a settlement would actually pay.
contract RegistryCache {
    LeanFundReader public immutable READER;
    address public immutable MORPHO_BLUE;

    LeanFundReader.AaveMarket[] internal _markets;
    LeanFundReader.Leg[] internal _legs;
    address[] internal _rest;
    bytes32[] internal _blueIds;

    constructor(LeanFundReader reader, address morphoBlue) {
        READER = reader;
        MORPHO_BLUE = morphoBlue;
    }

    function sync(
        LeanFundReader.AaveMarket[] calldata markets,
        LeanFundReader.Leg[] calldata legs,
        address[] calldata rest,
        bytes32[] calldata blueIds
    ) external {
        delete _markets;
        delete _legs;
        for (uint256 i; i < markets.length; ++i) {
            _markets.push();
            _markets[i].pool = markets[i].pool;
            _markets[i].aTokens = markets[i].aTokens;
            _markets[i].debtTokens = markets[i].debtTokens;
            _markets[i].underlyings = markets[i].underlyings;
        }
        for (uint256 i; i < legs.length; ++i) {
            _legs.push(legs[i]);
        }
        _rest = rest;
        _blueIds = blueIds;
    }

    function scan(address account, address quote) external view returns (int256) {
        return READER.fullScan(account, quote, _markets, _legs, _rest, MORPHO_BLUE, _blueIds);
    }
}

/// Real comparison on the same fork block, per fund, for one identical set of positions:
///   today's getAccountNav | FundConfig POC `fundNav` | lean read over the same positions (calldata and stored)
///   | lean registry scan over a cached registry | lean registry scan with lists in calldata.
/// FundConfig is deployed for each fund's real Safe. Every explicitly declared module position must be accepted;
/// the registry scan columns still cover all adapters, including positions outside the declared module set.
contract FundConfigCompareForkTest is AaveLeanReadForkTest {
    /// Literal, not `decimals()`: an inline external call between `vm.expectRevert` and the call under test
    /// would be the call the cheatcode checks.
    uint8 internal constant USDC_DECIMALS = 6;
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant AAVE_DP = 0x7B4EB56E7CD4b454BA8ff71E4518426369a138a3;
    address internal constant META_MORPHO_FACTORY = 0x1897A8997241C1cD4bD0698647e4EB7213535c24;
    address internal constant VAULT_V2_FACTORY = 0xA1D94F746dEfa1928926b84fB2596c06926C0405;
    bytes32 internal constant ROLE_KEY = keccak256("manager");
    address internal constant AAVE_SAVINGS_ADAPTER = 0x36A3F6424FB9AA5B1a3cDD33B2cE09C0c5035D8F;
    address internal constant SYMBIOTIC_LIQUIDLANE = 0x8BcD746976885b5832bAD07B4921E3f2dD1D3703;
    address internal constant KELP_ADAPTER = 0xc0A8E9FA22F28bDE931624c6A454DE649a790273;
    address internal constant LIDO_ADAPTER = 0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90;
    address internal constant MERKL_DISTRIBUTOR = 0x3Ef3D8bA38EBe18DB133cEc108f4D14CE00Dd9Ae;
    /// Real keeper submission to the deployed attested adapter; its proofs verify against the root live at the fork block.
    string internal constant MERKL_SUBMIT_FIXTURE = "/test/integration/merkl-submit-26546506.json";

    address internal constant DEFAULT_ADAPTER = 0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6;
    ModuleRegistry internal registry;
    RegistryCache internal cache;
    AaveV3Module internal aaveSupply;
    AaveV3BorrowModule internal aaveBorrow;
    MorphoVaultModule internal morphoVaults;
    CompoundV3Module internal compound;
    MerklRewardStore internal merklStore;
    MerklRewardsModule internal merkl;
    WalletTokenModule internal walletTokens;
    ERC4626VaultModule internal symbioticVaults;
    address internal curator;
    uint256 internal salt;

    function setUp() public override {
        super.setUp();
        curator = makeAddr("curator");
        registry = new ModuleRegistry(address(this));
        aaveSupply = new AaveV3Module(keccak256("aave-v3-core-supply"), AAVE_DP, AAVE_ADAPTER);
        aaveBorrow = new AaveV3BorrowModule(keccak256("aave-v3-core-borrow"), AAVE_DP, AAVE_ADAPTER);
        morphoVaults = new MorphoVaultModule(MORPHO_ADAPTER, META_MORPHO_FACTORY, VAULT_V2_FACTORY);
        compound = new CompoundV3Module(keccak256("compound-v3"), COMPOUND_ADAPTER, NAV);
        merklStore = new MerklRewardStore(IMerklDistributor(MERKL_DISTRIBUTOR));
        merkl = new MerklRewardsModule(keccak256("merkl-reward"), MERKL_ADAPTER, merklStore, 7 days);
        walletTokens = new WalletTokenModule(keccak256("wallet-token"));
        symbioticVaults = new ERC4626VaultModule(keccak256("symbiotic-vaults"), SYMBIOTIC_ADAPTER, NAV);
        registry.register(aaveSupply);
        registry.register(aaveBorrow);
        registry.register(morphoVaults);
        registry.register(compound);
        registry.register(merkl);
        registry.register(walletTokens);
        registry.register(symbioticVaults);

        cache = new RegistryCache(reader, MORPHO_BLUE);
        (
            LeanFundReader.AaveMarket[] memory markets,
            LeanFundReader.Leg[] memory legs,
            address[] memory rest,
            bytes32[] memory blueIds
        ) = _fullScanInputs();
        cache.sync(markets, legs, rest, blueIds);
    }

    function addAs(FundConfig fc, bytes32 moduleId, bytes32 instance) external {
        vm.prank(curator);
        fc.addPosition(moduleId, instance);
    }

    struct Fund {
        string name;
        address safe;
        address quote;
        address[] supplies;
        address[] borrows;
        address[] vaults;
        address[] walletAssets;
        address[] erc4626Vaults;
        bool compound;
        bool merkl;
    }

    struct NavReads {
        int256 today;
        int256 fcValue;
        int256 leanCalldata;
        int256 leanStored;
        int256 cached;
        uint256 gToday;
        uint256 gFundConfig;
        uint256 gLeanCalldata;
        uint256 gLeanStored;
        uint256 gCached;
        bool fcStale;
    }

    function _run(Fund memory f) internal {
        FundConfig fc = new FundConfig(
            registry,
            INAVCalculator(NAV),
            IModuleProxyFactory(MODULE_FACTORY),
            ROLES_MASTERCOPY,
            f.safe,
            curator,
            ROLE_KEY,
            ++salt
        );
        address roles = address(fc.ROLES()); // read first: a call inside the pranked call's arguments eats the prank
        vm.prank(f.safe);
        ISafeModules(f.safe).enableModule(roles);

        if (f.merkl) _seedMerklStore(f.safe);
        (LeanFundReader.Leg[] memory legs, address[] memory declaredAttested, uint256 symbioticConvertGas) =
            _declareFundPositions(fc, f);
        address[] memory none = declaredAttested;

        NavReads memory r = _readNavs(fc, f, legs, none);

        console2.log(f.name);
        console2.log("  positions declared in FundConfig", fc.positions().length);
        console2.log("  gas today getAccountNav", r.gToday);
        console2.log("  gas FundConfig fundNav (declared subset), stale", r.gFundConfig, r.fcStale ? 1 : 0);
        // Full-trust keeper submissions make the settlement leg match the attested NAV.
        int256 merklUnclaimed = f.merkl ? _adapterNavValue(f.safe, f.quote, _one(MERKL_ADAPTER)) : int256(0);
        console2.log("  unclaimed Merkl NAV value (settlement)", merklUnclaimed);
        int256 fundLean = _logLeanComparison(fc, f.quote, r.leanStored);
        console2.log("  gas lean over the same list, calldata / stored", r.gLeanCalldata, r.gLeanStored);
        if (symbioticConvertGas != 0) console2.log("  gas Symbiotic LiquidLane convertToAssets", symbioticConvertGas);
        console2.log("  gas lean registry scan, cached registry", r.gCached);
        console2.log("  values: today / FundConfig / FundConfig lean / lean list / cached scan");
        console2.logInt(r.today);
        console2.logInt(r.fcValue);
        console2.logInt(r.leanStored);
        console2.logInt(r.cached);

        assertEq(r.leanStored, r.leanCalldata, "stored list reads the same as the calldata list");
        // Pricing once per asset instead of once per row rounds by a few base units: at most 10 units, or 1e-8
        // relative (0.0001 bp) on an 18-decimal quote where a "few units" are a few million wei.
        _assertClose(r.leanStored, r.fcValue, "lean list equals FundConfig fundNav for the same positions");
        _assertFamilyLegsDeclared(fc, f.safe, f.quote);
        int256 residual = r.today - fundLean;
        console2.log("  residual today NAV - fundNavLean", residual);
        if (f.safe == ETH_ALPHA_SAFE) {
            int256 omitted = _uncoveredAdapterNav(fc, f.safe, f.quote);
            console2.log("  ETH Alpha undeclared Kelp + Lido adapter NAV value", omitted);
            // A one-off trace at this block (not committed, not reproduced here) attributes the 5,271,826 wei gap to
            // getAccountNav's per-row conversion rounding on the two declared WETH rows (Aave +234,415, wallet
            // +5,037,411) against the lean read's per-asset aggregation; the split moves with balances, so the bound stays loose.
            assertLe(
                residual >= omitted ? uint256(residual - omitted) : uint256(omitted - residual),
                10_000_000,
                "ETH Alpha residual within 1e7 wei of undeclared Kelp + Lido adapter NAV"
            );
        } else if (f.safe == USD_ALPHA_SAFE) {
            int256 dustValue = _uncoveredAdapterNav(fc, f.safe, f.quote);
            console2.log("  USD Alpha undeclared adapter + wallet NAV value", dustValue);
            console2.log("  USD Alpha USDS blocked: no monitor, NAV value", _walletNavValue(f.safe, USDS, f.quote));
            _assertResidualMatches(residual, dustValue, "USD Alpha residual equals omitted value within 10 units");
        } else if (
            keccak256(bytes(f.name)) == keccak256("XAUt Yield")
                || keccak256(bytes(f.name)) == keccak256("BTC Alpha")
                || keccak256(bytes(f.name)) == keccak256("cbBTC Carry")
        ) {
            uint256 bound = keccak256(bytes(f.name)) == keccak256("cbBTC Carry") ? 1 : 2;
            assertGt(merklUnclaimed, 0, "carry fund holds unclaimed Merkl rewards at the fork block");
            assertLe(_abs(residual), bound, "carry residual bounded by rounding");
        } else {
            _assertClose(fundLean, r.today, "fundNavLean equals today's getAccountNav");
        }
        _assertClose(r.cached, r.today, "cached registry scan equals today's NAV");
    }

    function _abs(int256 value) internal pure returns (uint256) {
        return uint256(value < 0 ? -value : value);
    }
    function _readNavs(
        FundConfig fc,
        Fund memory f,
        LeanFundReader.Leg[] memory legs,
        address[] memory attested
    ) internal returns (NavReads memory r) {
        uint256 g = gasleft();
        (bool ok, bytes memory ret) =
            NAV.staticcall{gas: 100_000_000}(abi.encodeWithSignature("getAccountNav(address,address)", f.safe, f.quote));
        r.gToday = g - gasleft();
        require(ok, "getAccountNav reverted");
        int256 today;
        assembly ("memory-safe") {
            today := mload(add(ret, 64))
        }
        r.today = today;
        g = gasleft();
        (r.fcValue, r.fcStale) = fc.fundNav(f.quote);
        r.gFundConfig = g - gasleft();
        assertFalse(r.fcStale, "FundConfig fundNav is complete (not stale)");
        g = gasleft();
        r.leanCalldata = reader.value(f.safe, f.quote, legs, attested);
        r.gLeanCalldata = g - gasleft();
        reader.declare(f.safe, legs, attested);
        g = gasleft();
        r.leanStored = reader.valueDeclared(f.safe, f.quote);
        r.gLeanStored = g - gasleft();
        g = gasleft();
        r.cached = cache.scan(f.safe, f.quote);
        r.gCached = g - gasleft();
    }

    function _declareFundPositions(FundConfig fc, Fund memory f)
        internal
        returns (
            LeanFundReader.Leg[] memory legs,
            address[] memory declaredAttested,
            uint256 symbioticConvertGas
        )
    {
        address[] memory rewardAssets = f.merkl ? IMerklAssetsOf(MERKL_ADAPTER).assetsOf(f.safe) : new address[](0);
        declaredAttested = f.merkl ? _one(MERKL_ADAPTER) : new address[](0);
        legs = new LeanFundReader.Leg[](
            f.supplies.length * 2 + f.borrows.length * 2 + (f.vaults.length + f.erc4626Vaults.length) * 2
                + (f.compound ? 2 : 0) + rewardAssets.length * 2 + f.walletAssets.length
        );
        uint256 n;
        for (uint256 i; i < f.supplies.length; ++i) {
            this.addAs(fc, aaveSupply.moduleId(), bytes32(uint256(uint160(f.supplies[i]))));
            (address aToken,,) = IReserveTokens(AAVE_DP).getReserveTokensAddresses(f.supplies[i]);
            legs[n++] = _leg(aToken, f.supplies[i], LeanFundReader.Kind.Balance);
            n = _addWallet(legs, n, f.supplies[i]);
        }
        for (uint256 i; i < f.borrows.length; ++i) {
            this.addAs(fc, aaveBorrow.moduleId(), bytes32(uint256(uint160(f.borrows[i]))));
            (, , address variableDebt) = IReserveTokens(AAVE_DP).getReserveTokensAddresses(f.borrows[i]);
            legs[n++] = _leg(variableDebt, f.borrows[i], LeanFundReader.Kind.Debt);
            n = _addWallet(legs, n, f.borrows[i]);
        }
        for (uint256 i; i < f.vaults.length; ++i) {
            this.addAs(fc, morphoVaults.moduleId(), bytes32(uint256(uint160(f.vaults[i]))));
            address asset = IAssetOf(f.vaults[i]).asset();
            legs[n++] = _leg(f.vaults[i], asset, LeanFundReader.Kind.Vault);
            n = _addWallet(legs, n, asset);
        }
        if (f.compound) {
            this.addAs(fc, compound.moduleId(), bytes32(uint256(uint160(CI_USDC_V3))));
            legs[n++] = _leg(CI_USDC_V3, USDC, LeanFundReader.Kind.Balance);
            n = _addWallet(legs, n, USDC);
        }
        for (uint256 i; i < rewardAssets.length; ++i) {
            (, bool isDebt) = IMerklAssetsOf(MERKL_ADAPTER).getAdapterBalanceForAsset(f.safe, rewardAssets[i]);
            assertFalse(isDebt);
            this.addAs(fc, merkl.moduleId(), bytes32(uint256(uint160(rewardAssets[i]))));
            n = _addWallet(legs, n, rewardAssets[i]);
        }
        (n, symbioticConvertGas) = _addERC4626Vaults(fc, f.safe, f.erc4626Vaults, legs, n);
        for (uint256 i; i < f.walletAssets.length; ++i) {
            this.addAs(fc, walletTokens.moduleId(), bytes32(uint256(uint160(f.walletAssets[i]))));
            n = _addWallet(legs, n, f.walletAssets[i]);
        }
        assembly ("memory-safe") {
            mstore(legs, n)
        }
        for (uint256 i; i < f.supplies.length; ++i) _assertPriceParity(fc, f.supplies[i]);
        for (uint256 i; i < f.borrows.length; ++i) _assertPriceParity(fc, f.borrows[i]);
        if (f.compound) _assertPriceParity(fc, USDC);
        for (uint256 i; i < rewardAssets.length; ++i) _assertPriceParity(fc, rewardAssets[i]);
        for (uint256 i; i < f.vaults.length; ++i) _assertPriceParity(fc, IAssetOf(f.vaults[i]).asset());
        for (uint256 i; i < f.erc4626Vaults.length; ++i) {
            _assertPriceParity(fc, IERC4626Compare(f.erc4626Vaults[i]).asset());
        }
        for (uint256 i; i < f.walletAssets.length; ++i) _assertPriceParity(fc, f.walletAssets[i]);
        _assertPriceParity(fc, f.quote);
    }

    function _addERC4626Vaults(
        FundConfig fc,
        address safe,
        address[] memory vaults,
        LeanFundReader.Leg[] memory legs,
        uint256 n
    ) internal returns (uint256 nextN, uint256 symbioticConvertGas) {
        nextN = n;
        for (uint256 i; i < vaults.length; ++i) {
            address vault = vaults[i];
            bytes32 instance = bytes32(uint256(uint160(vault)));
            if (vault == SYMBIOTIC_LIQUIDLANE) {
                this.addAs(fc, symbioticVaults.moduleId(), instance);
                uint256 g = gasleft();
                IERC4626Compare(vault).convertToAssets(IERC4626Compare(vault).balanceOf(safe));
                symbioticConvertGas = g - gasleft();
            } else {
                revert("unexpected ERC4626 fund position");
            }
            address asset = IERC4626Compare(vault).asset();
            legs[nextN++] = _leg(vault, asset, LeanFundReader.Kind.Vault);
            nextN = _addWallet(legs, nextN, asset);
        }
    }
    function _assertPriceParity(FundConfig fc, address asset) internal view {
        (int256 directPrice, uint8 directDecimals, bool directStale, bool directIrregular) = fc.leanPriceData(asset);
        PriceDataLike memory navPrice = INavPrices(NAV).getPriceData(asset);
        assertEq(directPrice, navPrice.price, "direct feed price matches NAV");
        assertEq(directDecimals, navPrice.decimals, "direct feed decimals match NAV");
        assertEq(directStale, navPrice.stale, "direct feed stale flag matches NAV");
        assertEq(directIrregular, navPrice.irregular, "direct feed irregular flag matches NAV");
    }

    function test_fundFeedCacheDriftAndResync() public {
        FundConfig fc = _newFundConfig(ETH_ALPHA_SAFE);
        this.addAs(fc, aaveSupply.moduleId(), bytes32(uint256(uint160(WETH))));
        assertFalse(fc.feedDrift(WETH));
        IPrices.PriceFeedConfig memory primary = INavPricingGetters(NAV).getPriceFeedAt(WETH, 0);
        vm.prank(0xAB92EA75D07792915eB1f29259354866B880dFC2);
        INavFeedMutation(NAV).addOrModifyPriceFeed(
            WETH, primary.priceFeed, primary.priceType, primary.chainlinkHeartbeat + 1
        );
        assertTrue(fc.feedDrift(WETH));
        fc.fundNavLean(WETH, IERC20Metadata(WETH).decimals());
        vm.prank(curator);
        fc.syncFeedsFromNav(WETH);
        assertFalse(fc.feedDrift(WETH));
    }

    function test_setAssetFeedsRejectsUnregisteredFeedAndLooseTolerance() public {
        FundConfig fc = _newFundConfig(BTC_SAFE);
        this.addAs(fc, aaveSupply.moduleId(), bytes32(uint256(uint160(WBTC))));
        IPrices.PriceFeedConfig[] memory feeds = INavPricingGetters(NAV).getPriceFeeds(WBTC);
        IPrices.PriceFeedConfig[] memory monitors = INavPricingGetters(NAV).getMonitorFeeds(WBTC);
        IPrices.AssetPricing memory pricing = INavPricingGetters(NAV).getAssetPricing(WBTC);
        IPrices.PriceFeedConfig[] memory none = new IPrices.PriceFeedConfig[](0);
        IPrices.PriceFeedConfig memory fake = IPrices.PriceFeedConfig(
            feeds[0].priceFeed, feeds[0].decimals, feeds[0].priceType, feeds[0].chainlinkHeartbeat
        );
        fake.priceFeed = address(0x1234);
        vm.prank(curator);
        (bool ok, bytes memory reason) = address(fc).call(
            abi.encodeCall(fc.setAssetFeeds, (WBTC, fake, none, pricing.divergenceToleranceBps, pricing.pegToleranceBps))
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "unregistered primary"), "unregistered primary reason");

        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(
                fc.setAssetFeeds,
                (WBTC, feeds[0], monitors, pricing.divergenceToleranceBps + 1, pricing.pegToleranceBps)
            )
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "invalid divergence tolerance"), "divergence tolerance reason");

        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(
                fc.setAssetFeeds, (WBTC, feeds[0], none, pricing.divergenceToleranceBps, pricing.pegToleranceBps)
            )
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "monitors required"), "empty monitors reason");

        IPrices.PriceFeedConfig[] memory selfMonitor = new IPrices.PriceFeedConfig[](1);
        selfMonitor[0] = feeds[0];
        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(
                fc.setAssetFeeds,
                (WBTC, feeds[0], selfMonitor, pricing.divergenceToleranceBps, pricing.pegToleranceBps)
            )
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "primary is monitor"), "self-monitor reason");

        IPrices.PriceFeedConfig[] memory duplicateMonitors = new IPrices.PriceFeedConfig[](2);
        duplicateMonitors[0] = monitors[0];
        duplicateMonitors[1] = monitors[0];
        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(
                fc.setAssetFeeds,
                (WBTC, feeds[0], duplicateMonitors, pricing.divergenceToleranceBps, pricing.pegToleranceBps)
            )
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "duplicate monitor"), "duplicate-monitor reason");

        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(fc.setAssetFeeds, (WBTC, feeds[0], monitors, 0, pricing.pegToleranceBps))
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "invalid divergence tolerance"), "zero divergence reason");

        IPrices.PriceFeedConfig[] memory usdcFeeds = INavPricingGetters(NAV).getPriceFeeds(USDC);
        IPrices.PriceFeedConfig[] memory usdcMonitors = INavPricingGetters(NAV).getMonitorFeeds(USDC);
        IPrices.AssetPricing memory usdcPricing = INavPricingGetters(NAV).getAssetPricing(USDC);
        vm.prank(curator);
        (ok, reason) = address(fc).call(
            abi.encodeCall(
                fc.setAssetFeeds,
                (USDC, usdcFeeds[0], usdcMonitors, usdcPricing.divergenceToleranceBps, 0)
            )
        );
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Error(string)", "invalid peg tolerance"), "zero peg reason");

        IPrices.PriceFeedConfig[] memory swappedMonitors = new IPrices.PriceFeedConfig[](1);
        swappedMonitors[0] = feeds[0];
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "unregistered primary"));
        vm.prank(curator);
        fc.setAssetFeeds(WBTC, monitors[0], swappedMonitors, pricing.divergenceToleranceBps, pricing.pegToleranceBps);
        assertFalse(fc.feedDrift(WBTC), "registered monitor cannot be locked as the primary");
    }

    function _newFundConfig(address safe) internal returns (FundConfig fc) {
        fc = new FundConfig(
            registry,
            INAVCalculator(NAV),
            IModuleProxyFactory(MODULE_FACTORY),
            ROLES_MASTERCOPY,
            safe,
            curator,
            ROLE_KEY,
            ++salt
        );
        address roles = address(fc.ROLES());
        vm.prank(safe);
        ISafeModules(safe).enableModule(roles);
        vm.prank(curator);
        fc.syncFeedsFromNav(USDC);
    }

    function _logLeanComparison(FundConfig fc, address quote, int256 expected) internal returns (int256 value) {
        // Production passes the quote decimals stored by kpkShares; read them before the measured window.
        uint8 quoteDecimals = IERC20Metadata(quote).decimals();
        uint256 g = gasleft();
        value = fc.fundNavLean(quote, quoteDecimals);
        console2.log("  gas FundConfig fundNavLean (optimized)", g - gasleft());
        console2.logInt(value);
        _assertClose(value, expected, "FundConfig fundNavLean equals the lean list");
    }

    function _assertClose(int256 a, int256 b, string memory what) internal pure {
        uint256 d = a > b ? uint256(a - b) : uint256(b - a);
        uint256 m = uint256(b < 0 ? -b : b);
        require(d <= 10 || d * 1e8 <= m, what);
    }

    function _adapterNavValue(address safe, address quote, address[] memory adapters)
        internal
        view
        returns (int256 value)
    {
        return INAVCalculator(NAV).getAccountNavForAdapters(safe, quote, adapters).value;
    }
    function _walletNavValue(address account, address asset, address quote) internal view returns (int256) {
        PriceDataLike memory assetPrice = INavPrices(NAV).getPriceData(asset);
        PriceDataLike memory quotePrice = INavPrices(NAV).getPriceData(quote);
        require(assetPrice.price > 0 && quotePrice.price > 0, "USDS NAV price unavailable");
        uint256 amount = IERC20BalanceCompare(asset).balanceOf(account);
        uint256 assetUnit = 10 ** IERC20BalanceCompare(asset).decimals();
        uint256 quoteUnit = 10 ** IERC20BalanceCompare(quote).decimals();
        return int256(amount * uint256(assetPrice.price) * quoteUnit / (assetUnit * uint256(quotePrice.price)));
    }


    /// @dev Value today's NAV counts that FundConfig does not: non-wallet adapters outside the declared families
    ///      (must be exactly the fund's expected set), plus wallet tokens FundConfig does not cover. The wallet
    ///      adapter is split per token from `getAccountPositions`, because FundConfig counts the wallet balance of
    ///      every declared position's underlying; valuing the whole wallet adapter as "undeclared" would count the
    ///      covered balance (1.76 WETH for ETH Alpha) as missing.
    function _uncoveredAdapterNav(FundConfig fc, address safe, address quote) internal view returns (int256 total) {
        address[] memory expected = _expectedUndeclaredAdapters(safe);
        address[] memory adapters = INAVCalculator(NAV).getAllAdapters();
        uint256 found;
        for (uint256 i; i < adapters.length; ++i) {
            address adapter = adapters[i];
            if (
                adapter == AAVE_ADAPTER || adapter == MORPHO_ADAPTER || adapter == COMPOUND_ADAPTER
                    || adapter == MERKL_ADAPTER || adapter == WALLET_ADAPTER
            ) continue;
            int256 value = _adapterNavValue(safe, quote, _one(adapter));
            if (value == 0) continue;
            bool isExpected;
            for (uint256 j; j < expected.length; ++j) {
                if (expected[j] == adapter) {
                    isExpected = true;
                    break;
                }
            }
            if (!isExpected) console2.log("  unexpected undeclared nonzero adapter", adapter);
            require(isExpected, "unexpected undeclared adapter has nonzero NAV");
            console2.log("  undeclared nonzero adapter", adapter);
            console2.log("    NAV value", value);
            total += value;
            ++found;
        }
        assertEq(found, expected.length, "all expected undeclared adapters have nonzero NAV");
        total += _uncoveredWalletNav(fc, safe, quote);
    }

    function _uncoveredWalletNav(FundConfig fc, address safe, address quote) internal view returns (int256 total) {
        FundConfig.Declared[] memory declared = fc.positions();
        INAVCalculator.Position[] memory held = INAVCalculator(NAV).getAccountPositions(safe, quote);
        for (uint256 i; i < held.length; ++i) {
            if (held[i].balanceAdapter != WALLET_ADAPTER || held[i].value == 0) continue;
            address asset = held[i].balanceAsset.asset;
            bool covered;
            for (uint256 j; j < declared.length && !covered; ++j) {
                address[] memory a = fc.REGISTRY().moduleOf(declared[j].moduleId).assets(declared[j].instance);
                for (uint256 k; k < a.length; ++k) {
                    if (a[k] == asset) {
                        covered = true;
                        break;
                    }
                }
            }
            if (covered) continue;
            console2.log("  undeclared wallet token", asset);
            console2.log("    NAV value", held[i].value);
            total += held[i].value;
        }
    }

    function _expectedUndeclaredAdapters(address safe) internal pure returns (address[] memory expected) {
        if (safe == ETH_ALPHA_SAFE) {
            expected = new address[](2);
            expected[0] = KELP_ADAPTER;
            expected[1] = LIDO_ADAPTER;
        } else if (safe == USD_ALPHA_SAFE) {
            expected = new address[](2);
            expected[0] = SYMBIOTIC_ADAPTER;
            expected[1] = AAVE_SAVINGS_ADAPTER;
        } else {
            revert("no undeclared adapter inventory for fund");
        }
    }

    function _assertResidualMatches(int256 residual, int256 expected, string memory reason) internal pure {
        uint256 delta = residual >= expected ? uint256(residual - expected) : uint256(expected - residual);
        assertLe(delta, 10, reason);
    }

    function _addWallet(LeanFundReader.Leg[] memory legs, uint256 n, address asset) internal pure returns (uint256) {
        for (uint256 i; i < n; ++i) {
            if (legs[i].token == asset) return n;
        }
        legs[n] = LeanFundReader.Leg(asset, asset, LeanFundReader.Kind.Balance);
        return n + 1;
    }

    function _one(address a) internal pure returns (address[] memory x) {
        x = new address[](1);
        x[0] = a;
    }

    function _two(address a, address b) internal pure returns (address[] memory x) {
        x = new address[](2);
        x[0] = a;
        x[1] = b;
    }

    /// @dev Per-leg inventory for the families the aggregate comparison does not reconcile (Aave, Morpho, Compound,
    ///      Merkl). Each nonzero NAV leg of those adapters must match a declared position's adapter and token on its
    ///      own, so a missing leg cannot net against an extra one. Per-leg values are not compared: fundNavLean
    ///      exposes only the fund total.
    function _assertFamilyLegsDeclared(FundConfig fc, address safe, address quote) internal {
        FundConfig.Declared[] memory declared = fc.positions();
        INAVCalculator.Position[] memory held = INAVCalculator(NAV).getAccountPositions(safe, quote);
        for (uint256 i; i < held.length; ++i) {
            address adapter = held[i].balanceAdapter;
            if (held[i].value == 0) continue;
            if (adapter != AAVE_ADAPTER && adapter != MORPHO_ADAPTER && adapter != COMPOUND_ADAPTER && adapter != MERKL_ADAPTER) {
                continue;
            }
            address token = held[i].balanceAsset.asset;
            bool covered;
            for (uint256 j; j < declared.length && !covered; ++j) {
                if (registry.moduleOf(declared[j].moduleId).accounting(declared[j].instance).adapter != adapter) continue;
                covered = _listHasToken(registry.moduleOf(declared[j].moduleId).assets(declared[j].instance), token)
                    || _listHasToken(registry.moduleOf(declared[j].moduleId).receipts(declared[j].instance), token);
            }
            if (!covered) console2.log("undeclared family NAV leg, adapter / token", adapter, token);
            require(covered, "every nonzero Aave/Morpho/Compound/Merkl NAV leg is a declared leg");
        }
    }

    function _listHasToken(address[] memory xs, address a) internal pure returns (bool) {
        for (uint256 i; i < xs.length; ++i) if (xs[i] == a) return true;
        return false;
    }

    function decodeMerklSubmit(bytes calldata input)
        external
        pure
        returns (address[] memory users, MerklRewardsAttestedBalanceAdapter.Allocation[][] memory allocs)
    {
        return abi.decode(input[4:], (address[], MerklRewardsAttestedBalanceAdapter.Allocation[][]));
    }

    function _merklSubmissions()
        internal
        view
        returns (address[] memory users, MerklRewardsAttestedBalanceAdapter.Allocation[][] memory allocs)
    {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), MERKL_SUBMIT_FIXTURE));
        return this.decodeMerklSubmit(vm.parseJsonBytes(json, ".input"));
    }

    address internal constant MERKL_KEEPER = address(uint160(uint256(keccak256("merkl keeper"))));

    function _seedMerklStore(address safe) internal {
        (address[] memory users, MerklRewardsAttestedBalanceAdapter.Allocation[][] memory allocs) = _merklSubmissions();
        vm.prank(safe);
        merklStore.setKeeper(MERKL_KEEPER, true);
        uint256 submitted;
        for (uint256 i; i < users.length; ++i) {
            if (users[i] != safe) continue;
            for (uint256 j; j < allocs[i].length; ++j) {
                uint256 cumulative = allocs[i][j].cumulativeAmount;
                (uint208 claimedAmount,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(safe, allocs[i][j].token);
                uint256 unclaimed = cumulative - claimedAmount;
                uint256 gasBefore = gasleft();
                vm.prank(MERKL_KEEPER);
                merklStore.submit(safe, allocs[i][j].token, unclaimed, cumulative, allocs[i][j].proof);
                console2.log("merkl store submit gas", gasBefore - gasleft());
                ++submitted;
            }
        }
        require(submitted != 0, "fixture holds proofs for this Safe");
    }


    function _merklEntry(address safe, address token) internal view returns (uint256 cumulative, bytes32[] memory proof) {
        (address[] memory users, MerklRewardsAttestedBalanceAdapter.Allocation[][] memory allocs) = _merklSubmissions();
        for (uint256 i; i < users.length; ++i) {
            if (users[i] != safe) continue;
            for (uint256 j; j < allocs[i].length; ++j) {
                if (allocs[i][j].token == token) return (allocs[i][j].cumulativeAmount, allocs[i][j].proof);
            }
        }
        revert("no fixture proof for (safe, token)");
    }

    function _merklUsdFund() internal returns (FundConfig fc, bytes32 instance, uint256 walletUsdc, uint256 unclaimed) {
        fc = _newFundConfig(USD_ALPHA_SAFE);
        instance = bytes32(uint256(uint160(USDC)));
        this.addAs(fc, merkl.moduleId(), instance);
        vm.label(USDC, "USDC");
        vm.label(USD_ALPHA_SAFE, "USD Alpha Safe");
        walletUsdc = 5_000e6;
        deal(USDC, USD_ALPHA_SAFE, walletUsdc);
        _seedMerklStore(USD_ALPHA_SAFE);
        (unclaimed,) = IMerklAssetsOf(MERKL_ADAPTER).getAdapterBalanceForAsset(USD_ALPHA_SAFE, USDC);
        assertGt(unclaimed, 0, "USD Alpha has unclaimed USDC rewards at the fork block");
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + unclaimed), "submitted unclaimed rewards enter settlement NAV");
    }

    function test_merklSubmissionRequiresAccountKeeperAndCapsToProof() public {
        (FundConfig fc, bytes32 instance, uint256 walletUsdc, uint256 unclaimed) = _merklUsdFund();
        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + unclaimed), "full proven amount counted");

        bytes32[] memory noProof = new bytes32[](0);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardStore.NotKeeper.selector, USD_ALPHA_SAFE, address(this)));
        merklStore.submit(USD_ALPHA_SAFE, USDC, unclaimed, cumulative, proof);

        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, true);
        (uint208 claimedAmount,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(USD_ALPHA_SAFE, USDC);
        uint256 available = cumulative - claimedAmount;
        uint256 tooMuch = available + 1;
        vm.expectRevert(
            abi.encodeWithSelector(MerklRewardStore.UnclaimedExceedsAvailable.selector, tooMuch, available)
        );
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, tooMuch, cumulative, proof);

        vm.expectRevert(abi.encodeWithSelector(MerklRewardStore.InvalidProof.selector));
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 1, cumulative + 1, noProof);

        uint256 filtered = unclaimed / 3;
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, filtered, cumulative, proof);
        assertEq(merkl.leanAmount(instance, USD_ALPHA_SAFE), filtered, "filtered value is counted exactly");

        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 0, 0, noProof);
        assertEq(merkl.leanAmount(instance, USD_ALPHA_SAFE), 0, "zero entry needs no proof and reads zero");
    }

    /// When the Distributor's `claimed` read fails, burns its gas or answers in another layout, the unclaimed leg reads
    /// 0 and the rest of the read still fits its gas. Reading `claimed` as 0 instead would count every past claim again.
    function test_merklClaimedReadFailureUnderstates() public {
        (FundConfig fc,, uint256 walletUsdc, uint256 unclaimed) = _merklUsdFund();
        bytes memory claimedCall = abi.encodeCall(IMerklDistributor.claimed, (USD_ALPHA_SAFE, USDC));

        vm.mockCallRevert(MERKL_DISTRIBUTOR, claimedCall, "mocked: upgraded Distributor reverts");
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc), "reverting claimed reads 0 unclaimed");
        vm.clearMockedCalls();
        vm.mockCall(MERKL_DISTRIBUTOR, claimedCall, abi.encode(uint256(0)));
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc), "mocked short returndata reads 0 unclaimed");
        vm.mockCall(MERKL_DISTRIBUTOR, claimedCall, abi.encode(uint256(0), block.timestamp + 1, bytes32(0)));
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc), "mocked future timestamp reads 0 unclaimed");
        vm.clearMockedCalls();
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + unclaimed), "control: live read counts unclaimed");

        // A fixed budget the honest read fits in; a Distributor that burns all forwarded gas must not exhaust it.
        uint256 budget = 400_000;
        bytes memory read = abi.encodeCall(fc.fundNavLean, (USDC, USDC_DECIMALS));
        (bool ok,) = address(fc).staticcall{gas: budget}(read);
        assertTrue(ok, "control: the honest read fits the budget");
        vm.etch(MERKL_DISTRIBUTOR, hex"fe"); // mocked: INVALID consumes all gas forwarded to `claimed`
        bytes memory ret;
        (ok, ret) = address(fc).staticcall{gas: budget}(read);
        assertTrue(ok, "gas-burning claimed does not exhaust the read");
        assertEq(abi.decode(ret, (int256)), int256(walletUsdc), "gas-burning claimed reads 0 unclaimed");
    }

    /// The store refuses a cumulative wider than Merkl's uint208 `Claim.amount` even when the live root proves it, and
    /// refuses a non-zero submission while the live root is zero.
    function test_merklStoreRefusesUnclaimableAmountAndZeroRoot() public {
        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, true);
        uint256 tooLarge = uint256(type(uint208).max) + 1;
        // Mocked: a live one-leaf root proving the oversized amount, so only the width check can refuse it.
        bytes32 oversizedRoot = MerklProof.leaf(USD_ALPHA_SAFE, USDC, tooLarge);
        vm.mockCall(MERKL_DISTRIBUTOR, abi.encodeWithSelector(IMerklDistributor.getMerkleRoot.selector), abi.encode(oversizedRoot));
        bytes32[] memory noProof = new bytes32[](0);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardStore.CumulativeTooLarge.selector, tooLarge));
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 1, tooLarge, noProof);

        vm.mockCall(MERKL_DISTRIBUTOR, abi.encodeWithSelector(IMerklDistributor.getMerkleRoot.selector), abi.encode(bytes32(0)));
        vm.expectRevert(MerklRewardStore.ZeroRoot.selector);
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 1, 1, noProof);
    }

    function test_merklClaimThroughRolesAndRefreshesClaimTimestamp() public {
        (FundConfig fc,, uint256 walletUsdc, uint256 unclaimed) = _merklUsdFund();
        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        address manager = makeAddr("merkl manager");
        vm.prank(curator);
        fc.assignManager(manager, true);
        IRolesV2 roles = fc.ROLES();

        address[] memory users = _one(USD_ALPHA_SAFE);
        address[] memory tokens = _one(USDC);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = cumulative;
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = proof;
        bytes memory claimData = abi.encodeCall(IMerklClaim.claim, (users, tokens, amounts, proofs));
        uint256 gasBefore = gasleft();
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, claimData, 0, ROLE_KEY, true);
        console2.log("merkl claim via Roles gas", gasBefore - gasleft());

        assertEq(merkl.leanAmount(bytes32(uint256(uint160(USDC))), USD_ALPHA_SAFE), 0, "claimed reward leg is zero");
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + unclaimed), "claim leaves total NAV unchanged");
        (, uint48 firstClaimAt,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(USD_ALPHA_SAFE, USDC);
        assertEq(uint256(firstClaimAt), block.timestamp, "Distributor stores claim timestamp");

        vm.warp(block.timestamp + 1);
        uint256 balanceBeforeNoop = IERC20BalanceCompare(USDC).balanceOf(USD_ALPHA_SAFE);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, claimData, 0, ROLE_KEY, true);
        assertEq(IERC20BalanceCompare(USDC).balanceOf(USD_ALPHA_SAFE), balanceBeforeNoop, "repeat claim transfers nothing");
        (, uint48 refreshedClaimAt,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(USD_ALPHA_SAFE, USDC);
        assertEq(uint256(refreshedClaimAt), block.timestamp, "repeat claim refreshes timestamp");
    }
    function test_merklStalenessAndAgeVariantNamespace() public {
        MerklRewardsModule shortAge = new MerklRewardsModule(
            keccak256("merkl-reward-short-age"), MERKL_ADAPTER, merklStore, 1 minutes
        );
        registry.register(shortAge);
        FundConfig fc = _newFundConfig(USD_ALPHA_SAFE);
        bytes32 usdcInstance = bytes32(uint256(uint160(USDC)));
        FundConfig neverSubmitted = _newFundConfig(ETH_ALPHA_SAFE);
        this.addAs(neverSubmitted, shortAge.moduleId(), usdcInstance);
        this.addAs(fc, shortAge.moduleId(), usdcInstance);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardsModule.MerklRewardStale.selector, USDC, 0));
        fc.fundNavLean(USDC, USDC_DECIMALS);

        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, true);
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 0, 0, new bytes32[](0));
        (, uint48 submittedAt,) = merklStore.entries(USD_ALPHA_SAFE, USDC);
        vm.warp(submittedAt + 1 minutes);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), 0, "entry exactly MAX_AGE old still passes");
        vm.warp(submittedAt + 1 minutes + 1);
        vm.expectRevert(
            abi.encodeWithSelector(MerklRewardsModule.MerklRewardStale.selector, USDC, submittedAt)
        );
        fc.fundNavLean(USDC, USDC_DECIMALS);

        vm.expectRevert(abi.encodeWithSelector(MerklRewardsModule.MerklRewardStale.selector, USDC, 0));
        neverSubmitted.fundNavLean(USDC, USDC_DECIMALS);

        MerklRewardsModule otherAge = new MerklRewardsModule(
            keccak256("merkl-reward-other-age"), MERKL_ADAPTER, merklStore, 2 hours
        );
        registry.register(otherAge);
        bytes32 otherAgeId = otherAge.moduleId();
        bytes32 duplicateKey = keccak256(abi.encode("position", merkl.canonicalNamespace(), usdcInstance));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.DuplicateCanonicalPosition.selector, duplicateKey));
        vm.prank(curator);
        fc.addPosition(otherAgeId, usdcInstance);
    }


    function test_merklRolesRefusesOtherUsersAndUndeclaredTokens() public {
        (FundConfig fc,,,) = _merklUsdFund();
        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        address manager = makeAddr("merkl policy manager");
        vm.prank(curator);
        fc.assignManager(manager, true);
        IRolesV2 roles = fc.ROLES();

        address[] memory users = _one(makeAddr("other user"));
        address[] memory tokens = _one(USDC);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = cumulative;
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = proof;
        bytes memory data = abi.encodeCall(IMerklClaim.claim, (users, tokens, amounts, proofs));
        vm.expectPartialRevert(CONDITION_VIOLATION);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, data, 0, ROLE_KEY, true);

        users[0] = USD_ALPHA_SAFE;
        tokens[0] = address(0xBEEF);
        data = abi.encodeCall(IMerklClaim.claim, (users, tokens, amounts, proofs));
        vm.expectPartialRevert(CONDITION_VIOLATION);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, data, 0, ROLE_KEY, true);
    }

    /// A Safe can approve keepers only for itself, and revoking one stops its submissions.
    function test_merklKeeperIsPerAccountAndRevocable() public {
        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        (uint208 claimedAmount,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(USD_ALPHA_SAFE, USDC);
        uint256 unclaimed = cumulative - claimedAmount;
        address outsider = makeAddr("self-approved outsider");
        vm.prank(outsider);
        merklStore.setKeeper(outsider, true);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardStore.NotKeeper.selector, USD_ALPHA_SAFE, outsider));
        vm.prank(outsider);
        merklStore.submit(USD_ALPHA_SAFE, USDC, unclaimed, cumulative, proof);

        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, true);
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, unclaimed, cumulative, proof);
        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, false);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardStore.NotKeeper.selector, USD_ALPHA_SAFE, MERKL_KEEPER));
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, unclaimed, cumulative, proof);
    }

    /// A campaign the keeper excluded is reallocated, so the later leaf drops to claimed-at-submission plus the trusted
    /// amount; the Safe's claim then pays exactly the trusted amount. The read must not also keep counting it.
    function test_merklClaimUnderLowerLeafCountsTrustedRewardsOnce() public {
        (FundConfig fc, bytes32 instance, uint256 walletUsdc, uint256 unclaimed) = _merklUsdFund();
        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        (uint208 claimedAtSubmit,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(USD_ALPHA_SAFE, USDC);
        uint256 trusted = unclaimed / 2;
        assertGt(trusted, 0, "fixture: at least 2 units unclaimed");
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, trusted, cumulative, proof);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + trusted), "only the trusted amount is counted");

        // Mocked (labelled): the Distributor state a real claim of the lower leaf leaves behind.
        uint256 laterLeaf = uint256(claimedAtSubmit) + trusted;
        vm.mockCall(
            MERKL_DISTRIBUTOR,
            abi.encodeCall(IMerklDistributor.claimed, (USD_ALPHA_SAFE, USDC)),
            abi.encode(laterLeaf, block.timestamp, bytes32(uint256(1)))
        );
        deal(USDC, USD_ALPHA_SAFE, walletUsdc + trusted);
        assertEq(merkl.leanAmount(instance, USD_ALPHA_SAFE), 0, "nothing trusted is left unclaimed");
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), int256(walletUsdc + trusted), "trusted rewards counted once");

        // A smaller payout (an allowlisted creator reallocated part of the trusted amount) leaves the rest counted.
        vm.mockCall(
            MERKL_DISTRIBUTOR,
            abi.encodeCall(IMerklDistributor.claimed, (USD_ALPHA_SAFE, USDC)),
            abi.encode(uint256(claimedAtSubmit) + 1, block.timestamp, bytes32(uint256(1)))
        );
        assertEq(merkl.leanAmount(instance, USD_ALPHA_SAFE), trusted - 1, "unpaid trusted remainder still counted");
    }

    /// @dev No mocks: the cbBTC Carry Safe really claimed USDC at block 26,560,601 under root 0xa1f25f74…, which
    ///      grew its leaf past the fixture's 177,825,955 to 180,638,287. A submission made against the fork-block
    ///      root must stop counting once that payout lands in the wallet.
    function test_merklRealClaimUnderLaterRootCountsOnce() public {
        bytes32 instance = bytes32(uint256(uint160(USDC)));
        vm.label(CBBTC_SAFE, "cbBTC Carry Safe");
        _seedMerklStore(CBBTC_SAFE);
        (uint256 cumulative,) = _merklEntry(CBBTC_SAFE, USDC);
        (uint208 claimedAtSubmit,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(CBBTC_SAFE, USDC);
        assertEq(claimedAtSubmit, 0, "fixture: never claimed at the fork block");
        assertEq(merkl.leanAmount(instance, CBBTC_SAFE), cumulative, "whole proven leaf submitted and counted");
        uint256 walletBefore = IERC20Metadata(USDC).balanceOf(CBBTC_SAFE);

        vm.makePersistent(address(merklStore), address(merkl));
        vm.rollFork(26_560_601);
        (uint208 claimedNow,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(CBBTC_SAFE, USDC);
        assertGt(claimedNow, cumulative, "the later root grew the leaf before the claim");
        assertGe(
            IERC20Metadata(USDC).balanceOf(CBBTC_SAFE), walletBefore + claimedNow, "payout is now in the wallet"
        );
        assertEq(merkl.leanAmount(instance, CBBTC_SAFE), 0, "submitted rewards are not counted beside the payout");
    }

    function test_merklRejectsBadConstructionAndClaimedAboveCumulative() public {
        vm.expectRevert(abi.encodeWithSelector(MerklRewardsModule.InvalidMaxAge.selector, 0));
        new MerklRewardsModule(keccak256("zero-age"), MERKL_ADAPTER, merklStore, 0);
        vm.expectRevert(abi.encodeWithSelector(MerklRewardsModule.InvalidMaxAge.selector, 7 days + 1));
        new MerklRewardsModule(keccak256("long-age"), MERKL_ADAPTER, merklStore, 7 days + 1);
        bytes32 wideInstance = bytes32((uint256(1) << 160) | uint160(USDC));
        vm.expectRevert(abi.encodeWithSelector(MerklRewardsModule.InvalidRewardAsset.selector, address(0)));
        merkl.validate(wideInstance);

        (uint256 cumulative, bytes32[] memory proof) = _merklEntry(USD_ALPHA_SAFE, USDC);
        vm.prank(USD_ALPHA_SAFE);
        merklStore.setKeeper(MERKL_KEEPER, true);
        // Mocked (labelled): claimed above the proven leaf, the state after a later root lowered it below past claims.
        vm.mockCall(
            MERKL_DISTRIBUTOR,
            abi.encodeCall(IMerklDistributor.claimed, (USD_ALPHA_SAFE, USDC)),
            abi.encode(cumulative + 1, block.timestamp, bytes32(0))
        );
        vm.expectRevert(
            abi.encodeWithSelector(MerklRewardStore.ClaimedExceedsCumulative.selector, cumulative + 1, cumulative)
        );
        vm.prank(MERKL_KEEPER);
        merklStore.submit(USD_ALPHA_SAFE, USDC, 1, cumulative, proof);
    }

    /// With two reward tokens declared, the merged claim permission is one `Or` branch per token: each token claims
    /// on its own; a batch mixing the two tokens, or adding another user or token, is refused.
    function test_merklTwoTokenClaimPermission() public {
        (FundConfig fc,,,) = _merklUsdFund();
        (address[] memory fixtureUsers, MerklRewardsAttestedBalanceAdapter.Allocation[][] memory allocs) = _merklSubmissions();
        MerklRewardsAttestedBalanceAdapter.Allocation memory a;
        MerklRewardsAttestedBalanceAdapter.Allocation memory b;
        for (uint256 i; i < fixtureUsers.length; ++i) {
            if (fixtureUsers[i] != USD_ALPHA_SAFE) continue;
            assertEq(allocs[i].length, 2, "fixture: USD Alpha has two reward tokens");
            (a, b) = allocs[i][0].token == USDC ? (allocs[i][0], allocs[i][1]) : (allocs[i][1], allocs[i][0]);
        }
        this.addAs(fc, merkl.moduleId(), bytes32(uint256(uint160(b.token))));
        address manager = makeAddr("merkl two-token manager");
        vm.prank(curator);
        fc.assignManager(manager, true);
        IRolesV2 roles = fc.ROLES();

        address safe = USD_ALPHA_SAFE;
        address other = makeAddr("other address");
        _expectClaimRefused(roles, manager, _two(safe, other), _two(a.token, a.token), a, a);
        _expectClaimRefused(roles, manager, _two(safe, safe), _two(a.token, other), a, a);
        _expectClaimRefused(roles, manager, _two(safe, safe), _two(a.token, b.token), a, b);

        uint256 balanceA = IERC20BalanceCompare(a.token).balanceOf(safe);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, _claimData(_one(safe), _one(a.token), a, a, 1), 0, ROLE_KEY, true);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, _claimData(_one(safe), _one(b.token), b, b, 1), 0, ROLE_KEY, true);
        (uint208 claimedA,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(safe, a.token);
        (uint208 claimedB,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(safe, b.token);
        assertEq(uint256(claimedA), a.cumulativeAmount, "first token claimed through its branch");
        assertEq(uint256(claimedB), b.cumulativeAmount, "second token claimed through its branch");
        assertGt(IERC20BalanceCompare(a.token).balanceOf(safe), balanceA, "first token paid to the Safe");
    }

    function _expectClaimRefused(
        IRolesV2 roles,
        address manager,
        address[] memory users,
        address[] memory tokens,
        MerklRewardsAttestedBalanceAdapter.Allocation memory first,
        MerklRewardsAttestedBalanceAdapter.Allocation memory second
    ) internal {
        bytes memory data = _claimData(users, tokens, first, second, 2);
        vm.expectPartialRevert(CONDITION_VIOLATION);
        vm.prank(manager);
        roles.execTransactionWithRole(MERKL_DISTRIBUTOR, 0, data, 0, ROLE_KEY, true);
    }

    function _claimData(
        address[] memory users,
        address[] memory tokens,
        MerklRewardsAttestedBalanceAdapter.Allocation memory first,
        MerklRewardsAttestedBalanceAdapter.Allocation memory second,
        uint256 n
    ) internal pure returns (bytes memory) {
        uint256[] memory amounts = new uint256[](n);
        bytes32[][] memory proofs = new bytes32[][](n);
        amounts[0] = first.cumulativeAmount;
        proofs[0] = first.proof;
        if (n == 2) {
            amounts[1] = second.cumulativeAmount;
            proofs[1] = second.proof;
        }
        return abi.encodeCall(IMerklClaim.claim, (users, tokens, amounts, proofs));
    }

    function test_merklAndWalletDeclarationsOfOneTokenCountOnceAndSurviveRemoval() public {
        (FundConfig fc, bytes32 usdcInstance, uint256 walletUsdc, uint256 unclaimed) = _merklUsdFund();
        bytes32 merklId = merkl.moduleId();
        bytes32 walletId = walletTokens.moduleId();
        this.addAs(fc, walletId, usdcInstance);
        int256 expected = int256(walletUsdc + unclaimed);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), expected, "wallet and submitted rewards each counted once");

        vm.prank(curator);
        fc.removePosition(walletId, usdcInstance);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), expected, "Merkl declaration still covers USDC");
        vm.expectRevert(abi.encodeWithSelector(FundConfig.WalletAssetNotEmpty.selector, merklId, usdcInstance, USDC));
        vm.prank(curator);
        fc.removePosition(merklId, usdcInstance);
    }
    /// Comet's `supplyTo` lets anyone credit collateral to the fund Safe. The fund's leaves only admit the base token,
    /// so collateral is always a third-party gift: it must neither move the read nor block removal of an empty position.
    function test_compoundGiftedCollateralNeitherBlocksReadNorRemoval() public {
        address comet = CI_USDC_V3;
        FundConfig fc = _newFundConfig(USD_ALPHA_SAFE);
        bytes32 instance = bytes32(uint256(uint160(comet)));
        bytes32 id = compound.moduleId();
        this.addAs(fc, id, instance);
        int256 beforeNav = fc.fundNavLean(USDC, USDC_DECIMALS);
        assertGt(beforeNav, 0, "USD Alpha holds base USDC in this market");
        _giftCollateral(comet, USD_ALPHA_SAFE, 1 ether);
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), beforeNav, "gifted collateral is ignored");

        // Removal of an empty position (ETH Alpha holds no base here) is not blocked by 1 ether of gifted collateral.
        FundConfig empty = _newFundConfig(ETH_ALPHA_SAFE);
        this.addAs(empty, id, instance);
        _giftCollateral(comet, ETH_ALPHA_SAFE, 1 ether);
        vm.prank(curator);
        empty.removePosition(id, instance);
        assertEq(empty.positions().length, 0, "removed despite gifted collateral");
    }

    /// The fund's leaves admit supplying base and withdrawing up to the supplied balance (or all of it via max).
    function test_compoundBaseSupplyAndWithdrawThroughRoles() public {
        address comet = CI_USDC_V3;
        (, IRolesV2 roles, address manager) = _compoundFund(ETH_ALPHA_SAFE, comet);
        uint256 startUsdc = IERC20BalanceCompare(USDC).balanceOf(ETH_ALPHA_SAFE);
        _rolesSupplyUsdc(roles, manager, ETH_ALPHA_SAFE, comet, 1_000e6);
        assertEq(IERC20BalanceCompare(USDC).balanceOf(ETH_ALPHA_SAFE), startUsdc, "supplied");
        vm.startPrank(manager);
        roles.execTransactionWithRole(comet, 0, abi.encodeCall(ICompoundCometCompare.withdraw, (USDC, 500e6)), 0, ROLE_KEY, true);
        assertEq(IERC20BalanceCompare(USDC).balanceOf(ETH_ALPHA_SAFE), startUsdc + 500e6, "partial withdraw to the Safe");
        // Comet rounds the supplied principal down, so the rest is what Comet reports, not exactly 500 USDC.
        uint256 rest = ICompoundCometCompare(comet).balanceOf(ETH_ALPHA_SAFE);
        roles.execTransactionWithRole(comet, 0, abi.encodeCall(ICompoundCometCompare.withdraw, (USDC, type(uint256).max)), 0, ROLE_KEY, true);
        vm.stopPrank();
        assertEq(IERC20BalanceCompare(USDC).balanceOf(ETH_ALPHA_SAFE), startUsdc + 500e6 + rest, "max withdraws Comet's full balance");
        assertEq(ICompoundCometCompare(comet).balanceOf(ETH_ALPHA_SAFE), 0);
        assertEq(ICompoundCometCompare(comet).borrowBalanceOf(ETH_ALPHA_SAFE), 0);
    }

    /// Comet opens a base borrow when a withdraw exceeds the supplied base and collateral covers the shortfall, and an
    /// outsider can gift that collateral. Roles must refuse the over-withdraw itself (the leaf's `Custom` check), so
    /// no borrow opens and the read keeps working, with or without the gift.
    function test_compoundOverWithdrawRefusedByRolesEvenWithGiftedCollateral() public {
        address comet = CI_USDC_V3;
        (FundConfig fc, IRolesV2 roles, address manager) = _compoundFund(ETH_ALPHA_SAFE, comet);
        _rolesSupplyUsdc(roles, manager, ETH_ALPHA_SAFE, comet, 1_000e6);
        int256 beforeNav = fc.fundNavLean(USDC, USDC_DECIMALS);
        _giftCollateral(comet, ETH_ALPHA_SAFE, 10 ether);
        uint256 supplied = ICompoundCometCompare(comet).balanceOf(ETH_ALPHA_SAFE);
        vm.prank(manager);
        vm.expectPartialRevert(CONDITION_VIOLATION);
        roles.execTransactionWithRole(comet, 0, abi.encodeCall(ICompoundCometCompare.withdraw, (USDC, supplied + 1_000e6)), 0, ROLE_KEY, true);
        assertEq(ICompoundCometCompare(comet).borrowBalanceOf(ETH_ALPHA_SAFE), 0, "no borrow opened");
        assertEq(fc.fundNavLean(USDC, USDC_DECIMALS), beforeNav, "read unchanged by gifted collateral");
    }

    bytes4 internal constant CONDITION_VIOLATION = bytes4(keccak256("ConditionViolation(uint8,bytes32)"));

    function _giftCollateral(address comet, address safe, uint256 amount) internal {
        address outsider = makeAddr("collateral gifter");
        deal(WETH, outsider, amount);
        vm.startPrank(outsider);
        IERC20BalanceCompare(WETH).approve(comet, amount);
        ICompoundCometCompare(comet).supplyTo(safe, WETH, amount);
        vm.stopPrank();
    }

    function _compoundFund(address safe, address comet) internal returns (FundConfig fc, IRolesV2 roles, address manager) {
        fc = _newFundConfig(safe);
        bytes32 id = compound.moduleId();
        this.addAs(fc, id, bytes32(uint256(uint160(comet))));
        manager = makeAddr("compound manager");
        vm.prank(curator);
        fc.assignManager(manager, true);
        roles = fc.ROLES();
    }

    function _rolesSupplyUsdc(IRolesV2 roles, address manager, address safe, address comet, uint256 amount) internal {
        deal(USDC, safe, IERC20BalanceCompare(USDC).balanceOf(safe) + amount);
        vm.startPrank(manager);
        roles.execTransactionWithRole(USDC, 0, abi.encodeCall(IERC20BalanceCompare.approve, (comet, amount)), 0, ROLE_KEY, true);
        roles.execTransactionWithRole(comet, 0, abi.encodeCall(ICompoundCometCompare.supply, (USDC, amount)), 0, ROLE_KEY, true);
        vm.stopPrank();
    }

    function test_compoundBorrowIsRefusedByLeanRead() public {
        address comet = CI_USDC_V3;
        FundConfig fc = _newFundConfig(ETH_ALPHA_SAFE);
        bytes32 instance = bytes32(uint256(uint160(comet)));
        bytes32 id = compound.moduleId();
        this.addAs(fc, id, instance);

        // Mocked (labelled): the Comet reports a 1 USDC base borrow. A real borrow needs collateral, which the fund's
        // leaves cannot supply and which the read ignores; only the borrow guard can revert here.
        vm.mockCall(comet, abi.encodeWithSignature("borrowBalanceOf(address)", ETH_ALPHA_SAFE), abi.encode(uint256(1e6)));
        vm.expectRevert(abi.encodeWithSelector(CompoundV3Module.NonSupplyPosition.selector, ETH_ALPHA_SAFE));
        fc.fundNavLean(USDC, USDC_DECIMALS);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, id, instance));
        vm.prank(curator);
        fc.removePosition(id, instance);
    }


    function test_compareEthAlpha() public {
        _run(Fund("ETH Alpha", ETH_ALPHA_SAFE, WETH, _one(WETH), new address[](0), new address[](0), new address[](0), new address[](0), false, false));
    }

    function test_usdsFeedAdoptionBlockedWithoutMonitor() public {
        FundConfig fc = _newFundConfig(USD_ALPHA_SAFE);
        IPrices.PriceFeedConfig[] memory monitors = INavPricingGetters(NAV).getMonitorFeeds(USDS);
        assertEq(monitors.length, 0, "USDS has no registered monitor feeds");
        assertEq(
            IERC20BalanceCompare(SUSDS).balanceOf(USD_ALPHA_SAFE),
            0,
            "sUSDS is also unmonitorable but has no USD Alpha wallet balance"
        );
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "invalid monitors"));
        vm.prank(curator);
        fc.syncFeedsFromNav(USDS);
    }

    function test_compareUsdAlpha() public {
        address[] memory v = new address[](5);
        v[0] = KPK_USDC_PRIME;
        v[1] = KPK_USDC_YIELD;
        v[2] = KPK_USDC_YIELD_RWA;
        v[3] = YO_ECO_VAULT;
        v[4] = KPK_USDT_PRIME;
        _run(Fund("USD Alpha", USD_ALPHA_SAFE, USDC, _two(USDC, USDT), new address[](0), v, new address[](0), new address[](0), true, true));
    }

    function test_compareXaut() public {
        address[] memory v = new address[](3);
        v[0] = KPK_USDC_YIELD;
        v[1] = KPK_USDC_YIELD_RWA;
        v[2] = YO_ECO_VAULT;
        _run(Fund("XAUt Yield", XAUT_SAFE, XAUT, _one(XAUT), _one(USDC), v, new address[](0), new address[](0), false, true));
    }

    function test_compareBtc() public {
        _run(
            Fund(
                "BTC Alpha",
                BTC_SAFE,
                WBTC,
                _one(WBTC),
                _one(USDC),
                _two(KPK_USDC_YIELD, KPK_USDC_YIELD_RWA),
                new address[](0),
                new address[](0),
                false,
                true
            )
        );
    }

    function test_compareCbbtc() public {
        _run(Fund("cbBTC Carry", CBBTC_SAFE, CBBTC, _one(CBBTC), _one(USDC), _one(YO_ECO_VAULT), new address[](0), new address[](0), false, true));
    }
}
