// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {NotAContract} from "src/errors.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.sol";
import {KelpWithdrawalQueueBalanceAdapter} from "src/balances/BalanceAdapters/KelpWithdrawalQueueBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {SuperTest} from "test/SuperTest.sol";
import {aa} from "test/helpers/AdapterArray.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @notice Minimal mock of Kelp's LRTConfig — the supported-asset registry plus the contract registry the manager
///         resolves its oracle from (`getContract(keccak256("LRT_ORACLE"))`).
/// @dev `getContract` returns a raw word so a test can plant a malformed (dirty high bits) or zero oracle address; it
///      answers only Kelp's `LRT_ORACLE` key, so a wrong key reads as the zero address.
contract MockLRTConfig {
    address[] private _assets;
    bytes32 private _oracleWord;
    bool public burnAll;

    function setSupportedAssetList(address[] memory assets) external {
        _assets = assets;
    }

    function getSupportedAssetList() external view returns (address[] memory) {
        return _assets;
    }

    function setOracle(address oracle) external {
        _oracleWord = bytes32(uint256(uint160(oracle)));
    }

    function setOracleWord(bytes32 word) external {
        _oracleWord = word;
    }

    /// @notice Make `getContract` burn every unit of gas forwarded — the registry never answers.
    function setBurnAll(bool v) external {
        burnAll = v;
    }

    function getContract(bytes32 contractId) external view returns (bytes32) {
        if (burnAll) {
            assembly {
                for {} 1 {} { mstore(0x00, keccak256(0x00, 0x20)) }
            }
        }
        return contractId == keccak256("LRT_ORACLE") ? _oracleWord : bytes32(0);
    }
}

/// @notice Minimal mock of Kelp's LRTOracle — only `paused()`, settable or failing in one of three ways.
contract MockLRTOracle {
    bool public isPaused;
    bool public shouldRevert;
    bool public burnAll;
    uint256 public burnThenRevert;

    function setPaused(bool v) external {
        isPaused = v;
    }

    /// @notice Cheap revert — the callee answered, with a failure.
    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    /// @notice Burn every unit of gas forwarded — the callee never answers.
    function setBurnAll(bool v) external {
        burnAll = v;
    }

    /// @notice Burn `v` gas, then revert — an expensive but genuine revert (or starvation when `v` exceeds the
    ///         stipend). Used to sweep the read across the gas classifier.
    function setBurnThenRevert(uint256 v) external {
        burnThenRevert = v;
    }

    function paused() external view returns (bool) {
        if (burnAll) {
            assembly {
                for {} 1 {} { mstore(0x00, keccak256(0x00, 0x20)) }
            }
        }
        uint256 burn = burnThenRevert;
        if (burn != 0) {
            uint256 start = gasleft();
            while (start - gasleft() < burn) {}
            revert("expensive revert");
        }
        require(!shouldRevert, "oracle revert");
        return isPaused;
    }
}

/// @notice Minimal mock of Kelp's LRTWithdrawalManager.
/// @dev Models the per-(asset, user) deque of open requests as an array plus a `begin` cursor, so
///      `userAssociatedNonces` returns `(begin, length)` and `getUserWithdrawalRequest(.., i)` reads
///      the i-th *live* request (`data[begin + i]`) — exactly like the real `DoubleEndedQueue.at(i)`.
///      `getExpectedAssetAmount(asset, rsETH)` is the live re-conversion at a settable per-asset rate (default
///      1.05 asset per rsETH, above every request's own rate, so the adapter's min must pick the request-time
///      amount and a `max` would fail every pending-value assertion), or failing in one of three ways.
contract MockLRTWithdrawalManager {
    address public lrtConfig;

    uint256 internal constant DEFAULT_RATE = 1.05e18;
    mapping(address => uint256) private _rate; // asset => live asset per rsETH (0 → DEFAULT_RATE)
    bool public shouldRevert;
    bool public burnAll;
    uint256 public burnThenRevert;

    mapping(address => mapping(address => uint256[])) private _rsETH; // asset => user => rsETHUnstaked
    mapping(address => mapping(address => uint256[])) private _expected; // asset => user => expectedAssetAmounts
    mapping(address => mapping(address => uint256[])) private _startBlock; // asset => user => per-request start block
    mapping(address => mapping(address => uint128)) private _begin; // asset => user => front cursor

    mapping(address => uint256) private _nextLockedNonce; // asset => lock cursor
    uint256 private _delayBlocks; // global block delay (0 by default → block gate trivially satisfied)

    constructor(address lrtConfig_) {
        lrtConfig = lrtConfig_;
    }

    /// @notice Push a request at a 1:1 request-time rate (`rsETHUnstaked == expectedAssetAmount`).
    function pushRequest(address asset, address user, uint256 expectedAssetAmount) external {
        _push(asset, user, expectedAssetAmount, expectedAssetAmount, 0); // start block 0: delay gate elapsed
    }

    /// @notice Push a request with an explicit `withdrawalStartBlock` (for delay-gate tests).
    function pushRequestAt(address asset, address user, uint256 expectedAssetAmount, uint256 startBlock) external {
        _push(asset, user, expectedAssetAmount, expectedAssetAmount, startBlock);
    }

    /// @notice Push a request with an explicit rsETH amount, distinct from its request-time `expectedAssetAmount`.
    function pushRequestWithRsETH(address asset, address user, uint256 rsETHAmount, uint256 expectedAssetAmount)
        external
    {
        _push(asset, user, rsETHAmount, expectedAssetAmount, 0);
    }

    function _push(address asset, address user, uint256 rsETHAmount, uint256 expectedAssetAmount, uint256 startBlock)
        internal
    {
        _rsETH[asset][user].push(rsETHAmount);
        _expected[asset][user].push(expectedAssetAmount);
        _startBlock[asset][user].push(startBlock);
    }

    /// @notice Set `asset`'s live rate (asset per rsETH, 1e18-scaled) — e.g. below the request rate after an rsETH
    ///         price drop.
    function setRate(address asset, uint256 rate) external {
        _rate[asset] = rate;
    }

    /// @notice Cheap revert — the callee answered, with a failure.
    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    /// @notice Burn every unit of gas forwarded — the callee never answers.
    function setBurnAll(bool v) external {
        burnAll = v;
    }

    /// @notice Burn `v` gas, then revert — an expensive but genuine revert (or starvation when `v` exceeds the
    ///         stipend). Used to sweep the read across the gas classifier.
    function setBurnThenRevert(uint256 v) external {
        burnThenRevert = v;
    }

    function getExpectedAssetAmount(address asset, uint256 amount) external view returns (uint256) {
        if (burnAll) {
            // Hash one word forever: grows no memory, so it spends the stipend steadily.
            assembly {
                for {} 1 {} { mstore(0x00, keccak256(0x00, 0x20)) }
            }
        }
        uint256 burn = burnThenRevert;
        if (burn != 0) {
            uint256 start = gasleft();
            while (start - gasleft() < burn) {}
            revert("expensive revert");
        }
        require(!shouldRevert, "manager revert");
        uint256 rate = _rate[asset];
        return amount * (rate == 0 ? DEFAULT_RATE : rate) / 1e18;
    }

    /// @notice Simulate claiming the front-most open request (deque pop-front).
    function claimFront(address asset, address user) external {
        _begin[asset][user] += 1;
    }

    /// @notice Set the asset's lock cursor (a request is unlocked by it once `userNonce < nextLockedNonce(asset)`).
    function setNextLockedNonce(address asset, uint256 cursor) external {
        _nextLockedNonce[asset] = cursor;
    }

    /// @notice Set the global block delay that must elapse after a request's start block.
    function setDelayBlocks(uint256 d) external {
        _delayBlocks = d;
    }

    function userAssociatedNonces(address asset, address user) external view returns (uint128 begin, uint128 end) {
        begin = _begin[asset][user];
        end = uint128(_expected[asset][user].length);
    }

    function getUserWithdrawalRequest(address asset, address user, uint256 userIndex)
        external
        view
        returns (uint256 rsETHAmount, uint256 expectedAssetAmount, uint256 withdrawalStartBlock, uint256 userNonce)
    {
        uint256 absolute = _begin[asset][user] + userIndex;
        return
            (
                _rsETH[asset][user][absolute],
                _expected[asset][user][absolute],
                _startBlock[asset][user][absolute],
                absolute
            );
    }

    function nextLockedNonce(address asset) external view returns (uint256) {
        return _nextLockedNonce[asset];
    }

    function withdrawalDelayBlocks() external view returns (uint256) {
        return _delayBlocks;
    }
}

/// @title KelpWithdrawalQueueBalanceAdapter unit tests
contract KelpWithdrawalQueueBalanceAdapterTest is BalanceAdapterTestBase {
    string internal constant POSITION_DETAIL_BASE =
        "{\"protocol\":\"Kelp\",\"product\":\"Staking\",\"name\":\"rsETH Withdrawal Queue\"";
    string internal constant POSITION_DETAIL_FULL =
        "{\"protocol\":\"Kelp\",\"product\":\"Staking\",\"name\":\"rsETH Withdrawal Queue\",\"type\":\"Staking\"}";

    KelpWithdrawalQueueBalanceAdapter public adapter;
    MockLRTWithdrawalManager public manager;
    MockLRTConfig public config;
    MockLRTOracle public lrtOracle;

    // A second registered LST asset (stand-in for stETH) plus an unregistered queue asset.
    Mock_ERC20 public steth;
    Mock_ERC20 public unregistered;

    function setUp() public override {
        super.setUp();

        steth = _createAndRegisterToken("stETH", 18);
        // `unregistered` is supported by the Kelp queue but NOT registered in NAV.
        unregistered = new Mock_ERC20("ETHx", 18);

        config = new MockLRTConfig();
        address[] memory supported = new address[](3);
        supported[0] = address(weth);
        supported[1] = address(steth);
        supported[2] = address(unregistered);
        config.setSupportedAssetList(supported);
        lrtOracle = new MockLRTOracle();
        config.setOracle(address(lrtOracle));

        manager = new MockLRTWithdrawalManager(address(config));
        adapter = new KelpWithdrawalQueueBalanceAdapter(address(manager), address(balances));
    }

    // ---- Constructor ----

    function test_constructor_revertsOnZeroManager() public {
        vm.expectRevert(InvalidArguments.selector);
        new KelpWithdrawalQueueBalanceAdapter(address(0), address(balances));
    }

    function test_constructor_revertsWhenManagerNotContract() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "WithdrawalManager"));
        new KelpWithdrawalQueueBalanceAdapter(eoa, address(balances));
    }

    function test_constructor_revertsWhenNAVNotContract() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "NAVCalculator"));
        new KelpWithdrawalQueueBalanceAdapter(address(manager), eoa);
    }

    // ---- Interface ----

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(adapter.supportsInterface(0xdeadbeef));
    }

    function test_underlyingAssetsSupported() public view {
        address[] memory assets = adapter.underlyingAssetsSupported();
        assertEq(assets.length, 3);
        assertEq(assets[0], address(weth));
        assertEq(assets[1], address(steth));
        assertEq(assets[2], address(unregistered));
    }

    // ---- getAdapterBalanceForAsset ----

    function test_getAdapterBalanceForAsset_zeroAsset() public view {
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(alice, address(0));
        assertEq(amount, 0);
        assertFalse(isDebt);
    }

    function test_getAdapterBalanceForAsset_unsupportedAsset() public view {
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(alice, address(usdc));
        assertEq(amount, 0);
        assertFalse(isDebt);
    }

    function test_getAdapterBalanceForAsset_zeroAccount() public view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(address(0), address(weth));
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_singleOpenRequest() public {
        manager.pushRequest(address(steth), alice, 1.05e18);
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 1.05e18);
        assertFalse(isDebt);
    }

    function test_getAdapterBalanceForAsset_multipleRequestsSummed() public {
        manager.pushRequest(address(steth), alice, 1.05e18);
        manager.pushRequest(address(steth), alice, 2.1e18);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 3.15e18);
    }

    function test_getAdapterBalanceForAsset_sumsLargeListInFull() public {
        // No adapter-level cap: a large open-request list (self-inflicted — Kelp requests are keyed to the
        // unstaking msg.sender, so they cannot be third-party-injected) is summed in full, never truncated. `n` is
        // well past the old 256 cap (regression guard: a re-introduced truncate would drop this below n*1e18).
        uint256 n = 1000;
        for (uint256 i = 0; i < n; i++) {
            manager.pushRequest(address(steth), alice, 1e18);
        }
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, n * 1e18, "large list is summed in full, never truncated");
    }

    function test_getAdapterBalanceForAsset_skipsClaimedFront() public {
        manager.pushRequest(address(steth), alice, 1e18);
        manager.pushRequest(address(steth), alice, 2e18);
        manager.claimFront(address(steth), alice); // first request claimed

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 2e18, "Claimed front request must be excluded");
    }

    // ---- Pending requests: the live cap ----

    /// @notice After an rsETH price drop the live re-conversion falls below a pending request's request-time
    ///         `expectedAssetAmount`, and Kelp pays the min at unlock — the pending request must report the live
    ///         value. The unlocked request (exact, rewritten at unlock) and the other asset's pending request (its
    ///         rate did not move) are unaffected.
    function test_pendingRequest_rsETHPriceDrop_reportsLiveValue() public {
        manager.pushRequest(address(steth), alice, 3e18); // nonce 0 — unlocked, exact
        manager.pushRequestWithRsETH(address(steth), alice, 2e18, 2.1e18); // nonce 1 — pending
        manager.setNextLockedNonce(address(steth), 1);
        manager.pushRequestWithRsETH(address(weth), alice, 1e18, 1.04e18); // weth nonce 0 — pending
        manager.setRate(address(steth), 0.9e18); // 2e18 rsETH now converts to 1.8 stETH (and 3e18 to 2.7)

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 3e18 + 1.8e18, "pending capped at the live value; unlocked kept exact");
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 1.04e18, "the live read is per asset: weth's rate did not move");

        (address[] memory assets, uint256[] memory amounts,) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 2);
        assertEq(assets[0], address(weth));
        assertEq(amounts[0], 1.04e18);
        assertEq(assets[1], address(steth));
        assertEq(amounts[1], 4.8e18);

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 2);
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].isLocked) {
                assertEq(positions[i].amount, 1.8e18, "pending leg carries the live value");
                assertEq(positions[i].positionInstanceId, bytes32(uint256(1)));
            } else {
                assertEq(positions[i].amount, 3e18, "unlocked leg unaffected by the live cap");
            }
        }
    }

    /// @notice With the live rate above the request-time rate (rsETH accrues while the request waits), a pending
    ///         request reports its request-time `expectedAssetAmount`, the most Kelp will pay — never the higher
    ///         live value.
    function test_pendingRequest_normalCase_reportsExpected() public {
        manager.pushRequestWithRsETH(address(steth), alice, 1e18, 1.05e18);
        manager.setRate(address(steth), 1.1e18); // live 1.1e18 > expected

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 1.05e18, "min picks the request-time amount");
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 1);
        assertEq(positions[0].amount, 1.05e18);
        assertTrue(positions[0].isLocked);
    }

    /// @notice A request the lock cursor has passed holds the exact payout Kelp rewrote at unlock, so it is never
    ///         live-read — a live read that would burn every unit of gas, or revert, leaves it untouched. That holds
    ///         for a request still `isLocked` by the block delay too: the cap keys on the cursor, not on `isLocked`.
    function test_unlockedRequest_neverLiveRead() public {
        manager.setDelayBlocks(100);
        vm.roll(1000);
        manager.pushRequest(address(steth), alice, 3e18); // nonce 0 — cursor passed, delay elapsed (start 0)
        manager.pushRequestAt(address(steth), alice, 2e18, 950); // nonce 1 — cursor passed, delay NOT elapsed
        manager.setNextLockedNonce(address(steth), 2);
        manager.setBurnAll(true);

        (uint256 amount,) = adapter.getAdapterBalanceForAsset{gas: 10_000_000}(alice, address(steth));
        assertEq(amount, 5e18, "no live read for unlocked requests");
        INAVCalculator.PositionBalance[] memory positions =
            adapter.getAdapterPositions{gas: 10_000_000}(alice, address(steth));
        assertEq(positions.length, 2);
        assertEq(positions[0].amount + positions[1].amount, 5e18);

        manager.setBurnAll(false);
        manager.setShouldRevert(true);
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 5e18, "a reverting live read does not touch unlocked requests");
        assertEq(adapter.getAdapterPositions(alice, address(steth)).length, 2);
    }

    /// @notice A live read that genuinely reverts values a pending request at 0 — never at the request-time
    ///         upper bound — and omits its leg, while the unlocked request still reports.
    function test_pendingRequest_liveRevert_reportsZeroAndOmitsLeg() public {
        manager.pushRequest(address(steth), alice, 3e18); // nonce 0 — unlocked
        manager.pushRequest(address(steth), alice, 1e18); // nonce 1 — pending
        manager.setNextLockedNonce(address(steth), 1);
        manager.pushRequest(address(weth), bob, 1e18); // pending only
        manager.setShouldRevert(true);

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 3e18, "pending request contributes nothing when the live read reverts");

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 1, "no zero-amount leg for the unvalued pending request");
        assertEq(positions[0].amount, 3e18);
        assertFalse(positions[0].isLocked, "the surviving leg is the unlocked one");

        (address[] memory assets,,) = adapter.getAdapterBalances(bob);
        assertEq(assets.length, 0, "a pending-only account reports no balance");
        assertEq(adapter.getAdapterPositions(bob, address(0)).length, 0, "and no legs");
    }

    /// @notice A live read starved of gas must make the whole read fail, on every surface — not report the
    ///         unlocked leg with the pending request silently missing.
    function test_pendingRequest_starvedLiveRead_reverts() public {
        manager.pushRequest(address(steth), alice, 3e18); // nonce 0 — unlocked
        manager.pushRequest(address(steth), alice, 1e18); // nonce 1 — pending
        manager.setNextLockedNonce(address(steth), 1);
        manager.setBurnAll(true);

        // Selector only: budget/consumed are whatever the capped frame held. The cap keeps the bomb from burning
        // the configured test gas limit.
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.ExpectedAssetAmountGasExhausted.selector);
        adapter.getAdapterPositions{gas: 10_000_000}(alice, address(0));

        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.ExpectedAssetAmountGasExhausted.selector);
        adapter.getAdapterBalanceForAsset{gas: 10_000_000}(alice, address(steth));

        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.ExpectedAssetAmountGasExhausted.selector);
        adapter.getAdapterBalances{gas: 10_000_000}(alice);
    }

    // ---- Pending requests: Kelp's oracle pause gate ----

    /// @dev steth: nonce 0 unlocked (3e18) + nonce 1 pending (1e18); weth: one pending request (2e18).
    function _pushUnlockedAndPending() internal {
        manager.pushRequest(address(steth), alice, 3e18);
        manager.pushRequest(address(steth), alice, 1e18);
        manager.setNextLockedNonce(address(steth), 1);
        manager.pushRequest(address(weth), alice, 2e18);
    }

    /// @dev On all three getters: only the unlocked steth request (3e18) survives; every pending request is 0.
    function _assertOnlyUnlockedSurvives() internal view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 3e18, "steth: pending excluded, unlocked kept");
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 0, "weth: pending-only asset reads 0");

        (address[] memory assets, uint256[] memory amounts,) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 1, "the pending-only asset drops out of getAdapterBalances");
        assertEq(assets[0], address(steth));
        assertEq(amounts[0], 3e18);

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 1, "pending legs omitted");
        assertEq(positions[0].balanceAsset.asset, address(steth));
        assertEq(positions[0].amount, 3e18);
        assertFalse(positions[0].isLocked, "the surviving leg is the unlocked one");
    }

    /// @notice While Kelp's oracle is paused its stored rsETH price is the stale pre-drop value, so the live cap would
    ///         overstate: every pending request reads 0 and its leg is omitted, the unlocked request keeps its exact
    ///         stored amount. No live `getExpectedAssetAmount` read happens either (a burning one would revert).
    function test_oraclePaused_pendingOmitted_unlockedSurvives() public {
        _pushUnlockedAndPending();
        lrtOracle.setPaused(true);
        manager.setBurnAll(true);
        _assertOnlyUnlockedSurvives();
    }

    /// @notice A `paused()` read that genuinely reverts leaves the pause state unknown — treated as paused.
    function test_oraclePausedReadReverts_pendingValuedZero() public {
        _pushUnlockedAndPending();
        lrtOracle.setShouldRevert(true);
        _assertOnlyUnlockedSurvives();
    }

    /// @notice An oracle address that is malformed (bits above 160) or zero leaves the pause state unknown — treated
    ///         as paused — rather than being truncated into some other address and read.
    function test_oracleAddressUnusable_pendingValuedZero() public {
        _pushUnlockedAndPending();
        config.setOracleWord(bytes32((uint256(1) << 160) | uint256(uint160(address(lrtOracle)))));
        _assertOnlyUnlockedSurvives();
        config.setOracleWord(bytes32(0));
        _assertOnlyUnlockedSurvives();
    }

    /// @notice A starved oracle-path read must fail the whole read on every surface rather than silently zero the
    ///         pending requests.
    function test_oracleReadStarved_reverts() public {
        _pushUnlockedAndPending();
        lrtOracle.setBurnAll(true);

        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterPositions{gas: 10_000_000}(alice, address(0));
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterBalanceForAsset{gas: 10_000_000}(alice, address(steth));
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterBalances{gas: 10_000_000}(alice);

        // Same for a starved registry read one hop earlier.
        lrtOracle.setBurnAll(false);
        config.setBurnAll(true);
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterPositions{gas: 10_000_000}(alice, address(0));
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterBalanceForAsset{gas: 10_000_000}(alice, address(steth));
        vm.expectPartialRevert(KelpWithdrawalQueueBalanceAdapter.OracleReadGasExhausted.selector);
        adapter.getAdapterBalances{gas: 10_000_000}(alice);
    }

    /// @notice An account with no pending request never touches the oracle path — not the registry, not `paused()`.
    function test_noPendingRequests_noOracleRead() public {
        manager.pushRequest(address(steth), alice, 3e18);
        manager.setNextLockedNonce(address(steth), 1);

        vm.expectCall(address(config), abi.encodeCall(MockLRTConfig.getContract, (keccak256("LRT_ORACLE"))), 0);
        vm.expectCall(address(lrtOracle), abi.encodeCall(MockLRTOracle.paused, ()), 0);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(amount, 3e18);
        (, uint256[] memory amounts,) = adapter.getAdapterBalances(alice);
        assertEq(amounts[0], 3e18);
        assertEq(adapter.getAdapterPositions(alice, address(0)).length, 1);
        (amount,) = adapter.getAdapterBalanceForAsset(bob, address(steth));
        assertEq(amount, 0);
        assertEq(adapter.getAdapterPositions(bob, address(0)).length, 0);
    }

    /// @notice The pause state is read at most once per top-level call, however many pending requests and assets.
    function test_oraclePausedReadOncePerCall() public {
        _pushUnlockedAndPending();
        manager.pushRequest(address(weth), alice, 1e18); // a second pending weth request

        vm.expectCall(address(lrtOracle), abi.encodeCall(MockLRTOracle.paused, ()), 1);
        adapter.getAdapterBalances(alice);
    }

    function test_oraclePausedReadOncePerCall_positions() public {
        _pushUnlockedAndPending();
        manager.pushRequest(address(weth), alice, 1e18);

        vm.expectCall(address(lrtOracle), abi.encodeCall(MockLRTOracle.paused, ()), 1);
        adapter.getAdapterPositions(alice, address(0));
    }

    // ---- getAdapterBalances ----

    function test_getAdapterBalances_zeroAccount() public view {
        (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt) =
            adapter.getAdapterBalances(address(0));
        assertEq(assets.length, 0);
        assertEq(amounts.length, 0);
        assertEq(isDebt.length, 0);
    }

    function test_getAdapterBalances_emptyForAccountWithNoRequests() public view {
        (address[] memory assets,,) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 0);
    }

    function test_getAdapterBalances_multipleAssets() public {
        manager.pushRequest(address(weth), alice, 4e18);
        manager.pushRequest(address(steth), alice, 5e18);

        (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 2);
        assertEq(assets[0], address(weth));
        assertEq(amounts[0], 4e18);
        assertEq(assets[1], address(steth));
        assertEq(amounts[1], 5e18);
        assertFalse(isDebt[0]);
        assertFalse(isDebt[1]);
    }

    // ---- getAdapterPositions ----

    function test_getAdapterPositions_zeroAccount() public view {
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(address(0), address(0));
        assertEq(positions.length, 0);
    }

    function test_getAdapterPositions_zeroBalanceProducesEmpty() public view {
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 0);
    }

    function test_getAdapterPositions_multipleAssets() public {
        manager.pushRequest(address(weth), alice, 4e18);
        manager.pushRequest(address(steth), alice, 5e18);

        // Default cursor 0 → no request is unlocked → both are locked legs, one per request (one each here).
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 2);

        assertEq(positions[0].balanceAsset.asset, address(weth));
        assertEq(positions[0].amount, 4e18);
        assertEq(positions[1].balanceAsset.asset, address(steth));
        assertEq(positions[1].amount, 5e18);

        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAdapter, address(adapter));
            assertFalse(positions[i].isDebt);
            assertTrue(positions[i].isLocked, "default cursor 0 -> locked");
            // positionId is the static withdrawal-manager anchor; the payout asset lives in balanceAsset.asset.
            assertEq(positions[i].positionId, abi.encode(address(manager)));
            // Static breadcrumb is positionId-derived; the userNonce rides in positionInstanceId (0 for first request).
            string[] memory lbl = adapter.positionLabels(positions[i].positionId);
            assertEq(lbl.length, 2);
            assertEq(lbl[0], "Withdrawal Queue");
            assertEq(lbl[1], "rsETH");
            assertEq(positions[i].positionInstanceId, bytes32(uint256(0)));
        }
    }

    function test_getAdapterPositions_claimableWhenUnlocked() public {
        // A request whose nonce is below the asset's lock cursor AND past the block delay → claimable.
        manager.pushRequest(address(steth), alice, 5e18); // nonce 0
        manager.setNextLockedNonce(address(steth), 1); // cursor past nonce 0
        // delayBlocks is 0 by default and startBlock is 0 → block gate trivially satisfied.

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 1);
        assertEq(positions[0].balanceAsset.asset, address(steth));
        assertEq(positions[0].amount, 5e18);
        assertFalse(positions[0].isLocked, "nonce < cursor AND delay elapsed -> claimable");
        assertEq(positions[0].positionId, abi.encode(address(manager)));
        string[] memory lbl = adapter.positionLabels(positions[0].positionId);
        assertEq(lbl.length, 2);
        assertEq(lbl[0], "Withdrawal Queue");
        assertEq(lbl[1], "rsETH");
        assertEq(positions[0].positionInstanceId, bytes32(uint256(0)));
    }

    function test_getAdapterPositions_delayGateLocksDespiteCursor() public {
        // Nonce is past the lock cursor, but the block delay has NOT elapsed → must count as LOCKED
        // (the two-gate predicate; matching the Sherlock-audited finding the ADR calls out).
        manager.setDelayBlocks(100);
        vm.roll(1000);
        // startBlock 950 → 950 + 100 = 1050 > current block 1000 → delay NOT elapsed.
        manager.pushRequestAt(address(steth), alice, 5e18, 950); // nonce 0
        manager.setNextLockedNonce(address(steth), 1); // cursor past nonce 0 (first gate passes)

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 1);
        assertEq(positions[0].amount, 5e18);
        assertTrue(positions[0].isLocked, "cursor passed but block delay not elapsed -> locked");

        // Roll past the delay → now claimable (proves the gate is the only thing that was holding it).
        vm.roll(1050);
        positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 1);
        assertFalse(positions[0].isLocked, "after delay elapses -> claimable");
    }

    function test_getAdapterPositions_mixedClaimableAndLocked() public {
        // Two requests on the same asset: nonce 0 unlocked (claimable), nonce 1 still locked (cursor not past it).
        // Each request is its own per-request leg; both share the static withdrawal-manager positionId,
        // distinguished by isLocked and by their request-id label.
        manager.pushRequest(address(steth), alice, 3e18); // nonce 0
        manager.pushRequest(address(steth), alice, 2e18); // nonce 1
        manager.setNextLockedNonce(address(steth), 1); // cursor past nonce 0 only

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 2, "claimable + locked legs for the same asset");

        bytes memory expectedId = abi.encode(address(manager));
        uint256 claimable;
        uint256 locked;
        bool sawClaimable;
        bool sawLocked;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAsset.asset, address(steth));
            assertEq(positions[i].balanceAdapter, address(adapter));
            assertFalse(positions[i].isDebt);
            assertEq(positions[i].positionId, expectedId, "both legs share the static withdrawal-manager positionId");
            string[] memory lbl = adapter.positionLabels(positions[i].positionId);
            assertEq(lbl.length, 2);
            assertEq(lbl[0], "Withdrawal Queue");
            assertEq(lbl[1], "rsETH");
            if (positions[i].isLocked) {
                locked += positions[i].amount;
                sawLocked = true;
                assertEq(positions[i].positionInstanceId, bytes32(uint256(1)), "locked leg carries nonce 1");
            } else {
                claimable += positions[i].amount;
                sawClaimable = true;
                assertEq(positions[i].positionInstanceId, bytes32(uint256(0)), "claimable leg carries nonce 0");
            }
        }
        assertTrue(sawClaimable && sawLocked, "exactly one claimable + one locked leg present");
        assertEq(claimable, 3e18, "nonce 0 claimable");
        assertEq(locked, 2e18, "nonce 1 locked");

        // NAV-total invariance for the asset.
        (uint256 agg,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(claimable + locked, agg, "sum of legs == old aggregate for the asset");
    }

    function test_getAdapterPositions_dropsUnregisteredAsset() public {
        // A request exists on an asset Kelp supports but NAV does not register → excluded from positions,
        // even though the raw owed amount is still readable via getAdapterBalanceForAsset.
        manager.pushRequest(address(unregistered), alice, 9e18);

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(unregistered));
        assertEq(amount, 9e18, "raw owed is still reported per-asset");

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 0, "Unregistered underlying must not produce a position");
    }

    function test_getAdapterPositions_filtersByAsset() public {
        manager.pushRequest(address(weth), alice, 4e18);
        manager.pushRequest(address(steth), alice, 5e18);

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(usdc));
        assertEq(positions.length, 0, "Filter on a non-queue asset yields empty");

        positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 1);
        assertEq(positions[0].balanceAsset.asset, address(steth));
        assertEq(positions[0].amount, 5e18);
        string[] memory lbl = adapter.positionLabels(positions[0].positionId);
        assertEq(lbl.length, 2);
        assertEq(lbl[0], "Withdrawal Queue");
        assertEq(lbl[1], "rsETH");
        assertEq(positions[0].positionInstanceId, bytes32(uint256(0)));
    }

    function test_getAdapterPositions_perRequestLegsAndLabels() public {
        // Two requests of the SAME state (both locked, default cursor 0) on the same asset must now emit TWO separate
        // legs — one per request — each carrying its own userNonce in the last label, all sharing the static positionId.
        manager.pushRequest(address(steth), alice, 2e18); // nonce 0
        manager.pushRequest(address(steth), alice, 3e18); // nonce 1

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(steth));
        assertEq(positions.length, 2, "one leg per request, even at the same isLocked state");

        bytes memory expectedId = abi.encode(address(manager));
        bool saw0;
        bool saw1;
        uint256 sum;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAsset.asset, address(steth));
            assertEq(positions[i].positionId, expectedId, "all legs share the static positionId");
            assertTrue(positions[i].isLocked, "both pending -> locked");
            sum += positions[i].amount;
            if (positions[i].positionInstanceId == bytes32(uint256(0))) {
                saw0 = true;
                assertEq(positions[i].amount, 2e18);
            }
            if (positions[i].positionInstanceId == bytes32(uint256(1))) {
                saw1 = true;
                assertEq(positions[i].amount, 3e18);
            }
        }
        assertTrue(saw0 && saw1, "each request id surfaced as its own positionInstanceId");

        // NAV-total invariance: per-request legs still sum to the aggregate balance method.
        (uint256 agg,) = adapter.getAdapterBalanceForAsset(alice, address(steth));
        assertEq(sum, agg, "sum of per-request legs == aggregate balance");
    }

    // ---- IPositionDescribable ----

    /// @dev Configuration-view probe: a consumer describing configuration has no positionId, so it can only call
    ///      `positionLabels("")`. This adapter's breadcrumb is positionId-independent and it emits a single
    ///      positionId (the per-request id rides in `positionInstanceId`, not the label), so the probe answers with
    ///      the full constant breadcrumb. What this pins is that the probe never silently collapses to `[]` — a
    ///      positionId-derived leaf added later must still return at least the `"Withdrawal Queue"` category per
    ///      the `_labels` empty-leaf convention, and this assertion should then be relaxed, not deleted.
    function test_positionLabels_emptyProbe_returnsTheConstantShape() public view {
        string[] memory labels = adapter.positionLabels("");
        assertEq(labels.length, 2);
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "rsETH");
    }
}

/// @notice An expensive live `getExpectedAssetAmount` read must never make the WHOLE adapter — its healthy unlocked
///         leg included — vanish from a successful NAV read.
/// @dev Pins the adapter's composition with `StaticCallLib.probeWordMetered`: the starvation classification lives
///      in that library, and the adapter only decides what each verdict does to the NAV (a genuine revert values
///      the pending request 0; starvation raises `ExpectedAssetAmountGasExhausted`). That raise must happen in the
///      frame `PriceFeedLib._getAdapterPositions`'s per-adapter guard forwarded to — NOT inside the adapter's
///      `buildPositionsSelf` self-call, whose 63/64 slice would put the raise at ~0.861 of the guard's stipend,
///      below its 7/8, and a burn between the two would reach the guard as a benign revert and drop every leg
///      from a read that succeeds with clean flags. Real NAVCalculator rather than a copy of its guard, so the
///      test follows the guard if it moves.
contract KelpWithdrawalQueueNAVBandTest is SuperTest {
    KelpWithdrawalQueueBalanceAdapter internal adapter;
    MockLRTWithdrawalManager internal manager;
    MockLRTOracle internal lrtOracle;

    /// @dev The fixed gas limit of every read in the sweep.
    uint256 internal constant BUDGET = 3_000_000;

    /// @dev Sweep bounds and step. The bounds straddle the guard's flip at this budget with margin for compiler
    ///      gas drift; the step is several times finer than the ~0.861-vs-0.875 band, so a composition that
    ///      classified against a self-call slice instead of the guard's frame lands inside it.
    uint256 internal constant BURN_FROM = 2_000_000;
    uint256 internal constant BURN_TO = 2_800_000;
    uint256 internal constant BURN_STEP = 5_000;

    function setUp() public {
        setupAll();
        MockLRTConfig config = new MockLRTConfig();
        address[] memory supported = new address[](1);
        // `weth` is registered and priced on the SuperTest NAV.
        supported[0] = address(weth);
        config.setSupportedAssetList(supported);
        lrtOracle = new MockLRTOracle();
        config.setOracle(address(lrtOracle));
        manager = new MockLRTWithdrawalManager(address(config));
        adapter = new KelpWithdrawalQueueBalanceAdapter(address(manager), address(nav));
        vm.prank(navCalculatorManager);
        nav.addBalanceAdapters(aa(address(adapter)));
        manager.pushRequest(address(weth), safe, 2.9e18); // nonce 0 — unlocked
        manager.pushRequest(address(weth), safe, 1e18); // nonce 1 — pending
        manager.setNextLockedNonce(address(weth), 1);
    }

    /// @notice For every burn at a fixed gas limit, the NAV read either keeps exactly the unlocked leg (the pending
    ///         read genuinely reverted and is valued 0) or reverts `AdapterGasExhausted`.
    /// @dev The two `saw*` assertions keep the sweep honest: it must reach both regimes, or it is not bracketing
    ///      anything.
    function test_expensiveLiveReadSweep_neverDropsTheUnlockedLeg() public {
        _sweep(false);
    }

    /// @notice The same guarantee for the oracle `paused()` read that gates the pending requests: a genuine
    ///         (expensive) revert values them 0 and keeps the unlocked leg; starvation surfaces as
    ///         `AdapterGasExhausted`.
    function test_expensivePausedReadSweep_neverDropsTheUnlockedLeg() public {
        _sweep(true);
    }

    /// @dev Sweeps a burn-then-revert on the live cap read (`onPausedRead == false`) or on `paused()`.
    function _sweep(bool onPausedRead) internal {
        bool sawUnlockedLeg;
        bool sawAdapterExhausted;
        for (uint256 burn = BURN_FROM; burn <= BURN_TO; burn += BURN_STEP) {
            if (onPausedRead) lrtOracle.setBurnThenRevert(burn);
            else manager.setBurnThenRevert(burn);
            try nav.getAccountPositions{gas: BUDGET}(safe, address(0)) returns (INAVCalculator.Position[] memory p) {
                uint256 legs;
                uint256 amount;
                for (uint256 i; i < p.length; ++i) {
                    if (p[i].balanceAdapter == address(adapter)) {
                        ++legs;
                        amount = p[i].amount;
                    }
                }
                assertEq(legs, 1, string.concat("successful read without exactly one leg at burn ", vm.toString(burn)));
                assertEq(amount, 2.9e18, "the surviving leg is the unlocked one");
                sawUnlockedLeg = true;
            } catch (bytes memory err) {
                assertEq(
                    bytes4(err),
                    INAVCalculator.AdapterGasExhausted.selector,
                    string.concat("a failed read must be AdapterGasExhausted at burn ", vm.toString(burn))
                );
                sawAdapterExhausted = true;
            }
        }
        assertTrue(sawUnlockedLeg, "the sweep must reach a genuine revert that keeps the unlocked leg");
        assertTrue(sawAdapterExhausted, "the sweep must reach a starvation the NAV read surfaces");
    }
}
