// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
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
import {
    MerklRewardsAttestedBalanceAdapter,
    IMerklDistributor
} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";

/// @dev Merkl's claim entrypoint: `amounts` are cumulative and the distributor pays out what is not yet claimed.
interface IMerklClaim {
    function claim(
        address[] calldata users,
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes32[][] calldata proofs
    ) external;
}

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

/// @notice Onboards native AVAX's feed, USDt, USAT, the Aave V3/V4 meta-adapters, the Merkl rewards adapter and
///         the Merkl-wrapped USAT it pays in on the live Avalanche NAV, the way the Security Council batch does: the
///         adapters are CREATE2-deployed as 04 deploys them and the batch runs through the real timelock. The batch
///         inputs are pinned here, so a later config edit cannot move the op id; `testConfigCarriesTheBatch` checks
///         that the config still holds them and still enables the adapters.
contract AvalancheUsdtAaveForkTest is TestEnvConfigurator {
    uint256 internal constant CHAIN_ID = 43114;
    uint256 internal constant FORK_BLOCK = 103_193_600;

    /// @dev The salt and op id of the SC batch B rev4 payload (scheduleBatch on the Avalanche timelock): rev3's eight
    ///      calls unchanged, then the Merkl-wrapped USAT and the Merkl rewards adapter.
    bytes32 internal constant SALT = keccak256("avax-usdt-aave-nav-v4");
    bytes32 internal constant EXPECTED_OP_ID = 0x2ed7de6a117a8895bd305f18ce8bee40746aad149fdc2b70b425517b151cc44d;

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
    /// @dev Native USAT, not the Merkl reward wrapper 0x2CD993C00326778fE7613c76917cb623FE58533C.
    address internal constant USAT = 0x9A5926fd88F747c357738b1e82aFB46AB80f0A6b;
    address internal constant USAT_USD_FEED = 0x427BACc4ca846F510fDa2A2450d029DCF281625b;
    uint256 internal constant USAT_HEARTBEAT = 86_400;
    uint256 internal constant USAT_PEG_BPS = 100;
    address internal constant V3_META = 0xa1b3c695A768A6Ce571fF699F463224CB32260C1;
    address internal constant V4_META = 0xAd5b905ad5BB13909aE658a1910bC4cdFcD81dE3;
    address internal constant AAVE_V3_DATA_PROVIDER = 0x243Aa95cAC2a25651eda86e80bEe66114413c43b;
    address internal constant AAVE_V4_MAIN_SPOKE = 0x435272CefF93a1E657E8ABfdf0A13e95900A3a56;
    address internal constant AAVE_V4_FOREX_SPOKE = 0x6a37776B5E026dBdF043b4F933c323C84DD1B514;
    /// @dev Merkl's PullTokenWrapperAllowImmutable for USAT: the Aave V4 USDt, USAT and borrow campaigns pay in it and
    ///      a claim pays native USAT 1:1. Registered with USAT's feed and peg, as mainnet registers its USDC wrapper.
    address internal constant USAT_MERKL_WRAPPED = 0x2CD993C00326778fE7613c76917cb623FE58533C;
    address internal constant MERKL_DISTRIBUTOR = 0x3Ef3D8bA38EBe18DB133cEc108f4D14CE00Dd9Ae;
    address internal constant MERKL_REWARDS = 0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF;
    /// @dev 04's DEPLOYER_EOA: part of the Merkl adapter's init code (initial admin), so it fixes the address.
    address internal constant KPK_DEPLOYER_EOA = 0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72;

    /// @dev Real holders at FORK_BLOCK; each holds USDt positions only in the instance it exercises. The two V4
    ///      holders also hold native AVAX (about 0.997 and 0.659), so their NAV is flagged stale before the batch.
    address internal constant V3_HOLDER = 0x00720d6FA0a17923feb81AeE5a5eEcf9df17052D;
    address internal constant V3_AUSDT = 0x6ab707Aca953eDAeFBc4fD23bA73294241490620;
    address internal constant V4_MAIN_HOLDER = 0x7E913f3416e79ADfF21918d9006A5600A22a2e44;
    uint256 internal constant V4_MAIN_USDT_RESERVE = 3;
    address internal constant V4_FOREX_HOLDER = 0xD7d005840E80926E6bFeA9467ed811A56Bd8a0d1;
    uint256 internal constant V4_FOREX_USDT_RESERVE = 2;
    /// @dev A Safe holding native USAT and nothing else the NAV prices (no AVAX, no USDt) at FORK_BLOCK.
    address internal constant USAT_HOLDER = 0x89587ebe7cFF64c6527fE2Deccc3521D75763E8D;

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
        assertEq(deployer, KPK_DEPLOYER_EOA, "chain config manager is not the KPK deployer EOA");

        _deployAdapters();
        v3Instances.push(_instance(AAVE_V3_DATA_PROVIDER));
        v4Instances.push(_instance(AAVE_V4_MAIN_SPOKE));
        v4Instances.push(_instance(AAVE_V4_FOREX_SPOKE));
    }

    // ─── the batch ────────────────────────────────────────────────────────────────────────────────────────────────

    function _deployAdapters() internal {
        assertEq(
            _deployLikeScript04(
                type(AaveV3InstancesMetaBalanceAdapter).creationCode,
                abi.encode(nav),
                "AaveV3InstancesMetaBalanceAdapter",
                DeploySalts.AAVE_V3_INSTANCES_META
            ),
            V3_META,
            "AaveV3InstancesMeta CREATE2 address moved"
        );
        assertEq(
            _deployLikeScript04(
                type(AaveV4SpokesMetaBalanceAdapter).creationCode,
                abi.encode(nav),
                "AaveV4SpokesMetaBalanceAdapter",
                DeploySalts.AAVE_V4_SPOKES_META
            ),
            V4_META,
            "AaveV4SpokesMeta CREATE2 address moved"
        );
        assertEq(
            _deployLikeScript04(
                type(MerklRewardsAttestedBalanceAdapter).creationCode,
                abi.encode(MERKL_DISTRIBUTOR, nav, KPK_DEPLOYER_EOA),
                "MerklRewardsAttestedBalanceAdapter",
                DeploySalts.MERKL_REWARDS
            ),
            MERKL_REWARDS,
            "MerklRewards CREATE2 address moved"
        );
    }

    function _deployLikeScript04(bytes memory creationCode, bytes memory args, string memory name, uint256 version)
        internal
        returns (address predicted)
    {
        bytes memory initCode = abi.encodePacked(creationCode, args);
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

    /// @dev The labels USDt and USAT both carry.
    function _tetherLabels() internal pure returns (string[] memory labels) {
        labels = new string[](2);
        labels[0] = "Tether";
        labels[1] = "Stablecoin";
    }

    /// @dev The labels the Merkl-wrapped USAT carries: USAT's, plus the wrapper label mainnet's USDC wrapper carries.
    function _wrapperLabels() internal pure returns (string[] memory labels) {
        labels = new string[](3);
        labels[0] = "Tether";
        labels[1] = "Stablecoin";
        labels[2] = "Merkl wrapper";
    }

    /// @dev Calls 1 to 8 are the rev3 batch, unchanged. Calls 1 and 3 to 6 are what RegisterAssets plans for this
    ///      config (config keys are read in file order: AVAX, USDT, USAT), 7 and 8 what 06_Configure emits. Call 2
    ///      classifies native AVAX as 08 classified every other chain's native token; no script plans it here because
    ///      08 ran on Avalanche before AVAX was in config. Calls 9 and 10 are RegisterAssets for USAT_MerklWrapped,
    ///      11 the `addBalanceAdapters` 06 emits for MerklRewards: the one call that registered it on mainnet.
    ///      06's `_ensureManager` grant to the deployer EOA is not part of the batch: the NAV's MANAGER is the timelock.
    function _batch() internal view returns (address[] memory targets, uint256[] memory values, bytes[] memory data) {
        targets = new address[](11);
        values = new uint256[](11);
        data = new bytes[](11);
        targets[0] = nav;
        data[0] = abi.encodeCall(
            NAVCalculator.addOrModifyPriceFeed, (NATIVE, AVAX_USD_FEED, IPrices.PriceType.Chainlink, AVAX_HEARTBEAT)
        );
        targets[1] = akr;
        data[1] = abi.encodeCall(IAssetKindRegistry.setAssetKind, (NATIVE, AccrualKind.None));
        targets[2] = akr;
        data[2] = abi.encodeCall(
            IAssetKindRegistry.registerAsset,
            (USDT, USDT_USD_FEED, IPrices.PriceType.Chainlink, USDT_HEARTBEAT, AccrualKind.None, _tetherLabels())
        );
        targets[3] = nav;
        data[3] = abi.encodeCall(NAVCalculator.setPegTolerance, (USDT, uint32(USDT_PEG_BPS)));
        targets[4] = akr;
        data[4] = abi.encodeCall(
            IAssetKindRegistry.registerAsset,
            (USAT, USAT_USD_FEED, IPrices.PriceType.Chainlink, USAT_HEARTBEAT, AccrualKind.None, _tetherLabels())
        );
        targets[5] = nav;
        data[5] = abi.encodeCall(NAVCalculator.setPegTolerance, (USAT, uint32(USAT_PEG_BPS)));
        targets[6] = nav;
        data[6] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (V3_META, v3Instances));
        targets[7] = nav;
        data[7] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (V4_META, v4Instances));
        targets[8] = akr;
        data[8] = abi.encodeCall(
            IAssetKindRegistry.registerAsset,
            (
                USAT_MERKL_WRAPPED,
                USAT_USD_FEED,
                IPrices.PriceType.Chainlink,
                USAT_HEARTBEAT,
                AccrualKind.None,
                _wrapperLabels()
            )
        );
        targets[9] = nav;
        data[9] = abi.encodeCall(NAVCalculator.setPegTolerance, (USAT_MERKL_WRAPPED, uint32(USAT_PEG_BPS)));
        address[] memory merkl = new address[](1);
        merkl[0] = MERKL_REWARDS;
        targets[10] = nav;
        data[10] = abi.encodeCall(NAVCalculator.addBalanceAdapters, (merkl));
    }

    /// @dev Applies the batch as the timelock, without the delay, so prices stay fresh for the value checks.
    function _applyAsTimelock() internal {
        _applyCalls(0, 11);
    }

    /// @dev Applies batch calls [from, to) as the timelock.
    function _applyCalls(uint256 from, uint256 to) internal {
        (address[] memory targets,, bytes[] memory data) = _batch();
        for (uint256 i = from; i < to; ++i) {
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

    /// @dev NAV in USD equals the USDt amount (6 dp) plus the account's wallet USAT (6 dp) plus its native AVAX
    ///      (18 dp), each at the NAV's own price, within one unit of rounding per leg.
    function _assertNavValue(address account, int256 usdtAmount) internal view {
        INAVCalculator.NAV memory v = INAVCalculator(nav).getAccountNav(account, address(0));
        int256 quoteOne = int256(10 ** v.quoteAsset.decimals);
        int256 expected;
        if (usdtAmount != 0) {
            (int256 up, uint8 upd) = _price(account, USDT);
            expected = usdtAmount * up * quoteOne / int256(10 ** (6 + uint256(upd)));
        }
        uint256 usat = IERC20(USAT).balanceOf(account);
        if (usat > 0) {
            (int256 sp, uint8 spd) = _price(account, USAT);
            expected += int256(usat) * sp * quoteOne / int256(10 ** (6 + uint256(spd)));
        }
        if (account.balance > 0) {
            (int256 ap, uint8 apd) = _price(account, NATIVE);
            expected += int256(account.balance) * ap * quoteOne / int256(10 ** (18 + uint256(apd)));
        }
        assertApproxEqAbs(v.value, expected, 4, "NAV is not USDt plus USAT plus AVAX at the NAV's prices");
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

    /// @dev The config still carries every batch input and enables every adapter in the files 04 and 06 read, so
    ///      neither script skips an adapter the batch registers.
    function testConfigCarriesTheBatch() public view {
        _assertConfigAsset("AVAX", NATIVE, AVAX_USD_FEED, AVAX_HEARTBEAT, 0);
        _assertConfigAsset("USDT", USDT, USDT_USD_FEED, USDT_HEARTBEAT, USDT_PEG_BPS);
        assertEq(
            keccak256(abi.encode(ConfigReader.readAssetLabels(vm, CHAIN_ID, "USDT"))),
            keccak256(abi.encode(_tetherLabels())),
            "USDT labels"
        );
        _assertConfigAsset("USAT", USAT, USAT_USD_FEED, USAT_HEARTBEAT, USAT_PEG_BPS);
        assertEq(
            keccak256(abi.encode(ConfigReader.readAssetLabels(vm, CHAIN_ID, "USAT"))),
            keccak256(abi.encode(_tetherLabels())),
            "USAT labels"
        );
        _assertConfigAsset("USAT_MerklWrapped", USAT_MERKL_WRAPPED, USAT_USD_FEED, USAT_HEARTBEAT, USAT_PEG_BPS);
        assertEq(
            keccak256(abi.encode(ConfigReader.readAssetLabels(vm, CHAIN_ID, "USAT_MerklWrapped"))),
            keccak256(abi.encode(_wrapperLabels())),
            "USAT_MerklWrapped labels"
        );
        _assertConfigAdapter("AaveV3InstancesMeta", v3Instances);
        _assertConfigAdapter("AaveV4SpokesMeta", v4Instances);
        assertTrue(ConfigReader.isAdapterEnabled(vm, CHAIN_ID, "balanceAdapters", "MerklRewards"), "04 would skip it");
        assertTrue(
            ConfigReader.isAdapterEnabled(vm, CHAIN_ID, "navBalanceAdapters", "MerklRewards"), "06 would skip it"
        );
        assertEq(
            vm.parseAddress(
                ConfigReader.readAdapterParam(vm, CHAIN_ID, "balanceAdapters", "MerklRewards", "distributor")
            ),
            MERKL_DISTRIBUTOR,
            "MerklRewards distributor"
        );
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
        assertTrue(n.isAssetRegistered(USAT), "USAT not registered");
        assertEq(n.getPriceFeedCount(USAT), 1, "USAT feed count");
        IPrices.PriceFeedConfig memory sf = n.getPriceFeedAt(USAT, 0);
        assertEq(sf.priceFeed, USAT_USD_FEED, "USAT feed");
        assertEq(sf.chainlinkHeartbeat, USAT_HEARTBEAT, "USAT heartbeat");
        assertTrue(sf.priceType == IPrices.PriceType.Chainlink, "USAT feed type");
        assertEq(n.getAssetPricing(USAT).pegToleranceBps, USAT_PEG_BPS, "USAT peg tolerance");
        assertEq(n.getAssetPricing(USAT).divergenceToleranceBps, 0, "USAT has no monitor tolerance");
        (, AccrualKind usatAccrual) = IAssetKindRegistry(akr).getAssetKind(USAT);
        assertTrue(usatAccrual == AccrualKind.None, "USAT accrual kind");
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
        assertTrue(n.isAssetRegistered(USAT_MERKL_WRAPPED), "Merkl-wrapped USAT not registered");
        assertEq(n.getPriceFeedCount(USAT_MERKL_WRAPPED), 1, "wrapper feed count");
        IPrices.PriceFeedConfig memory wf = n.getPriceFeedAt(USAT_MERKL_WRAPPED, 0);
        assertEq(wf.priceFeed, USAT_USD_FEED, "wrapper feed");
        assertEq(wf.chainlinkHeartbeat, USAT_HEARTBEAT, "wrapper heartbeat");
        assertTrue(wf.priceType == IPrices.PriceType.Chainlink, "wrapper feed type");
        assertEq(n.getAssetPricing(USAT_MERKL_WRAPPED).pegToleranceBps, USAT_PEG_BPS, "wrapper peg tolerance");
        assertEq(n.getAssetPricing(USAT_MERKL_WRAPPED).divergenceToleranceBps, 0, "wrapper has no monitor tolerance");
        (, AccrualKind wrapperAccrual) = IAssetKindRegistry(akr).getAssetKind(USAT_MERKL_WRAPPED);
        assertTrue(wrapperAccrual == AccrualKind.None, "wrapper accrual kind");
        assertTrue(n.isAdapterRegistered(MERKL_REWARDS), "MerklRewards not registered");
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

    /// @dev A Safe holding only native USAT counts zero before the batch and its USAT at the USAT/USD price after,
    ///      through the ERC20 default adapter, with no stale or irregular flag.
    function testUsatHolderIsValued() public {
        assertEq(USAT_HOLDER.balance, 0, "fixture moved");
        assertEq(IERC20(USDT).balanceOf(USAT_HOLDER), 0, "fixture moved");
        assertEq(_positions(USAT_HOLDER).length, 0, "USAT counted before the batch");
        assertEq(INAVCalculator(nav).getAccountNav(USAT_HOLDER, address(0)).value, 0, "NAV not zero before the batch");

        _applyAsTimelock();

        uint256 held = IERC20(USAT).balanceOf(USAT_HOLDER);
        assertEq(held, 113_313_579_080, "fixture moved");
        INAVCalculator.Position[] memory ps = _positions(USAT_HOLDER);
        assertEq(ps.length, 1, "one USAT wallet leg");
        assertEq(ps[0].balanceAsset.asset, USAT, "leg is not USAT");
        assertEq(ps[0].amount, held, "USAT balance");
        assertFalse(ps[0].isDebt, "USAT leg is debt");
        assertFalse(ps[0].stale, "USAT price stale at the fork block");
        assertEq(ps[0].price, _feedAnswer(USAT_USD_FEED), "USAT not at the USAT/USD answer");
        _assertNavValue(USAT_HOLDER, 0);
        _assertNavClean(USAT_HOLDER);
    }

    function _feedAnswer(address feed) internal view returns (int256 answer) {
        (, answer,,,) = AggregatorV3Interface(feed).latestRoundData();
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
        assertFalse(n.isAssetRegistered(USAT), "USAT already registered");
        assertFalse(n.isAssetRegistered(USAT_MERKL_WRAPPED), "Merkl-wrapped USAT already registered");

        _applyAsTimelock();

        assertEq(n.getAssetCount(), assetsBefore + 3, "only USDt, USAT and the Merkl-wrapped USAT are added");
        assertTrue(n.isAssetRegistered(NATIVE), "native registration changed");
        assertEq(n.getPriceFeedCount(NATIVE), 1, "native gains exactly one feed");
        assertTrue(IAssetKindRegistry(akr).isClassified(NATIVE), "native not classified");
        assertEq(address(n.assetKindRegistry()), akrBefore, "AssetKindRegistry pointer changed");

        address[] memory adaptersAfter = n.getAllAdapters();
        assertEq(adaptersAfter.length, adaptersBefore.length + 3, "only the two meta-adapters and Merkl are added");
        for (uint256 i; i < adaptersBefore.length; ++i) {
            assertEq(adaptersAfter[i], adaptersBefore[i], "existing adapter moved");
        }
        assertEq(adaptersAfter[adaptersBefore.length], V3_META);
        assertEq(adaptersAfter[adaptersBefore.length + 1], V4_META);
        assertEq(adaptersAfter[adaptersBefore.length + 2], MERKL_REWARDS);

        assertTrue(n.hasRole(DEFAULT_ADMIN, timelock), "timelock lost admin");
        assertTrue(n.hasRole(MANAGER, timelock), "timelock lost MANAGER");
        assertTrue(n.hasRole(MANAGER, akr), "AssetKindRegistry lost MANAGER");
        assertFalse(n.hasRole(MANAGER, deployer), "deployer EOA gained MANAGER");
        assertFalse(n.hasRole(MANAGER, securityCouncil), "SC gained MANAGER");
    }

    // ─── Merkl rewards ────────────────────────────────────────────────────────────────────────────────────────────

    /// @dev At MERKL_FORK_BLOCK root MERKL_ROOT is live and V4_MAIN_HOLDER, a USDt lender on the Main spoke, has
    ///      MERKL_CUMULATIVE wrapped-USAT units in it from one campaign, none claimed. The proof is the Merkl API's for
    ///      that root (GET /v4/users/{user}/rewards?chainId=43114).
    uint256 internal constant MERKL_FORK_BLOCK = 103_295_048;
    bytes32 internal constant MERKL_ROOT = 0xacdcd1e9518ce9311657e39e349a2e16994cbe5caf2190453e205a77dd9fd7f5;
    bytes32 internal constant MERKL_CAMPAIGN = 0x9f5c373c6dedfbcbc5586dd90b2fff459e4175df4c34e02f2e13f2a3ca05ab7a;
    uint256 internal constant MERKL_CUMULATIVE = 556_292_388;

    function _merklAllocation() internal pure returns (MerklRewardsAttestedBalanceAdapter.Allocation[] memory allocs) {
        bytes32[] memory p = new bytes32[](15);
        p[0] = 0xed70cfe85d06be78bd91e4ceedbfc3e85c0ba734c1f8af74a2dd559e32178ec1;
        p[1] = 0x03365186589c3f34974c0be626ce6759db8fabbff81309482df1b3b44a5f4458;
        p[2] = 0xc69a80196c1ae818f19fc7d154e24f840742f92e281a9a428797f8cb21fb2759;
        p[3] = 0x47b21e98266a9a969c08f11a02b7548d7c2eea2fb28b632889f3bbea9121e720;
        p[4] = 0x1b2d3e4ce0705d635cae47c82274951766153a2c4631579c53702aaf7dab8449;
        p[5] = 0x9e70f2bde9c7e7446be95b6f93f52049048c13f5a59076c175d9c8bdddcbf7eb;
        p[6] = 0x53a1254bc0cef6d3b708649352d929e7000617084381d27cefd3f35a9c95deda;
        p[7] = 0x13051d9ee40ba314f6b6b705d39293dd970ba3c6a2e08793f9fe19addc99c14c;
        p[8] = 0x34398aa76939375dd9ccfe522ac8bc044bcd4fd53663a573629ec797c249e2bd;
        p[9] = 0xbf8d19cb3b7f7f06626f7797b7b15013ae99611fc1e696b36194671cc22da6af;
        p[10] = 0xfa98116d4b251a8a69d9b44179dffc54c60d257f7257493c4fee93aab47d9e23;
        p[11] = 0xf59cb9086934a2d0a7fd610349f27d5d9aa9bd5227d79214bd5fd6e5275dfde0;
        p[12] = 0x9534116381ed985206bdfa29ef39880dc2d7a339b4bf5c03de3ea1ea2fe3b681;
        p[13] = 0x3790e7164238e693143d957ec4c72b5a338e1d625f440f985fe4fd2569edca9e;
        p[14] = 0x3907f40625537b36af431db1cc2afb6f8e9b26b86c98989fc13358021f89cf89;
        MerklRewardsAttestedBalanceAdapter.CampaignShare[] memory c =
            new MerklRewardsAttestedBalanceAdapter.CampaignShare[](1);
        c[0] = MerklRewardsAttestedBalanceAdapter.CampaignShare({
            campaignId: MERKL_CAMPAIGN, subCampaignId: bytes32(0), cumulativeAmount: MERKL_CUMULATIVE
        });
        allocs = new MerklRewardsAttestedBalanceAdapter.Allocation[](1);
        allocs[0] = MerklRewardsAttestedBalanceAdapter.Allocation({
            token: USAT_MERKL_WRAPPED, cumulativeAmount: MERKL_CUMULATIVE, proof: p, campaigns: c
        });
    }

    function _merklLegs(address account) internal view returns (INAVCalculator.Position[] memory legs) {
        INAVCalculator.Position[] memory ps = _positions(account);
        uint256 n;
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].balanceAdapter == MERKL_REWARDS) n++;
        }
        legs = new INAVCalculator.Position[](n);
        n = 0;
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].balanceAdapter == MERKL_REWARDS) legs[n++] = ps[i];
        }
    }

    /// @dev The admin EOA grants a keeper SUBMITTER_ROLE and the keeper submits the live proof for a USDt lender's
    ///      unclaimed rewards. With the adapter registered but not the wrapper (calls 1 to 8 and 11) the NAV counts
    ///      nothing, because the adapter skips an unregistered reward token; calls 9 and 10 make it count the rewards
    ///      as Merkl-wrapped USAT at the USAT/USD answer, with no stale or irregular flag. A claim then pays the same
    ///      amount of native USAT and leaves no wrapper behind, so the Merkl leg becomes a wallet leg at equal NAV.
    function testUnclaimedMerklUsatRewardsAreValued() public {
        createSelectForkWithCadence(getAlchemyUrl("avax-mainnet"), MERKL_FORK_BLOCK);
        _deployAdapters();
        assertEq(IMerklDistributor(MERKL_DISTRIBUTOR).getMerkleRoot(), MERKL_ROOT, "fixture moved: Merkl root");
        (uint208 claimedAmt,,) = IMerklDistributor(MERKL_DISTRIBUTOR).claimed(V4_MAIN_HOLDER, USAT_MERKL_WRAPPED);
        assertEq(claimedAmt, 0, "fixture moved: rewards claimed");

        MerklRewardsAttestedBalanceAdapter merkl = MerklRewardsAttestedBalanceAdapter(MERKL_REWARDS);
        assertTrue(merkl.hasRole(DEFAULT_ADMIN, KPK_DEPLOYER_EOA), "deployer EOA is not the adapter admin");
        address keeper = makeAddr("merklKeeper");
        MerklRewardsAttestedBalanceAdapter.Allocation[] memory allocs = _merklAllocation();
        // Read before the prank: the getter is itself a call and would consume it.
        bytes32 submitterRole = merkl.SUBMITTER_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, keeper, submitterRole)
        );
        vm.prank(keeper);
        merkl.submitProofs(V4_MAIN_HOLDER, allocs);

        _applyCalls(0, 8);
        _applyCalls(10, 11);
        vm.prank(KPK_DEPLOYER_EOA);
        merkl.grantRole(submitterRole, keeper);
        vm.prank(keeper);
        merkl.submitProofs(V4_MAIN_HOLDER, allocs);
        assertEq(_merklLegs(V4_MAIN_HOLDER).length, 0, "rewards counted in an unregistered wrapper");
        INAVCalculator.NAV memory before = INAVCalculator(nav).getAccountNav(V4_MAIN_HOLDER, address(0));

        _applyCalls(8, 10);

        INAVCalculator.Position[] memory legs = _merklLegs(V4_MAIN_HOLDER);
        assertEq(legs.length, 1, "one Merkl leg");
        assertEq(legs[0].balanceAsset.asset, USAT_MERKL_WRAPPED, "leg is not the Merkl-wrapped USAT");
        assertEq(legs[0].amount, MERKL_CUMULATIVE, "unclaimed rewards");
        assertFalse(legs[0].isDebt, "rewards leg is debt");
        assertFalse(legs[0].stale, "wrapper price stale");
        assertEq(legs[0].price, _feedAnswer(USAT_USD_FEED), "wrapper not at the USAT/USD answer");
        INAVCalculator.NAV memory afterNav = INAVCalculator(nav).getAccountNav(V4_MAIN_HOLDER, address(0));
        int256 expected = int256(MERKL_CUMULATIVE) * legs[0].price * int256(10 ** afterNav.quoteAsset.decimals)
            / int256(10 ** (6 + uint256(legs[0].priceDecimals)));
        assertApproxEqAbs(afterNav.value - before.value, expected, 1, "NAV did not grow by the unclaimed USAT");
        _assertNavClean(V4_MAIN_HOLDER);

        _claimMerkl(V4_MAIN_HOLDER, allocs[0]);

        assertEq(_merklLegs(V4_MAIN_HOLDER).length, 0, "claimed rewards still counted as unclaimed");
        INAVCalculator.NAV memory claimedNav = INAVCalculator(nav).getAccountNav(V4_MAIN_HOLDER, address(0));
        assertApproxEqAbs(claimedNav.value, afterNav.value, 1, "claiming changed the NAV");
    }

    /// @dev Claims `a` as the rewarded account and checks it is paid 1:1 in native USAT and keeps no wrapper.
    function _claimMerkl(address account, MerklRewardsAttestedBalanceAdapter.Allocation memory a) internal {
        address[] memory users = new address[](1);
        users[0] = account;
        address[] memory tokens = new address[](1);
        tokens[0] = a.token;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = a.cumulativeAmount;
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = a.proof;
        uint256 usatBefore = IERC20(USAT).balanceOf(account);
        vm.prank(account);
        IMerklClaim(MERKL_DISTRIBUTOR).claim(users, tokens, amounts, proofs);
        assertEq(IERC20(USAT).balanceOf(account) - usatBefore, a.cumulativeAmount, "claim did not pay USAT 1:1");
        assertEq(IERC20(a.token).balanceOf(account), 0, "claim left wrapper tokens");
    }
}
