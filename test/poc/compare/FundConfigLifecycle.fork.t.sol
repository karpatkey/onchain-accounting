// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {EtherFiWithdrawalQueueModule, IEtherFiRequestNFT} from "poc/fundconfig/modules/EtherFiWithdrawalQueueModule.sol";
import {EtherFiFundConfigAction} from "poc/fundconfig/modules/EtherFiFundConfigAction.sol";
import {IPositionModule} from "poc/fundconfig/IPositionModule.sol";
import {IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {ConditionFlat} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {ICoordinatePositionModule} from "poc/fundconfig/modules/EtherFiWithdrawalQueueModule.sol";
import {WalletTokenModule} from "poc/fundconfig/modules/WalletTokenModule.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {
    EtherFiWithdrawalQueueAssistedBalanceAdapter
} from "src/balances/AssistedBalanceAdapters/EtherFiWithdrawalQueueAssistedBalanceAdapter.sol";

contract CapacityPositionModule is ICoordinatePositionModule {
    bytes32 private immutable _id;
    bool public readFails;
    bool public dead;
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    constructor(bytes32 id_) { _id = id_; }
    function setDead(bool value) external { dead = value; }
    error MockCoordinateReadFailed();
    function setReadFails(bool value) external { readFails = value; }
    function moduleId() external view returns (bytes32) { return _id; }
    function validate(bytes32) external pure {}
    function permissions(bytes32) external pure returns (PermissionLeaf[] memory out) { out = new PermissionLeaf[](0); }
    function accounting(bytes32) external pure returns (Accounting memory) {
        return Accounting(address(0), false, bytes32(0), address(0), LegFilter.Both);
    }
    function hasHolding(bytes32, address) external pure returns (bool) { return false; }
    function assets(bytes32) external pure returns (address[] memory out) { out = new address[](1); out[0] = NATIVE; }
    function receipts(bytes32) external pure returns (address[] memory) { return new address[](0); }
    function leanKind() external pure returns (uint8) { return 6; }
    function coordinateValue(bytes32, address) external pure returns (uint256) { return 1 ether; }
    function coordinateIsDead(bytes32, address) external view returns (bool) {
        if (readFails) revert MockCoordinateReadFailed();
        return dead;
    }
    function validateCoordinate(bytes32, address) external pure {}
    function canonicalNamespace() external pure returns (bytes32) { return keccak256("lifecycle-capacity-collection"); }
}

interface ILifecyclePool {
    function requestWithdraw(address recipient, uint256 amount) external returns (uint256);
}
interface IRequestNft {
    function ownerOf(uint256 id) external view returns (address);
}
interface IERC721Lifecycle {
    function transferFrom(address from, address to, uint256 tokenId) external;
}

contract LifecycleNavMock {
    function getPriceFeeds(address) external pure returns (IPrices.PriceFeedConfig[] memory feeds) {
        feeds = new IPrices.PriceFeedConfig[](1);
        feeds[0] = IPrices.PriceFeedConfig({
            priceFeed: address(0x10001),
            decimals: 8,
            priceType: IPrices.PriceType.Chainlink,
            chainlinkHeartbeat: 1 days
        });
    }

    function getMonitorFeeds(address) external pure returns (IPrices.PriceFeedConfig[] memory feeds) {
        feeds = new IPrices.PriceFeedConfig[](1);
        feeds[0] = IPrices.PriceFeedConfig({
            priceFeed: address(0x10002),
            decimals: 8,
            priceType: IPrices.PriceType.Chainlink,
            chainlinkHeartbeat: 1 days
        });
    }

    function getAssetPricing(address) external pure returns (IPrices.AssetPricing memory pricing) {
        pricing.divergenceToleranceBps = 100;
    }
}
contract LifecycleSafe {
    function delegateRequest(address wrapper, uint256 amount) external returns (uint256 id) {
        (bool ok, bytes memory ret) = wrapper.delegatecall(abi.encodeWithSignature("requestWithdraw(uint256)", amount));
        if (!ok) assembly { revert(add(ret, 0x20), mload(ret)) }
        return abi.decode(ret, (uint256));
    }
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool success)
    {
        if (operation == 1) (success,) = to.delegatecall(data);
        else (success,) = to.call{value: value}(data);
    }
    function directRequest(address token, address pool, uint256 amount) external returns (uint256) {
        IERC20(token).approve(pool, amount);
        return ILifecyclePool(pool).requestWithdraw(address(this), amount);
    }
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
    receive() external payable {}
    function record(address fundConfig, bytes32 moduleId, bytes32 instance) external {
        IFundCoordinateRecorder(fundConfig).recordCoordinate(moduleId, instance);
    }

}
interface IFundCoordinateRecorder { function recordCoordinate(bytes32 moduleId, bytes32 instance) external; }


/// @notice Mainnet ether.fi lifecycle coverage at the same pinned block as the lean-reader comparison.
contract FundConfigLifecycleForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_548_683;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant REQUEST_NFT = 0x7d5706f6ef3F89B3951E23e557CDFBC3239D4E2c;
    address internal constant POOL = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address internal constant EETH = 0x35fA164735182de50811E8e2E824cFb9B6118ac2;
    address internal constant EETH_WHALE = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address internal constant FINALIZED_HOLDER = 0xcFFab3dFdCa60d838512c41a772e799b71dF1Af4;
    uint256 internal constant FINALIZED_TOKEN_ID = 80_154;
    uint256 internal constant CLAIM_FORK_BLOCK = 25_410_000;
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    bytes32 internal constant MODULE_ID = keccak256("etherfi-withdrawal-coordinate");
    bytes32 internal constant WALLET_MODULE_ID = keccak256("lifecycle-wallet-token");
    bytes32 internal constant ROLE_KEY = keccak256("lifecycle");

    LifecycleSafe internal safe;
    ModuleRegistry internal registry;
    FundConfig internal config;
    EtherFiWithdrawalQueueModule internal module;
    EtherFiFundConfigAction internal action;
    uint256 internal salt;
    address internal curator;
    uint256 internal constant REQUEST_AMOUNT = 1e17;
    bytes32 internal constant MOCK_MODULE_A = keccak256("lifecycle-cap-a");
    bytes32 internal constant MOCK_MODULE_B = keccak256("lifecycle-cap-b");
    CapacityPositionModule internal capA;
    WalletTokenModule internal walletTokens;
    CapacityPositionModule internal capB;


    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), FORK_BLOCK);
        _setUpFund();
    }

    function _setUpFund() internal {
        _setUpFund(INAVCalculator(NAV));
    }

    function _setUpFund(INAVCalculator nav_) internal {
        curator = address(this);
        safe = new LifecycleSafe();
        registry = new ModuleRegistry(address(this));
        config = new FundConfig(
            registry, nav_, IModuleProxyFactory(MODULE_FACTORY), ROLES_MASTERCOPY,
            address(safe), curator, ROLE_KEY, ++salt
        );
        action = new EtherFiFundConfigAction(POOL, EETH, REQUEST_NFT, address(config), MODULE_ID);
        module = new EtherFiWithdrawalQueueModule(REQUEST_NFT, POOL, address(action), EETH);
        registry.register(IPositionModule(address(module)));
        walletTokens = new WalletTokenModule(WALLET_MODULE_ID);
        registry.register(IPositionModule(address(walletTokens)));
        capA = new CapacityPositionModule(MOCK_MODULE_A);
        capB = new CapacityPositionModule(MOCK_MODULE_B);
        registry.register(IPositionModule(address(capA)));
        registry.register(IPositionModule(address(capB)));
        vm.prank(EETH_WHALE);
        IERC20(EETH).transfer(address(safe), REQUEST_AMOUNT * 4);
        config.addPosition(WALLET_MODULE_ID, bytes32(uint256(uint160(NATIVE_ETH))));
        config.setCoordinateModule(MODULE_ID, true);
        config.setCoordinateModule(MOCK_MODULE_A, true);
        config.setCoordinateModule(MOCK_MODULE_B, true);
    }

    function test_wrapperCreatesAndRecordsRequestAtomically() public {
        uint256 id = safe.delegateRequest(address(action), REQUEST_AMOUNT);
        assertEq(IRequestNft(REQUEST_NFT).ownerOf(id), address(safe));
        FundConfig.Declared[] memory ps = config.positions();
        // positions()[0] is the wallet-only ETH declaration setUp makes; the ticket is recorded after it.
        assertEq(ps.length, 2);
        assertEq(ps[1].moduleId, MODULE_ID);
        assertEq(uint256(ps[1].instance), id);
    }

    function test_directRequestIsNotRecordedAndKeeperCanFileIt() public {
        uint256 id = safe.directRequest(EETH, POOL, REQUEST_AMOUNT);
        // Setup declares the wallet-only ETH position; the directly created ticket is not recorded yet.
        assertEq(config.positions().length, 1);
        address keeper = makeAddr("keeper");
        config.setCoordinateSubmitter(keeper, true);
        vm.prank(keeper);
        config.submitFor(MODULE_ID, bytes32(id));
        assertEq(config.positions().length, 2);
    }

    function test_liveRequestCannotBeRemovedPermissionlessly() public {
        uint256 id = safe.delegateRequest(address(action), REQUEST_AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.CoordinateStillLive.selector, MODULE_ID, bytes32(id)));
        config.removeDeadCoordinate(MODULE_ID, bytes32(id));
    }

    function test_fundNavLeanIncludesLiveRequest() public {
        uint256 id = safe.delegateRequest(address(action), REQUEST_AMOUNT);
        EtherFiWithdrawalQueueAssistedBalanceAdapter adapter = new EtherFiWithdrawalQueueAssistedBalanceAdapter(
            REQUEST_NFT, POOL, NATIVE_ETH, NAV, address(this)
        );
        vm.prank(address(safe));
        adapter.submit(id);
        INAVCalculator.PositionBalance[] memory balances = adapter.getAdapterPositions(address(safe), address(0));
        console2.log("safe ETH balance", address(safe).balance);
        console2.log("module request value", module.coordinateValue(bytes32(id), address(safe)));
        console2.log("adapter request value", balances[0].amount);
        uint256 gasBefore = gasleft();
        int256 nav = config.fundNavLean(NATIVE_ETH, 18);
        uint256 gasUsed = gasBefore - gasleft();
        console2.log("fundNavLean gas, one-ticket fund (whole read)", gasUsed);
        assertApproxEqAbs(uint256(nav), balances[0].amount + address(safe).balance, 10);
        assertApproxEqAbs(uint256(nav) - address(safe).balance, balances[0].amount, 10);
    }

    /// Lean value of the Safe's ETH plus one ticket. Bound 1 wei: each leg floors once in USD (sub-wei in ETH at
    /// ETH's price) and the conversion back to ETH floors once.
    function _assertTicketNav(uint256 id) internal view {
        uint256 expected = module.coordinateValue(bytes32(id), address(safe)) + address(safe).balance;
        assertApproxEqAbs(uint256(config.fundNavLean(NATIVE_ETH, 18)), expected, 1);
    }

    /// An outsider mints a real ether.fi ticket straight to the fund Safe. The read neither counts it nor reverts
    /// (blocking on unrecorded tickets let anyone freeze settlement); once a keeper files it, it is counted.
    function test_giftedRealTicketIgnoredUntilFiled() public {
        uint256 before = uint256(config.fundNavLean(NATIVE_ETH, 18));
        address outsider = makeAddr("ticket gifter");
        vm.prank(EETH_WHALE);
        IERC20(EETH).transfer(outsider, REQUEST_AMOUNT);
        vm.startPrank(outsider);
        IERC20(EETH).approve(POOL, REQUEST_AMOUNT);
        uint256 id = ILifecyclePool(POOL).requestWithdraw(address(safe), REQUEST_AMOUNT);
        vm.stopPrank();
        assertEq(IRequestNft(REQUEST_NFT).ownerOf(id), address(safe), "the Safe owns the gifted ticket");
        assertEq(uint256(config.fundNavLean(NATIVE_ETH, 18)), before, "unfiled gift is not counted and does not revert");
        address keeper = makeAddr("filing keeper");
        config.setCoordinateSubmitter(keeper, true);
        vm.prank(keeper);
        config.submitFor(MODULE_ID, bytes32(id));
        _assertTicketNav(id);
    }

    /// ether.fi can invalidate a request and later revalidate it; an owned invalid request must not read as zero.
    function test_ownedInvalidTicketRevertsUntilRevalidated() public {
        uint256 id = safe.delegateRequest(address(action), REQUEST_AMOUNT);
        // Mocked: invalidation needs ether.fi's admin; the module's reaction to the flag is what is under test.
        vm.mockCall(REQUEST_NFT, abi.encodeWithSelector(IEtherFiRequestNFT.isValid.selector, id), abi.encode(false));
        vm.expectRevert(abi.encodeWithSelector(EtherFiWithdrawalQueueModule.InvalidOwnedRequest.selector, id));
        config.fundNavLean(NATIVE_ETH, 18);
        vm.clearMockedCalls();
        _assertTicketNav(id);
    }
    function test_replacePositionPreservesNavAndDeprecatedModulesRemainReadable() public {
        config.addPosition(MOCK_MODULE_A, bytes32(uint256(1)));
        int256 beforeNav = config.fundNavLean(NATIVE_ETH, 18);
        assertGt(beforeNav, 0);
        config.replacePosition(MOCK_MODULE_A, bytes32(uint256(1)), MOCK_MODULE_B, bytes32(uint256(1)));
        int256 afterNav = config.fundNavLean(NATIVE_ETH, 18);
        assertGt(afterNav, 0);
        assertEq(afterNav, beforeNav);
        registry.setDeprecated(MOCK_MODULE_B, true);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.DeprecatedModule.selector, MOCK_MODULE_B));
        config.addPosition(MOCK_MODULE_B, bytes32(uint256(3)));
        assertEq(config.fundNavLean(NATIVE_ETH, 18), beforeNav);
    }
    function test_keeperCannotConsumeOwnerReservedCapacity() public {
        address keeper = makeAddr("capacity-keeper");
        config.setCoordinateSubmitter(keeper, true);
        for (uint256 i; i < config.MAX_COORDINATES() - config.OWNER_COORDINATE_RESERVE(); ++i) {
            vm.prank(keeper);
            config.submitFor(MOCK_MODULE_A, bytes32(i + 1));
        }
        vm.prank(keeper);
        vm.expectRevert(FundConfig.CoordinateCapExceeded.selector);
        config.submitFor(MOCK_MODULE_A, bytes32(uint256(225)));
        for (uint256 i; i < config.OWNER_COORDINATE_RESERVE(); ++i) {
            safe.record(address(config), MOCK_MODULE_A, bytes32(i + 1000));
        }
        assertEq(config.coordinateCount(), config.MAX_COORDINATES());
        vm.expectRevert(FundConfig.CoordinateCapExceeded.selector);
        safe.record(address(config), MOCK_MODULE_A, bytes32(uint256(2000)));
    }
    function test_wrapperRevertsProtocolActionWhenRegistrationFails() public {
        registry.setDeprecated(MODULE_ID, true);
        uint256 beforeBalance = IERC20(EETH).balanceOf(address(safe));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.DeprecatedModule.selector, MODULE_ID));
        safe.delegateRequest(address(action), REQUEST_AMOUNT);
        assertEq(IERC20(EETH).balanceOf(address(safe)), beforeBalance);
    }
    function test_anyoneRemovesOnlyAfterCoordinateIsProvenDead() public {
        config.addPosition(MOCK_MODULE_A, bytes32(uint256(1)));
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(FundConfig.CoordinateStillLive.selector, MOCK_MODULE_A, bytes32(uint256(1)))
        );
        config.removeDeadCoordinate(MOCK_MODULE_A, bytes32(uint256(1)));
        capA.setReadFails(true);
        vm.expectRevert(abi.encodeWithSelector(CapacityPositionModule.MockCoordinateReadFailed.selector));
        config.removeDeadCoordinate(MOCK_MODULE_A, bytes32(uint256(1)));
        assertEq(config.coordinateCount(), 1);
        capA.setReadFails(false);
        capA.setDead(true);
        vm.prank(stranger);
        config.removeDeadCoordinate(MOCK_MODULE_A, bytes32(uint256(1)));
        assertEq(config.coordinateCount(), 0);
    }
    function test_optInInstallsPersistentRequestAndCleanupPermissions() public {
        PermissionLeaf[] memory leaves = config.permissionSet();
        assertEq(leaves.length, 2);
        assertEq(leaves[0].target, address(action));
        assertEq(leaves[1].target, address(action));
        assertEq(uint32(leaves[0].selector), uint32(bytes4(keccak256("requestWithdraw(uint256)"))));
        assertEq(uint32(leaves[1].selector), uint32(bytes4(keccak256("claimAndCleanup(uint256)"))));
    }
    function test_claimCleanupAndReopenThroughRoles() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), CLAIM_FORK_BLOCK);
        // The NAV proxy is not deployed at CLAIM_FORK_BLOCK; the mock only satisfies feed adoption at setup. No
        // assertion here reads NAV or a price: they check the Roles calls, coordinate bookkeeping and the module's
        // NFT-based `coordinateValue`, all against the real ether.fi contracts.
        LifecycleNavMock navMock = new LifecycleNavMock();
        _setUpFund(INAVCalculator(address(navMock)));
        vm.prank(FINALIZED_HOLDER);
        IERC721Lifecycle(REQUEST_NFT).transferFrom(FINALIZED_HOLDER, address(safe), FINALIZED_TOKEN_ID);
        safe.record(address(config), MODULE_ID, bytes32(FINALIZED_TOKEN_ID));

        address manager = makeAddr("coordinate-manager");
        config.assignManager(manager, true);
        IRolesV2 roles = config.ROLES();
        vm.prank(manager);
        assertTrue(roles.execTransactionWithRole(
            address(action),
            0,
            abi.encodeWithSignature("claimAndCleanup(uint256)", FINALIZED_TOKEN_ID),
            1,
            ROLE_KEY,
            true
        ));
        assertEq(config.coordinateCount(), 0);
        assertEq(config.positions().length, 1); // The wallet declaration still covers the claim proceeds.
        assertEq(module.coordinateValue(bytes32(FINALIZED_TOKEN_ID), address(safe)), 0);

        vm.prank(manager);
        assertTrue(roles.execTransactionWithRole(
            address(action),
            0,
            abi.encodeWithSignature("requestWithdraw(uint256)", REQUEST_AMOUNT),
            1,
            ROLE_KEY,
            true
        ));
        assertEq(config.coordinateCount(), 1);
        assertEq(config.positions().length, 2);
    }
}
