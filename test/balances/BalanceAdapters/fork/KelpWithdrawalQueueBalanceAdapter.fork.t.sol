// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {BalancesHarnessForFork} from "test/TestSetupHelpers.sol";
import {
    KelpWithdrawalQueueBalanceAdapter,
    ILRTWithdrawalManager
} from "src/balances/BalanceAdapters/KelpWithdrawalQueueBalanceAdapter.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @notice Kelp's LRTConfig address registry — only the getter the manager uses to resolve its oracle.
interface IKelpLRTConfigRegistry {
    function getContract(bytes32 contractId) external view returns (address);
}

/// @notice Kelp's LRTOracle — the two prices the manager's `getExpectedAssetAmount` divides.
interface IKelpLRTOracle {
    function rsETHPrice() external view returns (uint256);
    function getAssetPrice(address asset) external view returns (uint256);
}

/// @title KelpWithdrawalQueueBalanceAdapterForkTest
/// @notice Fork tests against Kelp DAO's rsETH exit queue (LRTWithdrawalManager) on mainnet.
/// @dev Reproduces the exact incident from Slack thread C06TV792AMV: account 0x99b9F5… unstaked
///      150 rsETH on 2026-05-14 (tx 0xa39b5a…, block 25094939) into the queue, asking for stETH.
///      While the request sat open, wallet/receipt-token oracles lost track of the value; it
///      reappeared once claimed. At FORK_BLOCK (one block after the unstake) the account has one
///      open stETH request for 160.441554282426606450 stETH; by POST_CLAIM_BLOCK it is claimed and
///      the position has vanished — both states are asserted below.
contract KelpWithdrawalQueueBalanceAdapterForkTest is BalanceAdapterTestBase {
    address public constant WITHDRAWAL_MANAGER = 0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16;
    address public constant MAINNET_STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;

    uint256 public constant FORK_BLOCK = 25_094_940; // request open
    uint256 public constant POST_CLAIM_BLOCK = 25_150_000; // request claimed

    address public constant TEST_USER = 0x99b9F5F24205Cb88E33b1CC72008f644Fc23768b;
    uint256 public constant TEST_USER_EXPECTED_STETH = 160_441_554_282_426_606_450;

    string internal constant POSITION_DETAIL_FULL =
        "{\"protocol\":\"Kelp\",\"product\":\"Staking\",\"name\":\"rsETH Withdrawal Queue\",\"type\":\"Staking\"}";

    KelpWithdrawalQueueBalanceAdapter public oracle;

    function setUp() public override {
        super.setUp();
        _setupFork();

        address[] memory assets = new address[](1);
        assets[0] = MAINNET_STETH;
        balances = _deployBalancesForAdapter(assets);

        oracle = new KelpWithdrawalQueueBalanceAdapter(WITHDRAWAL_MANAGER, address(balances));
    }

    function _setupFork() internal override {
        fork = createForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.selectFork(fork);
        vm.rollFork(FORK_BLOCK);
    }

    // ---- Real open position ----

    function test_getAdapterBalanceForAsset_realHolder() public view {
        (uint256 amount, bool isDebt) = oracle.getAdapterBalanceForAsset(TEST_USER, MAINNET_STETH);
        assertEq(amount, TEST_USER_EXPECTED_STETH, "Should match expectedAssetAmount for the open request");
        assertFalse(isDebt);
    }

    function test_getAdapterPositions_realHolder() public view {
        // One open stETH request → one per-request leg; sum across legs == the holder's aggregate owed.
        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(TEST_USER, address(0));
        assertGe(positions.length, 1);
        uint256 sum;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAsset.asset, MAINNET_STETH);
            assertEq(positions[i].balanceAdapter, address(oracle));
            assertFalse(positions[i].isDebt);
            assertEq(positions[i].positionId, abi.encode(WITHDRAWAL_MANAGER), "static withdrawal-manager positionId");
            _assertRequestLeg(positions[i]);
            sum += positions[i].amount;
        }
        assertEq(sum, TEST_USER_EXPECTED_STETH);
    }

    /// @dev Asserts a per-request leg: the static breadcrumb is `["Withdrawal Queue", "rsETH"]` (positionId-derived, no
    ///      ephemeral id), and the userNonce rides in the typed `positionInstanceId`.
    function _assertRequestLeg(INAVCalculator.PositionBalance memory leg) internal view {
        string[] memory labels = oracle.positionLabels(leg.positionId);
        assertEq(labels.length, 2, "static breadcrumb = [category]");
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "rsETH");
        assertTrue(leg.positionInstanceId != bytes32(0), "positionInstanceId carries the userNonce");
    }

    function test_getAdapterBalances_realHolder() public view {
        (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt) = oracle.getAdapterBalances(TEST_USER);
        assertEq(assets.length, 1);
        assertEq(assets[0], MAINNET_STETH);
        assertEq(amounts[0], TEST_USER_EXPECTED_STETH);
        assertFalse(isDebt[0]);
    }

    // ---- Recovery: position vanishes once the request is claimed ----

    function test_positionClearedAfterClaim() public {
        // Keep the test-deployed adapter + Balances harness alive across the fork roll.
        vm.makePersistent(address(oracle));
        vm.makePersistent(address(balances));
        vm.rollFork(POST_CLAIM_BLOCK);

        (uint256 amount,) = oracle.getAdapterBalanceForAsset(TEST_USER, MAINNET_STETH);
        assertEq(amount, 0, "Claimed request must report zero owed");

        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(TEST_USER, address(0));
        assertEq(positions.length, 0, "No open requests after claim");
    }

    // ---- Empty / negative cases ----

    function test_getAdapterBalanceForAsset_zeroAddress() public view {
        (uint256 amount,) = oracle.getAdapterBalanceForAsset(address(0), MAINNET_STETH);
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_unknownHolder() public view {
        address eoa = address(uint160(uint256(keccak256("noQueueHolder"))));
        (uint256 amount,) = oracle.getAdapterBalanceForAsset(eoa, MAINNET_STETH);
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_unsupportedAsset() public view {
        (uint256 amount,) = oracle.getAdapterBalanceForAsset(TEST_USER, MAINNET_USDC);
        assertEq(amount, 0);
    }

    function test_getAdapterPositions_assetFilterMismatch() public view {
        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(TEST_USER, MAINNET_USDC);
        assertEq(positions.length, 0);
    }

    // ---- Interface ----

    function test_supportsInterface() public view {
        assertTrue(oracle.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(oracle.supportsInterface(type(IERC165).interfaceId));
    }

    function test_underlyingAssetsSupported() public view {
        address[] memory assets = oracle.underlyingAssetsSupported();
        // Kelp's LRTConfig lists stETH, ETHx and native ETH at this block.
        assertEq(assets.length, 3);
        assertEq(assets[0], MAINNET_STETH);
    }

    function test_immutableAddresses() public view {
        assertEq(address(oracle.WITHDRAWAL_MANAGER()), WITHDRAWAL_MANAGER);
    }
}

/// @title KelpWithdrawalQueueBalanceAdapterForkTest_Fresh
/// @notice Fresh multi-asset, multi-request pin at the verification block (augments the original suite above;
///         does not replace it).
/// @dev Captured 2026-06-16 at block 25_331_379 — see `script/development/test/kelp/README.md`. The single
///      holder `0x13833b44…` exercises every gap the original (stETH-only, single-request) suite left:
///      - **stETH leg** — TWO open requests (nonces 7177 + 7203) summed: 322.038966142406605154 +
///        332.890371974143452160 = 654.929338116550057314 stETH (real on-chain multi-request summing).
///      - **native-ETH leg** — ONE open request (nonce 5937) = 0.010734990037748145 ETH (the native-ETH
///        payout branch; ETH is registered via the sentinel like Lido).
///      So `getAdapterPositions` emits THREE per-request legs across TWO assets from one oracle — the
///      multi-asset path, previously mock-only.
///      Kelp also supports ETHx, but this holder has no ETHx request and ETHx is not registered on the dev
///      NAV (custom feed) — the unit test covers the registered-vs-unregistered drop. Requests can be claimed
///      by the owner at any time after this block; the pin keeps them reproducible.
contract KelpWithdrawalQueueBalanceAdapterForkTest_Fresh is BalanceAdapterTestBase {
    address public constant WITHDRAWAL_MANAGER = 0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16;
    address public constant MAINNET_STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;
    /// @dev ERC-7528 native-ETH sentinel — Kelp can pay out native ETH; the adapter denominates it here.
    address public constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    uint256 public constant FORK_BLOCK = 25_331_379;

    address public constant HOLDER = 0x13833b44341288dF27cc85e3eFDA8CD3830a4d35;
    /// @dev stETH leg = sum of two open requests (nonces 7177 + 7203).
    uint256 public constant STETH_REQ_7177 = 322_038_966_142_406_605_154;
    uint256 public constant STETH_REQ_7203 = 332_890_371_974_143_452_160;
    uint256 public constant STETH_EXPECTED = STETH_REQ_7177 + STETH_REQ_7203;
    /// @dev native-ETH leg = one open request (nonce 5937).
    uint256 public constant NETH_EXPECTED = 10_734_990_037_748_145;

    KelpWithdrawalQueueBalanceAdapter public oracle;

    function setUp() public override {
        // super.setUp() already invokes _setupFork() (overridden below) via virtual dispatch — no second call.
        super.setUp();

        // Register stETH + native ETH directly: the default fork harness probes decimals()/symbol() on each
        // asset, which foundry rejects for the codeless native sentinel. registerAssetForTest is pure storage.
        balances = new BalancesHarnessForFork();
        balances.registerAssetForTest(MAINNET_STETH, 18, "stETH");
        balances.registerAssetForTest(NATIVE_ETH, 18, "ETH");
        // ETHx deliberately NOT registered — mirrors the dev NAV (custom feed) and proves the drop path.

        oracle = new KelpWithdrawalQueueBalanceAdapter(WITHDRAWAL_MANAGER, address(balances));
    }

    function _setupFork() internal override {
        fork = createForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.selectFork(fork);
        vm.rollFork(FORK_BLOCK);
    }

    // ---- Per-asset balances ----

    function test_stETH_sumsTwoRequests() public view {
        (uint256 amount, bool isDebt) = oracle.getAdapterBalanceForAsset(HOLDER, MAINNET_STETH);
        assertEq(amount, STETH_EXPECTED, "stETH leg = sum of the two open requests");
        assertFalse(isDebt);
    }

    function test_nativeETH_singleRequest() public view {
        (uint256 amount, bool isDebt) = oracle.getAdapterBalanceForAsset(HOLDER, NATIVE_ETH);
        assertEq(amount, NETH_EXPECTED, "native-ETH leg = single open request");
        assertFalse(isDebt);
    }

    // ---- Multi-asset getAdapterPositions: per-request legs across two assets from one oracle ----

    function test_getAdapterPositions_perRequestLegs() public view {
        // HOLDER has TWO open stETH requests (nonces 7177 + 7203) + ONE native-ETH request (nonce 5937) → THREE
        // per-request legs. Per-asset sums reconstruct the aggregate; ETHx skipped (no request / unregistered).
        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(HOLDER, address(0));
        assertEq(positions.length, 3, "two stETH legs + one native-ETH leg (ETHx skipped: no request / unregistered)");

        uint256 stethSum;
        uint256 nethSum;
        uint256 stethLegs;
        uint256 nethLegs;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAdapter, address(oracle));
            assertFalse(positions[i].isDebt);
            assertEq(positions[i].protocolSubId, ProtocolIds.KELP_WITHDRAWAL);
            assertEq(positions[i].protocolId, ProtocolIds.KELP);
            assertEq(positions[i].positionId, abi.encode(WITHDRAWAL_MANAGER), "static withdrawal-manager positionId");
            assertEq(uint256(positions[i].positionKind), uint256(PositionKind.Supplied));
            _assertRequestLeg(positions[i]);

            if (positions[i].balanceAsset.asset == MAINNET_STETH) {
                stethSum += positions[i].amount;
                stethLegs++;
            } else if (positions[i].balanceAsset.asset == NATIVE_ETH) {
                nethSum += positions[i].amount;
                nethLegs++;
            } else {
                revert("unexpected asset leg");
            }
        }
        assertEq(stethLegs, 2, "two open stETH requests -> two legs");
        assertEq(nethLegs, 1, "one open native-ETH request -> one leg");
        assertEq(stethSum, STETH_EXPECTED, "stETH legs sum to the aggregate (nonces 7177 + 7203)");
        assertEq(nethSum, NETH_EXPECTED, "native-ETH leg == single open request");
    }

    function test_getAdapterPositions_filterToNativeETH() public view {
        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(HOLDER, NATIVE_ETH);
        assertEq(positions.length, 1, "asset filter narrows to the native-ETH leg only");
        assertEq(positions[0].balanceAsset.asset, NATIVE_ETH);
        assertEq(positions[0].amount, NETH_EXPECTED);
        _assertRequestLeg(positions[0]);
    }

    /// @dev Asserts a per-request leg: the static breadcrumb is `["Withdrawal Queue", "rsETH"]` (positionId-derived, no
    ///      ephemeral id), and the userNonce rides in the typed `positionInstanceId`.
    function _assertRequestLeg(INAVCalculator.PositionBalance memory leg) internal view {
        string[] memory labels = oracle.positionLabels(leg.positionId);
        assertEq(labels.length, 2, "static breadcrumb = [category]");
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "rsETH");
        assertTrue(leg.positionInstanceId != bytes32(0), "positionInstanceId carries the userNonce");
    }

    function test_getAdapterBalances_bothAssets() public view {
        (address[] memory assets, uint256[] memory amounts,) = oracle.getAdapterBalances(HOLDER);
        assertEq(assets.length, 2);
        assertEq(assets[0], MAINNET_STETH);
        assertEq(amounts[0], STETH_EXPECTED);
        assertEq(assets[1], NATIVE_ETH);
        assertEq(amounts[1], NETH_EXPECTED);
    }

    // ---- Live cap against the REAL manager: an rsETH price drop lowers pending requests ----

    /// @dev Kelp's own registry key for its oracle (`LRTConstants.LRT_ORACLE`).
    bytes32 internal constant LRT_ORACLE = keccak256("LRT_ORACLE");

    /// @dev Resolves Kelp's oracle on the fork exactly as the manager does (`lrtConfig.getContract(LRT_ORACLE)`) and
    ///      mocks its `rsETHPrice()` to 90% of the real value, leaving every asset price real. Returns the oracle and
    ///      the mocked price.
    function _dropRsETHPrice() internal returns (IKelpLRTOracle lrtOracle, uint256 mockedPrice) {
        address config = ILRTWithdrawalManager(WITHDRAWAL_MANAGER).lrtConfig();
        lrtOracle = IKelpLRTOracle(IKelpLRTConfigRegistry(config).getContract(LRT_ORACLE));
        uint256 realPrice = lrtOracle.rsETHPrice();
        mockedPrice = realPrice * 9 / 10;
        vm.mockCall(address(lrtOracle), abi.encodeCall(IKelpLRTOracle.rsETHPrice, ()), abi.encode(mockedPrice));
        assertEq(lrtOracle.rsETHPrice(), mockedPrice, "oracle price mocked");
    }

    /// @dev Raw request read plus the live payout cap Kelp's unlock would apply at the mocked price, computed here from
    ///      the oracle's own prices (`rsETHUnstaked * rsETHPrice / assetPrice`) — NOT via `getExpectedAssetAmount`, so
    ///      the expectation does not depend on the adapter's chosen source.
    function _request(IKelpLRTOracle lrtOracle, uint256 mockedPrice, address asset, uint256 index)
        internal
        view
        returns (uint256 stored, uint256 live, uint256 userNonce)
    {
        uint256 rsETH;
        (rsETH, stored,, userNonce) =
            ILRTWithdrawalManager(WITHDRAWAL_MANAGER).getUserWithdrawalRequest(asset, HOLDER, index);
        live = rsETH * mockedPrice / lrtOracle.getAssetPrice(asset);
    }

    /// @dev The adapter's leg for `(asset, userNonce)` from `positions`; fails if it is missing.
    function _legAmount(INAVCalculator.PositionBalance[] memory positions, address asset, uint256 userNonce)
        internal
        pure
        returns (uint256)
    {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].balanceAsset.asset == asset && positions[i].positionInstanceId == bytes32(userNonce)) {
                return positions[i].amount;
            }
        }
        revert("leg missing");
    }

    /// @notice With rsETH's oracle price dropped 10% at the pinned block, every one of HOLDER's PENDING requests (all
    ///         three sit at or past their asset's lock cursor here) reports the live re-conversion Kelp would pay at
    ///         unlock — strictly below its request-time `expectedAssetAmount` — on both the positions path and the
    ///         per-asset balance getter.
    function test_rsETHPriceDrop_capsPendingRequestsAtLiveValue() public {
        ILRTWithdrawalManager manager = ILRTWithdrawalManager(WITHDRAWAL_MANAGER);
        uint256 stethCursor = manager.nextLockedNonce(MAINNET_STETH);
        uint256 nethCursor = manager.nextLockedNonce(NATIVE_ETH);
        (IKelpLRTOracle lrtOracle, uint256 mockedPrice) = _dropRsETHPrice();

        (uint256 stored0, uint256 live0, uint256 nonce0) = _request(lrtOracle, mockedPrice, MAINNET_STETH, 0);
        (uint256 stored1, uint256 live1, uint256 nonce1) = _request(lrtOracle, mockedPrice, MAINNET_STETH, 1);
        (uint256 storedE, uint256 liveE, uint256 nonceE) = _request(lrtOracle, mockedPrice, NATIVE_ETH, 0);
        assertGe(nonce0, stethCursor, "precondition: stETH request 7177 is pending");
        assertGe(nonce1, stethCursor, "precondition: stETH request 7203 is pending");
        assertGe(nonceE, nethCursor, "precondition: native-ETH request 5937 is pending");
        assertLt(live0, stored0, "the drop pushes the live value below the request-time amount");
        assertLt(live1, stored1);
        assertLt(liveE, storedE);

        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(HOLDER, address(0));
        assertEq(positions.length, 3);
        assertEq(_legAmount(positions, MAINNET_STETH, nonce0), live0, "stETH 7177 leg = live cap");
        assertEq(_legAmount(positions, MAINNET_STETH, nonce1), live1, "stETH 7203 leg = live cap");
        assertEq(_legAmount(positions, NATIVE_ETH, nonceE), liveE, "native-ETH 5937 leg = live cap");

        (uint256 steth,) = oracle.getAdapterBalanceForAsset(HOLDER, MAINNET_STETH);
        assertEq(steth, live0 + live1, "stETH balance = sum of the live caps");
        assertLt(steth, STETH_EXPECTED);
        (uint256 neth,) = oracle.getAdapterBalanceForAsset(HOLDER, NATIVE_ETH);
        assertEq(neth, liveE, "native-ETH balance = live cap");
    }

    /// @notice A request the lock cursor has passed holds the exact payout Kelp rewrote at unlock, so the same price
    ///         drop leaves it at its stored amount while its pending sibling is capped. HOLDER has no unlocked request at
    ///         the pin, so the cursor is mocked one past request 7177 (the manager and oracle are otherwise real).
    function test_rsETHPriceDrop_unlockedRequestKeepsStoredAmount() public {
        (IKelpLRTOracle lrtOracle, uint256 mockedPrice) = _dropRsETHPrice();
        (uint256 stored0, uint256 live0, uint256 nonce0) = _request(lrtOracle, mockedPrice, MAINNET_STETH, 0);
        (uint256 stored1, uint256 live1, uint256 nonce1) = _request(lrtOracle, mockedPrice, MAINNET_STETH, 1);
        vm.mockCall(
            WITHDRAWAL_MANAGER,
            abi.encodeCall(ILRTWithdrawalManager.nextLockedNonce, (MAINNET_STETH)),
            abi.encode(nonce0 + 1)
        );
        assertGe(nonce1, nonce0 + 1, "request 7203 is still pending");
        assertLt(live0, stored0, "a cap on the unlocked request would be visible");

        INAVCalculator.PositionBalance[] memory positions = oracle.getAdapterPositions(HOLDER, MAINNET_STETH);
        assertEq(positions.length, 2);
        assertEq(_legAmount(positions, MAINNET_STETH, nonce0), stored0, "unlocked leg keeps its stored amount");
        assertEq(_legAmount(positions, MAINNET_STETH, nonce1), live1, "pending leg = live cap");
        assertLt(live1, stored1);

        (uint256 steth,) = oracle.getAdapterBalanceForAsset(HOLDER, MAINNET_STETH);
        assertEq(steth, stored0 + live1);
    }
}
