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

/// @notice Onboards USDt and the Aave V3/V4 meta-adapters on the live Avalanche NAV, the way the Security Council
///         batch does: the timelock calls are built from nav-config (as RegisterAssets + 06_Configure plan them), the
///         adapters are CREATE2-deployed as 04 deploys them, and the batch runs through the real timelock.
contract AvalancheUsdtAaveForkTest is TestEnvConfigurator {
    uint256 internal constant CHAIN_ID = 43114;
    uint256 internal constant FORK_BLOCK = 103_193_600;

    /// @dev The salt and op id of the SC batch B payload (scheduleBatch on the Avalanche timelock).
    bytes32 internal constant SALT = keccak256("avax-usdt-aave-nav-v1");
    bytes32 internal constant EXPECTED_OP_ID = 0x596c78d5f93c455b67e6b538d0738d720ed03c53203c982cfda1f7c5e198dd5d;

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 internal constant MANAGER = keccak256("MANAGER");
    bytes32 internal constant DEFAULT_ADMIN = bytes32(0);

    /// @dev Real holders at FORK_BLOCK; each holds USDt positions only in the instance it exercises.
    address internal constant V3_HOLDER = 0x00720d6FA0a17923feb81AeE5a5eEcf9df17052D;
    address internal constant V3_AUSDT = 0x6ab707Aca953eDAeFBc4fD23bA73294241490620;
    address internal constant V4_MAIN_HOLDER = 0x7E913f3416e79ADfF21918d9006A5600A22a2e44;
    uint256 internal constant V4_MAIN_USDT_RESERVE = 3;
    address internal constant V4_FOREX_HOLDER = 0xD7d005840E80926E6bFeA9467ed811A56Bd8a0d1;
    uint256 internal constant V4_FOREX_USDT_RESERVE = 2;

    address internal nav;
    address internal timelock;
    address internal securityCouncil;
    address internal deployer;
    address internal usdt;
    address internal v3Meta;
    address internal v4Meta;
    bytes32[] internal v3Instances;
    bytes32[] internal v4Instances;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("avax-mainnet"), FORK_BLOCK);
        assertEq(block.chainid, CHAIN_ID, "not an Avalanche fork");

        nav = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "NAVCalculatorProxy");
        timelock = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "TimelockController");
        ConfigReader.ChainConfig memory cc = ConfigReader.readChainConfig(vm, CHAIN_ID);
        securityCouncil = cc.securityCouncil;
        deployer = cc.manager;
        usdt = vm.parseAddress(ConfigReader.readAssetAddress(vm, CHAIN_ID, "USDT"));

        v3Meta = _deployLikeScript04(
            type(AaveV3InstancesMetaBalanceAdapter).creationCode,
            "AaveV3InstancesMetaBalanceAdapter",
            DeploySalts.AAVE_V3_INSTANCES_META
        );
        v4Meta = _deployLikeScript04(
            type(AaveV4SpokesMetaBalanceAdapter).creationCode,
            "AaveV4SpokesMetaBalanceAdapter",
            DeploySalts.AAVE_V4_SPOKES_META
        );
        v3Instances = _metaInstances("AaveV3InstancesMeta");
        v4Instances = _metaInstances("AaveV4SpokesMeta");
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

    function _metaInstances(string memory adapterName) internal view returns (bytes32[] memory inst) {
        address[] memory addrs =
            ConfigReader.readAdapterAddressArray(vm, CHAIN_ID, "navMetaBalanceAdapters", adapterName, "instances");
        inst = new bytes32[](addrs.length);
        for (uint256 i; i < addrs.length; ++i) {
            inst[i] = bytes32(uint256(uint160(addrs[i])));
        }
    }

    /// @dev The MANAGER calls in the order RegisterAssets then 06_Configure emit them for this config. 06's
    ///      `_ensureManager` grant to the deployer EOA is not part of the batch: the NAV's MANAGER is the timelock.
    function _batch() internal view returns (address[] memory targets, uint256[] memory values, bytes[] memory data) {
        assertEq(ConfigReader.getAssetSymbols(vm, CHAIN_ID).length, 1, "batch covers USDT only");
        assertEq(ConfigReader.assetFeedCount(vm, CHAIN_ID, "USDT"), 1, "batch covers one feed");
        (IPrices.PriceType pt, bool validType) = ConfigReader.readAssetFeedPriceType(vm, CHAIN_ID, "USDT", 0);
        require(validType, "feed type");
        (AccrualKind accrual, bool validAccrual) = ConfigReader.readAssetAccrualKind(vm, CHAIN_ID, "USDT");
        require(validAccrual, "accrual kind");
        address feed = vm.parseAddress(ConfigReader.readAssetFeedAddress(vm, CHAIN_ID, "USDT", 0));
        uint256 heartbeat = vm.parseUint(ConfigReader.readAssetFeedHeartbeat(vm, CHAIN_ID, "USDT", 0));
        uint256 pegBps = ConfigReader.readAssetPegToleranceBps(vm, CHAIN_ID, "USDT");

        targets = new address[](4);
        values = new uint256[](4);
        data = new bytes[](4);
        targets[0] = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "AssetKindRegistry");
        data[0] = abi.encodeCall(
            IAssetKindRegistry.registerAsset,
            (usdt, feed, pt, heartbeat, accrual, ConfigReader.readAssetLabels(vm, CHAIN_ID, "USDT"))
        );
        targets[1] = nav;
        data[1] = abi.encodeCall(NAVCalculator.setPegTolerance, (usdt, uint32(pegBps)));
        targets[2] = nav;
        data[2] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (v3Meta, v3Instances));
        targets[3] = nav;
        data[3] = abi.encodeCall(NAVCalculator.addMetaBalanceAdapter, (v4Meta, v4Instances));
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
            assertEq(ps[i].balanceAsset.asset, usdt, "adapter leg is not USDt");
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

    // ─── tests ────────────────────────────────────────────────────────────────────────────────────────────────────

    function testBatchMatchesPayloadOpId() public view {
        (address[] memory targets, uint256[] memory values, bytes[] memory data) = _batch();
        bytes32 local = keccak256(abi.encode(targets, values, data, bytes32(0), SALT));
        bytes32 onchain = ITimelockBatch(timelock).hashOperationBatch(targets, values, data, bytes32(0), SALT);
        assertEq(local, onchain, "local and onchain op id differ");
        assertEq(onchain, EXPECTED_OP_ID, "batch drifted from the SC payload: rebuild it");
        assertEq(ITimelockBatch(timelock).getTimestamp(onchain), 0, "op id already scheduled");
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
        assertTrue(n.isAssetRegistered(usdt), "USDt not registered");
        assertTrue(n.isAdapterRegistered(v3Meta), "AaveV3InstancesMeta not registered");
        assertTrue(n.isAdapterRegistered(v4Meta), "AaveV4SpokesMeta not registered");
        assertEq(keccak256(abi.encode(n.getMetaInstances(v3Meta))), keccak256(abi.encode(v3Instances)));
        assertEq(keccak256(abi.encode(n.getMetaInstances(v4Meta))), keccak256(abi.encode(v4Instances)));
    }

    function testAaveV3UsdtSupplyIsValued() public {
        assertEq(_positions(V3_HOLDER).length, 0, "aUSDt counted before the batch");
        _applyAsTimelock();
        uint256 supplied = IERC20(V3_AUSDT).balanceOf(V3_HOLDER);
        assertEq(supplied, 1_453_113_695_238, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V3_HOLDER, v3Meta);
        assertEq(legs, 1, "one supply leg");
        assertEq(net, int256(supplied), "aUSDt balance");
        _assertNavIsUsdt(V3_HOLDER, int256(supplied));
    }

    function testAaveV4MainSpokeUsdtSupplyIsValued() public {
        _applyAsTimelock();
        address spoke = address(uint160(uint256(v4Instances[0])));
        uint256 supplied = IAaveV4SpokeView(spoke).getUserSuppliedAssets(V4_MAIN_USDT_RESERVE, V4_MAIN_HOLDER);
        assertEq(supplied, 2_338_619_353_045, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V4_MAIN_HOLDER, v4Meta);
        assertEq(legs, 1, "one supply leg");
        assertEq(net, int256(supplied), "Main spoke supply");
        _assertNavIsUsdt(V4_MAIN_HOLDER, int256(supplied));
    }

    function testAaveV4ForexSpokeUsdtSupplyAndDebtAreValued() public {
        _applyAsTimelock();
        address spoke = address(uint160(uint256(v4Instances[1])));
        uint256 supplied = IAaveV4SpokeView(spoke).getUserSuppliedAssets(V4_FOREX_USDT_RESERVE, V4_FOREX_HOLDER);
        uint256 debt = IAaveV4SpokeView(spoke).getUserTotalDebt(V4_FOREX_USDT_RESERVE, V4_FOREX_HOLDER);
        assertEq(supplied, 6_231_983_002, "fixture moved");
        assertEq(debt, 5_048_766_666, "fixture moved");
        (int256 net, uint256 legs) = _adapterUsdt(V4_FOREX_HOLDER, v4Meta);
        assertEq(legs, 2, "supply and debt legs");
        assertEq(net, int256(supplied) - int256(debt), "Forex spoke supply minus debt");
        uint256 wallet = IERC20(usdt).balanceOf(V4_FOREX_HOLDER);
        _assertNavIsUsdt(V4_FOREX_HOLDER, net + int256(wallet));
    }

    /// @dev NAV in USD equals the USDt amount (6 dp) at the NAV's own USDt price, within one unit of rounding per leg.
    function _assertNavIsUsdt(address account, int256 usdtAmount) internal view {
        (int256 price, uint8 pd) = _usdtPrice(account);
        INAVCalculator.NAV memory v = INAVCalculator(nav).getAccountNav(account, address(0));
        int256 expected = usdtAmount * price * int256(10 ** v.quoteAsset.decimals) / int256(10 ** (6 + uint256(pd)));
        assertApproxEqAbs(v.value, expected, 3, "NAV is not the USDt amount at the USDt price");
    }

    function _usdtPrice(address account) internal view returns (int256 price, uint8 pd) {
        INAVCalculator.Position[] memory ps = _positions(account);
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].balanceAsset.asset == usdt) return (ps[i].price, ps[i].priceDecimals);
        }
        revert("no USDt position");
    }

    function testNothingAlreadyRegisteredChanges() public {
        NAVCalculator n = NAVCalculator(nav);
        address[] memory adaptersBefore = n.getAllAdapters();
        uint256 assetsBefore = n.getAssetCount();
        bool nativeBefore = n.isAssetRegistered(NATIVE);
        uint256 nativeFeedsBefore = n.getPriceFeedCount(NATIVE);
        address akrBefore = address(n.assetKindRegistry());
        address akr = ConfigReader.readDeployedAddress(vm, CHAIN_ID, "AssetKindRegistry");
        assertFalse(n.isAssetRegistered(usdt), "USDt already registered");

        _applyAsTimelock();

        assertEq(n.getAssetCount(), assetsBefore + 1, "only USDt is added");
        assertEq(n.isAssetRegistered(NATIVE), nativeBefore, "native registration changed");
        assertEq(n.getPriceFeedCount(NATIVE), nativeFeedsBefore, "native feeds changed");
        assertEq(address(n.assetKindRegistry()), akrBefore, "AssetKindRegistry pointer changed");

        address[] memory adaptersAfter = n.getAllAdapters();
        assertEq(adaptersAfter.length, adaptersBefore.length + 2, "only the two meta-adapters are added");
        for (uint256 i; i < adaptersBefore.length; ++i) {
            assertEq(adaptersAfter[i], adaptersBefore[i], "existing adapter moved");
        }
        assertEq(adaptersAfter[adaptersBefore.length], v3Meta);
        assertEq(adaptersAfter[adaptersBefore.length + 1], v4Meta);

        assertTrue(n.hasRole(DEFAULT_ADMIN, timelock), "timelock lost admin");
        assertTrue(n.hasRole(MANAGER, timelock), "timelock lost MANAGER");
        assertTrue(n.hasRole(MANAGER, akr), "AssetKindRegistry lost MANAGER");
        assertFalse(n.hasRole(MANAGER, deployer), "deployer EOA gained MANAGER");
        assertFalse(n.hasRole(MANAGER, securityCouncil), "SC gained MANAGER");
    }
}
