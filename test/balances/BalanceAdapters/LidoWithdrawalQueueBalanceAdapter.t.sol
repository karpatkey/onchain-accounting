// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {NotAContract} from "src/errors.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.sol";
import {
    LidoWithdrawalQueueBalanceAdapter,
    ILidoWithdrawalQueue
} from "src/balances/BalanceAdapters/LidoWithdrawalQueueBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {SuperTest} from "test/SuperTest.sol";
import {aa} from "test/helpers/AdapterArray.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @notice Mock stETH: `getPooledEthByShares` at a settable rate, or failing in one of three ways.
/// @dev The default rate is 1.05 ETH per share — a positive rebase since every request in these tests — so a
///      pending request's live value sits strictly ABOVE its request-time `amountOfStETH` and the adapter's min
///      must pick the request amount. A `max` in place of the min would fail every pending-value assertion.
contract MockStETH {
    uint256 public pooledEthPerShare = 1.05e18;
    bool public shouldRevert;
    bool public burnAll;
    uint256 public burnThenRevert;

    function setPooledEthPerShare(uint256 v) external {
        pooledEthPerShare = v;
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

    function getPooledEthByShares(uint256 shares) external view returns (uint256) {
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
        require(!shouldRevert, "steth revert");
        return shares * pooledEthPerShare / 1e18;
    }
}

/// @notice Minimal mock of Lido's WithdrawalQueueERC721.
/// @dev Mirrors the view methods the adapter reads: `balanceOf`, `getWithdrawalRequests`,
///      `getWithdrawalStatus`, `getLastCheckpointIndex`, `findCheckpointHints`, `getClaimableEther`, and
///      `STETH()` (resolved once by the adapter's constructor; settable, or made to revert, for its tests).
contract MockLidoWithdrawalQueue {
    mapping(address => uint256[]) private _ids;
    mapping(uint256 => ILidoWithdrawalQueue.WithdrawalRequestStatus) private _status;
    mapping(uint256 => uint256) private _claimable; // exact claimable ETH for finalized requests
    address private _steth;
    bool private _stethReverts;

    function setSteth(address steth) external {
        _steth = steth;
    }

    function setStethReverts(bool v) external {
        _stethReverts = v;
    }

    // forge-lint: disable-next-line(mixed-case-function) -- mirrors Lido's getter name
    function STETH() external view returns (address) {
        require(!_stethReverts, "no STETH");
        return _steth;
    }

    /// @notice Push a not-yet-finalized request (adapter values it at min(live share value, amountOfStETH)).
    function pushRequest(address owner, uint256 id, uint256 amountOfStETH, bool isClaimed) external {
        _ids[owner].push(id);
        _status[id] = ILidoWithdrawalQueue.WithdrawalRequestStatus({
            amountOfStETH: amountOfStETH,
            amountOfShares: amountOfStETH, // 1:1 at request time; MockStETH's rate is a share's value now
            owner: owner,
            timestamp: 0,
            isFinalized: false,
            isClaimed: isClaimed
        });
    }

    /// @notice Push a finalized, un-claimed request whose exact claimable ETH may differ from amountOfStETH.
    function pushFinalizedRequest(address owner, uint256 id, uint256 amountOfStETH, uint256 claimableEth) external {
        _ids[owner].push(id);
        _status[id] = ILidoWithdrawalQueue.WithdrawalRequestStatus({
            amountOfStETH: amountOfStETH,
            amountOfShares: amountOfStETH,
            owner: owner,
            timestamp: 0,
            isFinalized: true,
            isClaimed: false
        });
        _claimable[id] = claimableEth;
    }

    function balanceOf(address owner) external view returns (uint256) {
        return _ids[owner].length;
    }

    function getWithdrawalRequests(address owner) external view returns (uint256[] memory) {
        return _ids[owner];
    }

    function getWithdrawalStatus(uint256[] calldata requestIds)
        external
        view
        returns (ILidoWithdrawalQueue.WithdrawalRequestStatus[] memory statuses)
    {
        statuses = new ILidoWithdrawalQueue.WithdrawalRequestStatus[](requestIds.length);
        for (uint256 i = 0; i < requestIds.length; i++) {
            statuses[i] = _status[requestIds[i]];
        }
    }

    function getLastCheckpointIndex() external pure returns (uint256) {
        return 1; // non-zero so the adapter takes the claimable-ETH path
    }

    function findCheckpointHints(uint256[] calldata requestIds, uint256, uint256)
        external
        view
        returns (uint256[] memory hints)
    {
        hints = new uint256[](requestIds.length);
        uint256 prev = 0;
        for (uint256 i = 0; i < requestIds.length; i++) {
            // mirror Lido: reverts unless the id array is ascending-sorted
            require(requestIds[i] >= prev, "RequestIdsNotSorted");
            prev = requestIds[i];
            // a hint exists only for finalized requests, else 0
            if (_status[requestIds[i]].isFinalized) hints[i] = 1;
        }
    }

    function getClaimableEther(uint256[] calldata requestIds, uint256[] calldata)
        external
        view
        returns (uint256[] memory claimableEthValues)
    {
        claimableEthValues = new uint256[](requestIds.length);
        for (uint256 i = 0; i < requestIds.length; i++) {
            ILidoWithdrawalQueue.WithdrawalRequestStatus storage s = _status[requestIds[i]];
            // mirror Lido: claimable only for finalized & un-claimed requests
            if (s.isFinalized && !s.isClaimed) claimableEthValues[i] = _claimable[requestIds[i]];
        }
    }
}

/// @title LidoWithdrawalQueueBalanceAdapter unit tests
contract LidoWithdrawalQueueBalanceAdapterTest is BalanceAdapterTestBase {
    string internal constant POSITION_DETAIL_BASE =
        "{\"protocol\":\"Lido\",\"product\":\"Staking\",\"name\":\"stETH Withdrawal Queue\"";
    string internal constant POSITION_DETAIL_FULL =
        "{\"protocol\":\"Lido\",\"product\":\"Staking\",\"name\":\"stETH Withdrawal Queue\",\"type\":\"Staking\"}";

    LidoWithdrawalQueueBalanceAdapter public adapter;
    MockLidoWithdrawalQueue public queue;
    MockStETH public steth;

    // `weth` (registered in the base) stands in for the native-ETH payout as the underlying.
    function setUp() public override {
        super.setUp();
        queue = new MockLidoWithdrawalQueue();
        steth = new MockStETH();
        queue.setSteth(address(steth));
        adapter = new LidoWithdrawalQueueBalanceAdapter(address(queue), address(weth), address(balances));
    }

    // ---- Constructor ----

    function test_constructor_revertsOnZeroQueue() public {
        vm.expectRevert(InvalidArguments.selector);
        new LidoWithdrawalQueueBalanceAdapter(address(0), address(weth), address(balances));
    }

    function test_constructor_revertsOnZeroUnderlying() public {
        vm.expectRevert(InvalidArguments.selector);
        new LidoWithdrawalQueueBalanceAdapter(address(queue), address(0), address(balances));
    }

    function test_constructor_revertsWhenQueueNotContract() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "WithdrawalQueue"));
        new LidoWithdrawalQueueBalanceAdapter(eoa, address(weth), address(balances));
    }

    function test_constructor_revertsWhenNAVNotContract() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "NAVCalculator"));
        new LidoWithdrawalQueueBalanceAdapter(address(queue), address(weth), eoa);
    }

    /// @notice A queue whose `STETH()` is not a contract must fail the deploy: deployed, every pending request
    ///         would read back as "no answer" and be valued 0 for the adapter's whole life.
    function test_constructor_revertsWhenStethNotContract() public {
        MockLidoWithdrawalQueue q = new MockLidoWithdrawalQueue();
        q.setSteth(makeAddr("eoa"));
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "StETH"));
        new LidoWithdrawalQueueBalanceAdapter(address(q), address(weth), address(balances));
    }

    /// @notice A queue whose `STETH()` reverts must fail the deploy rather than leave the live cap unresolvable.
    function test_constructor_revertsWhenStethReadReverts() public {
        MockLidoWithdrawalQueue q = new MockLidoWithdrawalQueue();
        q.setStethReverts(true);
        vm.expectRevert(bytes("no STETH"));
        new LidoWithdrawalQueueBalanceAdapter(address(q), address(weth), address(balances));
    }

    // ---- Interface ----

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(adapter.supportsInterface(0xdeadbeef));
    }

    function test_underlyingAssetsSupported() public view {
        address[] memory assets = adapter.underlyingAssetsSupported();
        assertEq(assets.length, 1);
        assertEq(assets[0], address(weth));
    }

    // ---- getAdapterBalanceForAsset ----

    function test_getAdapterBalanceForAsset_zeroAsset() public view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(0));
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_unsupportedAsset() public view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(usdc));
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_zeroAccount() public view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(address(0), address(weth));
        assertEq(amount, 0);
    }

    function test_getAdapterBalanceForAsset_singleOpenRequest() public {
        queue.pushRequest(alice, 1, 2.5e18, false);
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 2.5e18);
        assertFalse(isDebt);
    }

    function test_getAdapterBalanceForAsset_multipleRequestsSummed() public {
        queue.pushRequest(alice, 1, 2.5e18, false);
        queue.pushRequest(alice, 2, 1.1e18, false);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 3.6e18);
    }

    // ---- Pending requests: the live share-value cap ----

    /// @notice After a negative rebase the live share value drops below the request-time `amountOfStETH`, and Lido
    ///         will pay at most that live value — the pending request must report it, not the stale amount.
    function test_pendingRequest_negativeRebase_reportsLiveShareValue() public {
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18);
        queue.pushRequest(alice, 2, 2e18, false);
        steth.setPooledEthPerShare(0.9e18); // 2e18 shares now back 1.8 ETH

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 2.9e18 + 1.8e18, "pending capped at the live share value");

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(weth));
        assertEq(positions.length, 2);
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].isLocked) {
                assertEq(positions[i].amount, 1.8e18, "locked leg carries the live value");
            } else {
                assertEq(positions[i].amount, 2.9e18, "finalized leg unaffected by the live cap");
            }
        }
    }

    /// @notice A live read that genuinely reverts values the pending request at 0 — never at the unslashed
    ///         request-time amount — and omits its leg, while the finalized request still reports.
    function test_pendingRequest_liveRevert_reportsZeroAndOmitsLeg() public {
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18);
        queue.pushRequest(alice, 2, 1e18, false);
        queue.pushRequest(bob, 3, 1e18, false);
        steth.setShouldRevert(true);

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 2.9e18, "pending request contributes nothing when the live read reverts");

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(weth));
        assertEq(positions.length, 1, "no zero-amount leg for the unvalued pending request");
        assertEq(positions[0].amount, 2.9e18);
        assertFalse(positions[0].isLocked, "the surviving leg is the finalized one");

        (address[] memory assets,,) = adapter.getAdapterBalances(bob);
        assertEq(assets.length, 0, "a pending-only account reports no balance");
        assertEq(adapter.getAdapterPositions(bob, address(0)).length, 0, "and no legs");
    }

    /// @notice A live read starved of gas must make the whole read fail, on both surfaces — not report the
    ///         finalized leg with the pending request silently missing.
    function test_pendingRequest_starvedLiveRead_reverts() public {
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18);
        queue.pushRequest(alice, 2, 1e18, false);
        steth.setBurnAll(true);

        // Selector only: budget/consumed are whatever the capped frame held. The cap keeps the bomb from burning
        // the configured 1 GiB test gas limit.
        vm.expectPartialRevert(LidoWithdrawalQueueBalanceAdapter.PooledEthGasExhausted.selector);
        adapter.getAdapterPositions{gas: 10_000_000}(alice, address(0));

        vm.expectPartialRevert(LidoWithdrawalQueueBalanceAdapter.PooledEthGasExhausted.selector);
        adapter.getAdapterBalanceForAsset{gas: 10_000_000}(alice, address(weth));
    }

    function test_getAdapterBalanceForAsset_finalizedUsesClaimableEth() public {
        // Finalized below amountOfStETH (e.g. after a negative rebase): the adapter must use the
        // exact claimable ETH for the finalized request, and amountOfStETH for the pending one.
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18); // finalized: claimable 2.9 < 3.0 stETH
        queue.pushRequest(alice, 2, 1e18, false); // pending: valued at amountOfStETH
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 2.9e18 + 1e18, "finalized uses claimable ETH; pending uses amountOfStETH");
    }

    function test_getAdapterBalanceForAsset_finalizedRequestsUnsortedOrder() public {
        // getWithdrawalRequests can return ids in non-ascending order (Lido's EnumerableSet does
        // swap-and-pop on claim). Lido's findCheckpointHints reverts on an unsorted batch, so the
        // adapter must resolve each finalized request's claimable ETH per-request. ids = [30, 20].
        queue.pushFinalizedRequest(alice, 30, 3e18, 2.95e18);
        queue.pushFinalizedRequest(alice, 20, 2e18, 2e18);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 2.95e18 + 2e18, "per-request hint lookup avoids the sorted-batch revert");
    }

    function test_getAdapterBalanceForAsset_skipsClaimed() public {
        queue.pushRequest(alice, 1, 2e18, true); // claimed
        queue.pushRequest(alice, 2, 3e18, false);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, 3e18, "Claimed request must be excluded");
    }

    function test_getAdapterBalanceForAsset_sumsLargeListInFull() public {
        // No adapter-level cap: a large (e.g. griefed / third-party-inflated) list is read in full — every
        // request is real, claimable ETH, so summing it all is the honest, over-report-safe answer. `n` is well
        // past the old 256 cap (regression guard: a re-introduced skip/truncate would drop this below n*1e18).
        uint256 n = 1000;
        for (uint256 i = 0; i < n; i++) {
            queue.pushRequest(alice, i + 1, 1e18, false);
        }
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(amount, n * 1e18, "large list is summed in full, never truncated or zeroed");
        // The positions path must emit the same count of legs — no silent cap on either surface.
        assertEq(adapter.getAdapterPositions(alice, address(0)).length, n, "one leg per request, uncapped");
    }

    // ---- getAdapterBalances ----

    function test_getAdapterBalances_zeroAccount() public view {
        (address[] memory assets,,) = adapter.getAdapterBalances(address(0));
        assertEq(assets.length, 0);
    }

    function test_getAdapterBalances_emptyForNoRequests() public view {
        (address[] memory assets,,) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 0);
    }

    function test_getAdapterBalances_singlePosition() public {
        queue.pushRequest(alice, 1, 4e18, false);
        (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt) = adapter.getAdapterBalances(alice);
        assertEq(assets.length, 1);
        assertEq(assets[0], address(weth));
        assertEq(amounts[0], 4e18);
        assertFalse(isDebt[0]);
    }

    // ---- getAdapterPositions ----

    function test_getAdapterPositions_zeroBalanceProducesEmpty() public view {
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 0);
    }

    function test_getAdapterPositions_filtersByAsset() public {
        queue.pushRequest(alice, 1, 5e18, false);

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(usdc));
        assertEq(positions.length, 0, "Filter mismatch should produce empty");

        positions = adapter.getAdapterPositions(alice, address(weth));
        // A single not-finalized request → one locked leg.
        assertEq(positions.length, 1);
        assertEq(positions[0].balanceAsset.asset, address(weth));
        assertEq(positions[0].balanceAdapter, address(adapter));
        assertEq(positions[0].amount, 5e18);
        assertFalse(positions[0].isDebt);
        assertTrue(positions[0].isLocked, "not-finalized request -> locked leg");
        assertEq(positions[0].positionId, abi.encode(address(queue)), "static positionId = withdrawal queue");
        // Static breadcrumb is positionId-derived (no ephemeral id); the request id rides in positionInstanceId.
        string[] memory lbl = adapter.positionLabels(positions[0].positionId);
        assertEq(lbl.length, 2);
        assertEq(lbl[0], "Withdrawal Queue");
        assertEq(lbl[1], "stETH");
        assertEq(positions[0].positionInstanceId, bytes32(uint256(1)));
    }

    function test_getAdapterPositions_perRequestLegsAndLabels() public {
        // Two requests of the SAME state (both pending/locked) must now emit TWO separate legs — one per request —
        // each carrying its own request id in positionInstanceId, all sharing the static positionId.
        queue.pushRequest(alice, 7, 2e18, false);
        queue.pushRequest(alice, 42, 3e18, false);

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(weth));
        assertEq(positions.length, 2, "one leg per request, even at the same isLocked state");

        bytes memory expectedId = abi.encode(address(queue));
        bool saw7;
        bool saw42;
        uint256 sum;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].positionId, expectedId, "all legs share the static positionId");
            assertTrue(positions[i].isLocked, "both pending -> locked");
            sum += positions[i].amount;
            if (positions[i].positionInstanceId == bytes32(uint256(7))) {
                saw7 = true;
                assertEq(positions[i].amount, 2e18);
            }
            if (positions[i].positionInstanceId == bytes32(uint256(42))) {
                saw42 = true;
                assertEq(positions[i].amount, 3e18);
            }
        }
        assertTrue(saw7 && saw42, "each request id surfaced as its own positionInstanceId");

        // NAV-total invariance: per-request legs still sum to the aggregate balance method.
        (uint256 agg,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(sum, agg, "sum of per-request legs == aggregate balance");
    }

    function test_getAdapterPositions_claimableOnlyLeg() public {
        // A single finalized request → one claimable leg (isLocked = false).
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18);
        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(weth));
        assertEq(positions.length, 1);
        assertEq(positions[0].amount, 2.9e18, "claimable leg uses exact getClaimableEther");
        assertFalse(positions[0].isLocked, "finalized request -> claimable leg");
        assertEq(positions[0].positionId, abi.encode(address(queue)));
    }

    function test_getAdapterPositions_mixedClaimableAndLocked() public {
        // One finalized (claimable) + one pending (locked) request → two legs sharing the static positionId,
        // told apart by isLocked. NAV total must equal the old single-aggregate (_ethOwed).
        queue.pushFinalizedRequest(alice, 1, 3e18, 2.9e18); // claimable 2.9
        queue.pushRequest(alice, 2, 1.5e18, false); // locked 1.5

        INAVCalculator.PositionBalance[] memory positions = adapter.getAdapterPositions(alice, address(weth));
        assertEq(positions.length, 2, "claimable + locked legs");

        bytes memory expectedId = abi.encode(address(queue));
        uint256 claimable;
        uint256 locked;
        bool sawClaimable;
        bool sawLocked;
        for (uint256 i = 0; i < positions.length; i++) {
            assertEq(positions[i].balanceAsset.asset, address(weth));
            assertEq(positions[i].balanceAdapter, address(adapter));
            assertFalse(positions[i].isDebt);
            assertEq(positions[i].positionId, expectedId, "both legs share the static positionId");
            if (positions[i].isLocked) {
                locked += positions[i].amount;
                sawLocked = true;
            } else {
                claimable += positions[i].amount;
                sawClaimable = true;
            }
        }
        assertTrue(sawClaimable && sawLocked, "exactly one claimable + one locked leg present");
        assertEq(claimable, 2.9e18, "claimable leg amount");
        assertEq(locked, 1.5e18, "locked leg amount");

        // NAV-total invariance: legs sum to the aggregate balance method's total.
        (uint256 agg,) = adapter.getAdapterBalanceForAsset(alice, address(weth));
        assertEq(claimable + locked, agg, "sum of legs == old aggregate");
    }

    function test_getAdapterPositions_emptyWhenAssetUnregistered() public {
        address unregistered = makeAddr("unregisteredAsset");
        LidoWithdrawalQueueBalanceAdapter freshAdapter =
            new LidoWithdrawalQueueBalanceAdapter(address(queue), unregistered, address(balances));
        queue.pushRequest(alice, 1, 5e18, false);

        INAVCalculator.PositionBalance[] memory positions = freshAdapter.getAdapterPositions(alice, address(0));
        assertEq(positions.length, 0, "Unregistered underlying should not produce positions");
    }

    // ---- IPositionDescribable ----

    /// @dev Configuration-view probe: a consumer describing configuration has no positionId, so it can only call
    ///      `positionLabels("")`. This adapter's breadcrumb is positionId-independent and it emits a single
    ///      positionId (the per-request id rides in `positionInstanceId`, not the label), so the probe answers with
    ///      the full constant breadcrumb. What this pins is that the probe never silently collapses to `[]` — the
    ///      failure mode is swapping the hardcoded "stETH" leaf for one decoded from `positionId` WITHOUT keeping
    ///      the `_labels` empty-leaf collapse, which returns [] and drops the adapter off the view. A leaf change
    ///      that preserves the `"Withdrawal Queue"` category is fine and should relax this assertion deliberately.
    function test_positionLabels_emptyProbe_returnsTheConstantShape() public view {
        string[] memory labels = adapter.positionLabels("");
        assertEq(labels.length, 2);
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "stETH");
    }
}

/// @title Lido withdrawal queue gas band, through the real NAV read
/// @notice An expensive live stETH read must never make the WHOLE adapter — its healthy finalized leg included —
///         vanish from a successful NAV read.
/// @dev Pins the adapter's composition with `StaticCallLib.probeWordMetered`, not a threshold of its own: the
///      starvation classification lives in that library, and `_cappedOwed` only decides what each verdict does to
///      the NAV (a genuine revert values the pending request 0; starvation raises `PooledEthGasExhausted`). The
///      raise happens inline in the adapter's frame, beneath `PriceFeedLib._getAdapterPositions`'s per-adapter
///      guard, which scores a failed adapter by the gas it consumed against the stipend it forwarded. If the raise
///      did not imply that guard's 7/8 — e.g. a read moved behind its own try/catch and measured against the 63/64
///      slice it forwards (~0.861 of the frame) — a burn between the two would reach the guard as a benign revert
///      and drop every leg from a read that succeeds with clean flags. Real NAVCalculator rather than a copy of its
///      guard, so the test follows the guard if it moves.
contract LidoWithdrawalQueueNavBandTest is SuperTest {
    LidoWithdrawalQueueBalanceAdapter internal adapter;
    MockStETH internal steth;

    /// @dev The fixed gas limit of every read in the sweep.
    uint256 internal constant BUDGET = 3_000_000;

    /// @dev Sweep bounds and step. The bounds straddle the guard's flip at this budget with margin for compiler
    ///      gas drift; the step is several times finer than the ~0.861-vs-0.875 band, so a composition that
    ///      classified against the forwarded slice instead of the frame lands inside it.
    uint256 internal constant BURN_FROM = 2_100_000;
    uint256 internal constant BURN_TO = 2_800_000;
    uint256 internal constant BURN_STEP = 5_000;

    function setUp() public {
        setupAll();
        MockLidoWithdrawalQueue queue = new MockLidoWithdrawalQueue();
        steth = new MockStETH();
        queue.setSteth(address(steth));
        // `weth` is registered and priced on the SuperTest NAV; it stands in for the native-ETH payout.
        adapter = new LidoWithdrawalQueueBalanceAdapter(address(queue), address(weth), address(nav));
        vm.prank(navCalculatorManager);
        nav.addBalanceAdapters(aa(address(adapter)));
        queue.pushFinalizedRequest(safe, 1, 3e18, 2.9e18);
        queue.pushRequest(safe, 2, 1e18, false);
    }

    /// @notice For every burn at a fixed gas limit, the NAV read either keeps the finalized leg (the pending read
    ///         genuinely reverted and is valued 0) or reverts `AdapterGasExhausted`.
    /// @dev The two `saw*` assertions keep the sweep honest: it must reach both regimes, or it is not bracketing
    ///      anything.
    function test_expensiveLiveReadSweep_neverDropsTheFinalizedLeg() public {
        bool sawFinalizedLeg;
        bool sawAdapterExhausted;
        for (uint256 burn = BURN_FROM; burn <= BURN_TO; burn += BURN_STEP) {
            steth.setBurnThenRevert(burn);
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
                assertEq(amount, 2.9e18, "the surviving leg is the finalized one");
                sawFinalizedLeg = true;
            } catch (bytes memory err) {
                assertEq(
                    bytes4(err),
                    INAVCalculator.AdapterGasExhausted.selector,
                    string.concat("a failed read must be AdapterGasExhausted at burn ", vm.toString(burn))
                );
                sawAdapterExhausted = true;
            }
        }
        assertTrue(sawFinalizedLeg, "the sweep must reach a genuine revert that keeps the finalized leg");
        assertTrue(sawAdapterExhausted, "the sweep must reach a starvation the NAV read surfaces");
    }
}
