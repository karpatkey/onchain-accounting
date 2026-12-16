// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {ConfigReader} from "script/utils/ConfigReader.sol";
import {DeploySalts} from "script/deploy/DeploySalts.sol";
import {NAVCalculator} from "src/nav/NAVCalculator.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {IAssetKindRegistry} from "src/nav/IAssetKindRegistry.sol";
import {AccrualKind} from "src/utils/AssetKind.sol";
import {
    AaveV3InstancesMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/AaveV3InstancesMetaBalanceAdapter.sol";
import {AaveV4SpokesMetaBalanceAdapter} from "src/balances/MetaBalanceAdapters/AaveV4SpokesMetaBalanceAdapter.sol";

interface ITimelockBatch {
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external;
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external payable;
    function hashOperationBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external pure returns (bytes32);
    function getMinDelay() external view returns (uint256);
    function getTimestamp(bytes32 id) external view returns (uint256);
}

interface IAaveV4SpokeView {
    function getUserSuppliedAssets(uint256 reserveId, address user) external view returns (uint256);
    function getUserTotalDebt(uint256 reserveId, address user) external view returns (uint256);
}

/// @notice Onboards native AVAX's feed, USDt and the Aave V3/V4 meta-adapters on the live Avalanche NAV, the way the
///         Security Council batch does: the adapters are CREATE2-deployed as 04 deploys them and the batch runs
///         through the real timelock. The batch inputs are pinned here, so a later config edit cannot move the op id;
///         `testConfigCarriesTheBatch` checks that the config still holds them and still enables both adapters.
contract AvalancheUsdtAaveForkTest is TestEnvConfigurator {
    uint256 internal constant CHAIN_ID = 43114;
    uint256 internal constant FORK_BLOCK = 103_193_600;

    /// @dev The salt and op id of the SC batch B rev2 payload (scheduleBatch on the Avalanche timelock).
    bytes32 internal constant SALT = keccak256("avax-usdt-aave-nav-v2");
    bytes32 internal constant EXPECTED_OP_ID = 0xbb20fc263a58a704befd2e13c3d9e57f2bbb3f2b4d4b2c2e5b3ccbba8247f570;

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 internal constant MANAGER = keccak256("MANAGER");
    bytes32 internal constant DEFAULT_ADMIN = bytes32(0);

    // ─── batch inputs, as nav-config/*/43114.json held them when the payload was built ──────────────────────────
    address internal constant AVAX_USD_FEED = 0x0A77230d17318075983913bC2145DB16C7366156;
    uint256 internal constant AVAX_HEARTBEAT = 120;
    address internal constant USDT = 0x9702230A8Ea53601f5cD2dc00fDBc13d4dF4A8c7;
    address internal constant USDT_USD_FEED = 0xEBE676ee90Fe1112671f19b6B7459bC678B67e8a;
    uint256 internal constant USDT_HEARTBEAT = 86_400;
    uint256 internal constant USDT_PEG_BPS = 100;
    address internal constant V3_META = 0xa1b3c695A768A6Ce571fF699F463224CB32260C1;
    address internal constant V4_META = 0xAd5b905ad5BB13909aE658a1910bC4cdFcD81dE3;
    address internal constant AAVE_V3_DATA_PROVIDER = 0x243Aa95cAC2a25651eda86e80bEe66114413c43b;
    address internal constant AAVE_V4_MAIN_SPOKE = 0x435272CefF93a1E657E8ABfdf0A13e95900A3a56;
    address internal constant AAVE_V4_FOREX_SPOKE = 0x6a37776B5E026dBdF043b4F933c323C84DD1B514;

    /// @dev Real holders at FORK_BLOCK; each holds USDt positions only in the instance it exercises. The two V4
    ///      holders also hold native AVAX (about 0.997 and 0.659), so their NAV is flagged stale before the batch.
    address internal constant V3_HOLDER = 0x00720d6FA0a17923feb81AeE5a5eEcf9df17052D;
    address internal constant V3_AUSDT = 0x6ab707Aca953eDAeFBc4fD23bA73294241490620;
    address internal constant V4_MAIN_HOLDER = 0x7E913f3416e79ADfF21918d9006A5600A22a2e44;
    uint256 internal constant V4_MAIN_USDT_RESERVE = 3;
    address internal constant V4_FOREX_HOLDER = 0xD7d005840E80926E6bFeA9467ed811A56Bd8a0d1;
    uint256 internal constant V4_FOREX_USDT_RESERVE = 2;

    address internal nav;
    address internal timelock;
    address internal akr;
    address internal securityCouncil;
    address internal deployer;
    bytes32[] internal v3Instances;
    bytes32[] internal v4Instances;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("avax-mainnet"), FORK_BLOCK);
        assertEq(block.chainid, CHAIN_ID, "not an Avalanche fork");

        nav = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "NAVCalculatorProxy");
        timelock = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "TimelockController");
        akr = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "AssetKindRegistry");
        ConfigReader.ChainConfig memory cc = ConfigReader.readChainConfig(vm, CHAIN_ID);
        securityCouncil = cc.securityCouncil;
        deployer = cc.manager;

        assertEq(
            _deployLikeScript04(
                type(AaveV3InstancesMetaBalanceAdapter).creationCode,
                "AaveV3InstancesMetaBalanceAdapter",
                DeploySalts.AAVE_V3_INSTANCES_META
            ),
            V3_META,
            "AaveV3InstancesMeta CREATE2 address moved"
        );
        assertEq(
            _deployLikeScript04(
                type(AaveV4SpokesMetaBalanceAdapter).creationCode,
                "AaveV4SpokesMetaBalanceAdapter",
                DeploySalts.AAVE_V4_SPOKES_META
            ),
            V4_META,
            "AaveV4SpokesMeta CREATE2 address moved"
        );
        v3Instances.push(_instance(AAVE_V3_DATA_PROVIDER));
        v4Instances.push(_instance(AAVE_V4_MAIN_SPOKE));
        v4Instances.push(_instance(AAVE_V4_FOREX_SPOKE));
    }

    // ─── the batch ────────────────────────────────────────────────────────────────────────────────────────────────

    function _deployLikeScript04(bytes memory creationCode, string memory name, uint256 version)
        internal
        returns (address predicted)
    {
        bytes memory initCode = abi.encodePacked(creationCode, abi.encode(nav));
        bytes32 salt = ConfigReader.computeSalt(name, version);
        predicted = vm.computeCreate2Address(salt, keccak256(initCode), CREATE2_DEPLOYER);
        assertEq(predicted.code.length, 0, "adapter already deployed on Avalanche: drop the fork deploy");
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok, "CREATE2 deploy failed");
        assertGt(predicted.code.length, 0, "CREATE2 address mismatch");
    }

    function _instance(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _usdtLabels() internal pure returns (string[] memory labels) {
        labels = new string[](2);
        labels[0] = "Tether";
        labels[1] = "Stablecoin";
    }

    /// @dev Calls 1, 3 and 4 are what RegisterAssets plans for this config (AVAX first: config keys are read in
    ///      order), 5 and 6 what 06_Configure emits. Call 2 classifies native AVAX as 08 classified every other
    ///      chain's native token; no script plans it here because 08 ran on Avalanche before AVAX was in config.
    ///      06's `_ensureManager` grant to the deployer EOA is not part of the batch: the NAV's MANAGER is the timelock.
    function _batch() internal view returns (address[] memory targets, uint256[] memory values, bytes[] memory data) {
        targets = new address[](6);
        values = new uint256[](6);
        data = new bytes[](6);
        targets[0] = nav;
        data[0] = abi.encodeCall(
            NAVCalculator.addOrModifyPriceFeed, (NATIVE, AVAX_USD_FEED, IPrices.PriceType.Chainlink, AVAX_HEARTBEAT)
        );
        targets[1] = akr;
        data[1] = abi.encodeCall(IAssetKindRegistry.setAssetKind, (NATIVE, AccrualKind.None));
        targets[2] = akr;
        data[2] = abi.encodeCall(
            IAssetKindRegistry.registerAsset,
            (USDT, USDT_USD_FEED, IPrices.PriceType.Chainlink, USDT_HEARTBEAT, AccrualKind.None, _usdtLabels())
        );
        targets[3] = nav;
        data[3] = abi.encodeCall(NAVCalculator.setPegTolerance, (USDT, uint32(USDT_PEG_BPS)));
        targets[4] = nav;
        data[4] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (V3_META, v3Instances));
        targets[5] = nav;
        data[5] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (V4_META, v4Instances));
    }

    /// @dev Applies the batch as the timelock, without the delay, so prices stay fresh for the value checks.
    function _applyAsTimelock() internal {
        (address[] memory targets,, bytes[] memory data) = _batch();
        for (uint256 i; i < targets.length; ++i) {
            vm.prank(timelock);
            (bool ok, bytes memory ret) = targets[i].call(data[i]);
            if (!ok) {
                assembly {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }

    function _positions(address account) internal view returns (INAVCalculator.Position[] memory) {
        return INAVCalculator(nav).getAccountPositions(account, address(0));
    }

    /// @dev Signed USDt amount the adapter reports for `account` (supply minus debt), and how many legs it returned.
    function _adapterUsdt(address account, address adapter) internal view returns (int256 net, uint256 legs) {
        INAVCalculator.Position[] memory ps = _positions(account);
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].balanceAdapter != adapter) continue;
            assertEq(ps[i].balanceAsset.asset, USDT, "adapter leg is not USDt");
            assertFalse(ps[i].stale, "USDt price stale at the fork block");
            _assertPriceAboutOne(ps[i]);
            net += ps[i].isDebt ? -int256(ps[i].amount) : int256(ps[i].amount);
            legs++;
        }
    }

    function _assertPriceAboutOne(INAVCalculator.Position memory p) internal pure {
        uint256 one = 10 ** p.priceDecimals;
        assertApproxEqRel(uint256(p.price), one, 0.01e18, "USDt price is not about 1");
    }

    /// @dev No stale or irregular asset, no sequencer flag: the read a fund keeper gates on.
    function _assertNavClean(address account) internal view {
        INAVCalculator.NAV memory v = INAVCalculator(nav).getAccountNav(account, address(0));
        assertEq(v.stalePriceAssets.length, 0, "NAV flags a stale price");
        assertEq(v.irregularPriceAssets.length, 0, "NAV flags an irregular price");
        assertFalse(v.sequencerDown, "NAV flags the sequencer");
    }

    function _assertOnlyAvaxStale(address account) internal view {
        INAVCalculator.NAV memory v = INAVCalculator(nav).getAccountNav(account, address(0));
        assertEq(v.stalePriceAssets.length, 1, "expected exactly one stale asset before the batch");
        assertEq(v.stalePriceAssets[0].asset, NATIVE, "expected native AVAX stale before the batch");
    }

    /// @dev NAV in USD equals the USDt amount (6 dp) plus the account's native AVAX (18 dp), each at the NAV's own
    ///      price, within one unit of rounding per leg.
    function _assertNavValue(address account, int256 usdtAmount) internal view {
        INAVCalculator.NAV memory v = INAVCalculator(nav).getAccountNav(account, address(0));
        int256 quoteOne = int256(10 ** v.quoteAsset.decimals);
        (int256 up, uint8 upd) = _price(account, USDT);
        int256 expected = usdtAmount * up * quoteOne / int256(10 ** (6 + uint256(upd)));
        if (account.balance > 0) {
            (int256 ap, uint8 apd) = _price(account, NATIVE);
            expected += int256(account.balance) * ap * quoteOne / int256(10 ** (18 + uint256(apd)));
        }
        assertApproxEqAbs(v.value, expected, 4, "NAV is not USDt plus AVAX at the NAV's prices");
    }

    function _price(address account, address asset) internal view returns (int256 price, uint8 pd) {
        INAVCalculator.Position[] memory ps = _positions(account);
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].balanceAsset.asset != asset) continue;
            assertFalse(ps[i].stale, "price stale at the fork block");
            assertGt(ps[i].price, 0, "unpriced");
            return (ps[i].price, ps[i].priceDecimals);
        }
        revert("no position in asset");
    }

    // ─── tests ────────────────────────────────────────────────────────────────────────────────────────────────────

    function testBatchMatchesPayloadOpId() public view {
        (address[] memory targets, uint256[] memory values, bytes[] memory data) = _batch();
        bytes32 local = keccak256(abi.encode(targets, values, data, bytes32(0), SALT));
        bytes32 onchain = ITimelockBatch(timelock).hashOperationBatch(targets, values, data, bytes32(0), SALT);
        assertEq(local, onchain, "local and onchain op id differ");
        assertEq(onchain, EXPECTED_OP_ID, "batch drifted from the SC payload: rebuild it");
        assertEq(ITimelockBatch(timelock).getTimestamp(onchain), 0, "op id already scheduled");
    }

    /// @dev The config still carries every batch input and enables both adapters in the files 04 and 06 read, so
    ///      neither script skips an adapter the batch registers.
    function testConfigCarriesTheBatch() public view {
        _assertConfigAsset("AVAX", NATIVE, AVAX_USD_FEED, AVAX_HEARTBEAT, 0);
        _assertConfigAsset("USDT", USDT, USDT_USD_FEED, USDT_HEARTBEAT, USDT_PEG_BPS);
        assertEq(
            keccak256(abi.encode(ConfigReader.readAssetLabels(vm, CHAIN_ID, "USDT"))),
            keccak256(abi.encode(_usdtLabels())),
            "USDT labels"
        );
        _assertConfigAdapter("AaveV3InstancesMeta", v3Instances);
        _assertConfigAdapter("AaveV4SpokesMeta", v4Instances);
    }

    function _assertConfigAsset(string memory symbol, address asset, address feed, uint256 heartbeat, uint256 pegBps)
        internal
        view
    {
        assertEq(vm.parseAddress(ConfigReader.readAssetAddress(vm, CHAIN_ID, symbol)), asset, symbol);
        assertEq(vm.parseAddress(ConfigReader.readAssetFeedAddress(vm, CHAIN_ID, symbol, 0)), feed, symbol);
        assertEq(vm.parseUint(ConfigReader.readAssetFeedHeartbeat(vm, CHAIN_ID, symbol, 0)), heartbeat, symbol);
        (IPrices.PriceType pt, bool validType) = ConfigReader.readAssetFeedPriceType(vm, CHAIN_ID, symbol, 0);
        assertTrue(validType && pt == IPrices.PriceType.Chainlink, symbol);
        (AccrualKind accrual, bool validAccrual) = ConfigReader.readAssetAccrualKind(vm, CHAIN_ID, symbol);
        assertTrue(validAccrual && accrual == AccrualKind.None, symbol);
        assertEq(ConfigReader.readAssetPegToleranceBps(vm, CHAIN_ID, symbol), pegBps, symbol);
    }

    function _assertConfigAdapter(string memory name, bytes32[] memory pinned) internal view {
        assertTrue(ConfigReader.isAdapterEnabled(vm, CHAIN_ID, "balanceAdapters", name), "04 would skip it");
        assertTrue(ConfigReader.isAdapterEnabled(vm, CHAIN_ID, "navMetaBalanceAdapters", name), "06 would skip it");
        address[] memory cfg =
            ConfigReader.readAdapterAddressArray(vm, CHAIN_ID, "navMetaBalanceAdapters", name, "instances");
        for (uint256 i; i < pinned.length; ++i) {
            bool found;
            for (uint256 j; j < cfg.length; ++j) {
                if (_instance(cfg[j]) == pinned[i]) found = true;
            }
            assertTrue(found, string.concat(name, ": batch instance missing from nav-config"));
        }
    }

    function testCouncilSchedulesThenAnyoneExecutesAfterDelay() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory data) = _batch();
        uint256 delay = ITimelockBatch(timelock).getMinDelay();
        assertEq(delay, 259_200, "timelock minDelay changed");

        vm.prank(securityCouncil);
        ITimelockBatch(timelock).scheduleBatch(targets, values, data, bytes32(0), SALT, delay);

        vm.expectRevert();
        ITimelockBatch(timelock).executeBatch(targets, values, data, bytes32(0), SALT);

        vm.warp(block.timestamp + delay + 1);
        vm.prank(makeAddr("anyExecutor"));
        ITimelockBatch(timelock).executeBatch(targets, values, data, bytes32(0), SALT);

        NAVCalculator n = NAVCalculator(nav);
        assertTrue(n.isAssetRegistered(USDT), "USDt not registered");
        assertEq(n.getPriceFeedCount(NATIVE), 1, "AVAX feed count");
        IPrices.PriceFeedConfig memory f = n.getPriceFeedAt(NATIVE, 0);
        assertEq(f.priceFeed, AVAX_USD_FEED, "AVAX feed");
        assertEq(f.chainlinkHeartbeat, AVAX_HEARTBEAT, "AVAX heartbeat");
        assertTrue(f.priceType == IPrices.PriceType.Chainlink, "AVAX feed type");
        (, AccrualKind accrual) = IAssetKindRegistry(akr).getAssetKind(NATIVE);
        assertTrue(accrual == AccrualKind.None, "AVAX accrual kind");
        assertTrue(n.isAdapterRegistered(V3_META), "AaveV3InstancesMeta not registered");
        assertTrue(n.isAdapterRegistered(V4_META), "AaveV4SpokesMeta not registered");
        assertEq(keccak256(abi.encode(n.getMetaInstances(V3_META))), keccak256(abi.encode(v3Instances)));
        assertEq(keccak256(abi.encode(n.getMetaInstances(V4_META))), keccak256(abi.encode(v4Instances)));
    }

    function testAaveV3UsdtSupplyIsValued() public {
        assertEq(_positions(V3_HOLDER).length, 0, "aUSDt counted before the batch");
        _applyAsTimelock();
        uint256 supplied = IERC20(V3_AUSDT).balanceOf(V3_HOLDER);
        assertEq(supplied, 1_453_113_695_238, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V3_HOLDER, V3_META);
        assertEq(legs, 1, "one supply leg");
        assertEq(net, int256(supplied), "aUSDt balance");
        _assertNavValue(V3_HOLDER, int256(supplied));
        _assertNavClean(V3_HOLDER);
    }

    function testAaveV4MainSpokeUsdtSupplyIsValued() public {
        _assertOnlyAvaxStale(V4_MAIN_HOLDER);
        _applyAsTimelock();
        uint256 supplied =
            IAaveV4SpokeView(AAVE_V4_MAIN_SPOKE).getUserSuppliedAssets(V4_MAIN_USDT_RESERVE, V4_MAIN_HOLDER);
        assertEq(supplied, 2_338_619_353_045, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V4_MAIN_HOLDER, V4_META);
        assertEq(legs, 1, "one supply leg");
        assertEq(net, int256(supplied), "Main spoke supply");
        _assertNavValue(V4_MAIN_HOLDER, int256(supplied));
        _assertNavClean(V4_MAIN_HOLDER);
    }

    function testAaveV4ForexSpokeUsdtSupplyAndDebtAreValued() public {
        _assertOnlyAvaxStale(V4_FOREX_HOLDER);
        _applyAsTimelock();
        uint256 supplied =
            IAaveV4SpokeView(AAVE_V4_FOREX_SPOKE).getUserSuppliedAssets(V4_FOREX_USDT_RESERVE, V4_FOREX_HOLDER);
        uint256 debt = IAaveV4SpokeView(AAVE_V4_FOREX_SPOKE).getUserTotalDebt(V4_FOREX_USDT_RESERVE, V4_FOREX_HOLDER);
        assertEq(supplied, 6_231_983_002, "fixture moved");
        assertEq(debt, 5_048_766_666, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V4_FOREX_HOLDER, V4_META);
        assertEq(legs, 2, "supply and debt legs");
        assertEq(net, int256(supplied) - int256(debt), "Forex spoke supply minus debt");
        uint256 wallet = IERC20(USDT).balanceOf(V4_FOREX_HOLDER);
        _assertNavValue(V4_FOREX_HOLDER, net + int256(wallet));
        _assertNavClean(V4_FOREX_HOLDER);
    }

    /// @dev 1 wei of AVAX sent to a USDt holder flags its NAV stale and makes healthCheck revert until the batch
    ///      lands; afterwards both are clean.
    function testDustAvaxNoLongerFlagsTheNav() public {
        assertEq(V3_HOLDER.balance, 0, "fixture moved");
        vm.deal(V3_HOLDER, 1);
        _assertOnlyAvaxStale(V3_HOLDER);
        vm.expectRevert(abi.encodeWithSelector(IPrices.PriceFeedNotSet.selector, NATIVE));
        INAVCalculator(nav).healthCheck();

        _applyAsTimelock();

        _assertNavClean(V3_HOLDER);
        (bool sequencerDown, address[] memory stale, address[] memory irregular) = INAVCalculator(nav).healthCheck();
        assertFalse(sequencerDown, "sequencer flag");
        assertEq(stale.length, 0, "healthCheck stale");
        assertEq(irregular.length, 0, "healthCheck irregular");
    }

    function testNothingAlreadyRegisteredChanges() public {
        NAVCalculator n = NAVCalculator(nav);
        address[] memory adaptersBefore = n.getAllAdapters();
        uint256 assetsBefore = n.getAssetCount();
        address akrBefore = address(n.assetKindRegistry());
        assertEq(akrBefore, akr, "NAV points at another AssetKindRegistry");
        assertTrue(n.isAssetRegistered(NATIVE), "native not pre-registered");
        assertEq(n.getPriceFeedCount(NATIVE), 0, "native already has a feed");
        assertFalse(IAssetKindRegistry(akr).isClassified(NATIVE), "native already classified");
        assertFalse(n.isAssetRegistered(USDT), "USDt already registered");

        _applyAsTimelock();

        assertEq(n.getAssetCount(), assetsBefore + 1, "only USDt is added");
        assertTrue(n.isAssetRegistered(NATIVE), "native registration changed");
        assertEq(n.getPriceFeedCount(NATIVE), 1, "native gains exactly one feed");
        assertTrue(IAssetKindRegistry(akr).isClassified(NATIVE), "native not classified");
        assertEq(address(n.assetKindRegistry()), akrBefore, "AssetKindRegistry pointer changed");

        address[] memory adaptersAfter = n.getAllAdapters();
        assertEq(adaptersAfter.length, adaptersBefore.length + 2, "only the two meta-adapters are added");
        for (uint256 i; i < adaptersBefore.length; ++i) {
            assertEq(adaptersAfter[i], adaptersBefore[i], "existing adapter moved");
        }
        assertEq(adaptersAfter[adaptersBefore.length], V3_META);
        assertEq(adaptersAfter[adaptersBefore.length + 1], V4_META);

        assertTrue(n.hasRole(DEFAULT_ADMIN, timelock), "timelock lost admin");
        assertTrue(n.hasRole(MANAGER, timelock), "timelock lost MANAGER");
        assertTrue(n.hasRole(MANAGER, akr), "AssetKindRegistry lost MANAGER");
        assertFalse(n.hasRole(MANAGER, deployer), "deployer EOA gained MANAGER");
        assertFalse(n.hasRole(MANAGER, securityCouncil), "SC gained MANAGER");
    }
}
