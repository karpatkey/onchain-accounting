// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.sol";
import {
    StaderWithdrawalQueueBalanceAdapter
} from "src/balances/BalanceAdapters/StaderWithdrawalQueueBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {InvalidArguments, NotAContract} from "src/errors.sol";
import {SuperTest} from "test/SuperTest.sol";
import {aa} from "test/helpers/AdapterArray.sol";

/// @notice Minimal mock of Stader's UserWithdrawalManager for the plain (on-chain-enumerating) adapter.
/// @dev Models the two reads the adapter uses: `getRequestIdsByUser(owner)` (the live, claim-pruned id array) and the
///      `userWithdrawRequests(id)` public mapping getter. `addRequest` records a request AND appends its id to the
///      owner's enumeration, mirroring Stader's `requestWithdraw`.
contract MockUserWithdrawalManager {
    struct Info {
        address owner;
        uint256 ethXAmount;
        uint256 ethExpected;
        uint256 ethFinalized;
        uint256 requestBlock;
    }

    mapping(uint256 => Info) public userWithdrawRequests;
    mapping(address => uint256[]) private _ids;

    /// @notice The StaderConfig the adapter derives the StakePoolManager from (auto-getter matches `staderConfig()`).
    address public staderConfig;

    function setStaderConfig(address config) external {
        staderConfig = config;
    }

    function getRequestIdsByUser(address owner) external view returns (uint256[] memory) {
        return _ids[owner];
    }

    /// @dev Record a request owned by `owner` and append it to `owner`'s enumeration (as `requestWithdraw` would).
    function addRequest(address owner, uint256 id, uint256 ethExpected, uint256 ethFinalized) external {
        userWithdrawRequests[id] = Info(owner, 1e18, ethExpected, ethFinalized, 0);
        _ids[owner].push(id);
    }

    /// @dev Append `id` to `arrayOwner`'s enumeration but record the request under a DIFFERENT on-chain owner — models
    ///      an inconsistency the adapter must defend against by re-checking `owner == account` per request.
    function addForeignRequest(address arrayOwner, uint256 id, address infoOwner, uint256 ethExpected) external {
        userWithdrawRequests[id] = Info(infoOwner, 1e18, ethExpected, 0, 0);
        _ids[arrayOwner].push(id);
    }

    /// @dev Append `count` pending requests to `owner`'s enumeration (to exercise the read cap).
    function bloat(address owner, uint256 count, uint256 ethExpectedEach) external {
        uint256 next = _ids[owner].length + 1;
        for (uint256 i; i < count; i++) {
            uint256 id = next + i;
            userWithdrawRequests[id] = Info(owner, 1e18, ethExpectedEach, 0, 0);
            _ids[owner].push(id);
        }
    }
}

/// @notice Mock StaderStakePoolManager — `previewWithdraw` returns a settable value (the live ETHx→ETH re-conversion),
///         or fails cheaply (`shouldRevert`), by burning everything (`burnAll`), or after burning a set amount
///         (`burnThenRevert`).
///         Default `type(uint256).max` so the pending cap `min(ethExpected, preview)` never bites (picks ethExpected),
///         keeping the non-cap tests unaffected; a test lowers it to exercise the cap.
contract MockStaderStakePoolManager {
    uint256 public previewReturn = type(uint256).max;
    bool public shouldRevert;
    bool public burnAll;
    uint256 public burnThenRevert;

    function setPreviewReturn(uint256 v) external {
        previewReturn = v;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function setBurnAll(bool v) external {
        burnAll = v;
    }

    function setBurnThenRevert(uint256 v) external {
        burnThenRevert = v;
    }

    function previewWithdraw(uint256) external view returns (uint256) {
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
        require(!shouldRevert, "preview revert");
        return previewReturn;
    }
}

/// @notice Mock StaderConfig — only the getter the adapter derives the StakePoolManager from.
contract MockStaderConfig {
    address public stakePoolManager;

    constructor(address spm) {
        stakePoolManager = spm;
    }

    function getStakePoolManager() external view returns (address) {
        return stakePoolManager;
    }
}

/// @title StaderWithdrawalQueueBalanceAdapter unit tests (plain, on-chain enumeration via getRequestIdsByUser)
contract StaderWithdrawalQueueBalanceAdapterTest is BalanceAdapterTestBase {
    StaderWithdrawalQueueBalanceAdapter public adapter;
    MockUserWithdrawalManager public manager;
    MockStaderStakePoolManager public spm;

    address holder = makeAddr("holder");
    address other = makeAddr("other");

    function setUp() public override {
        super.setUp();
        manager = new MockUserWithdrawalManager();
        spm = new MockStaderStakePoolManager();
        manager.setStaderConfig(address(new MockStaderConfig(address(spm))));
        adapter = new StaderWithdrawalQueueBalanceAdapter(address(manager), address(weth), address(balances));
    }

    // ---- Constructor ----

    function test_constructor_revertsOnZeroManager() public {
        vm.expectRevert(InvalidArguments.selector);
        new StaderWithdrawalQueueBalanceAdapter(address(0), address(weth), address(balances));
    }

    function test_constructor_revertsWhenManagerNotContract() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "UserWithdrawalManager"));
        new StaderWithdrawalQueueBalanceAdapter(makeAddr("eoa"), address(weth), address(balances));
    }

    function test_constructor_revertsOnZeroUnderlying() public {
        vm.expectRevert(InvalidArguments.selector);
        new StaderWithdrawalQueueBalanceAdapter(address(manager), address(0), address(balances));
    }

    function test_constructor_revertsWhenNavNotContract() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "NAVCalculator"));
        new StaderWithdrawalQueueBalanceAdapter(address(manager), address(weth), makeAddr("eoa"));
    }

    function test_immutables() public view {
        assertEq(address(adapter.USER_WITHDRAWAL_MANAGER()), address(manager));
        assertEq(adapter.UNDERLYING_TOKEN(), address(weth));
    }

    // ---- Balances ----

    function test_noRequests_reportsZero() public view {
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 0);
        assertEq(isDebt, false);
        assertEq(adapter.getAdapterPositions(holder, address(0)).length, 0);
    }

    function test_zeroAccount_reportsZero() public view {
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(address(0), address(weth));
        assertEq(amount, 0);
        assertEq(adapter.getAdapterPositions(address(0), address(0)).length, 0);
    }

    function test_pendingRequest_valuedAtEthExpected_locked() public {
        manager.addRequest(holder, 8196, 5 ether, 0); // pending: ethFinalized == 0

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 5 ether);

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(holder, address(0));
        assertEq(p.length, 1);
        assertEq(p[0].amount, 5 ether);
        assertEq(p[0].isDebt, false);
        assertEq(uint256(p[0].positionKind), uint256(PositionKind.Supplied));
        assertEq(p[0].isLocked, true, "pending => locked");
        assertEq(p[0].balanceAdapter, address(adapter));
        assertEq(p[0].protocolId, ProtocolIds.STADER);
        assertEq(p[0].protocolSubId, ProtocolIds.STADER_WITHDRAWAL);
        assertEq(p[0].positionId, abi.encode(address(manager)));
        assertEq(p[0].positionInstanceId, bytes32(uint256(8196)));
    }

    /// @notice A pending request is capped at the LIVE re-conversion when the ETHx/ETH rate has dropped below the
    ///         request-time estimate: owed = min(ethExpected, previewWithdraw(ethXAmount)). When the live value is
    ///         higher, the (lower) request-time estimate stands — never an over-report.
    function test_pendingRequest_cappedByLiveRate() public {
        manager.addRequest(holder, 8196, 5 ether, 0); // pending, ethExpected 5e18 (mock ethXAmount 1e18)

        spm.setPreviewReturn(3 ether); // live re-conversion dropped below the request-time estimate
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 3 ether, "pending capped at the live value on a rate drop");

        spm.setPreviewReturn(9 ether); // live value above the estimate → estimate retained
        (amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 5 ether, "request-time estimate retained when the live value is higher");
    }

    /// @notice A live re-conversion that genuinely reverts values the pending request at 0 — never at the
    ///         unslashed request-time estimate — and omits its leg, while the finalized request still reports.
    function test_pendingRequest_liveRevert_reportsZeroAndOmitsLeg() public {
        manager.addRequest(holder, 1, 0, 3 ether); // finalized
        manager.addRequest(holder, 8196, 5 ether, 0); // pending
        manager.addRequest(other, 8197, 5 ether, 0); // pending-only account
        spm.setShouldRevert(true);

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 3 ether, "pending request contributes nothing when previewWithdraw reverts");

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(holder, address(0));
        assertEq(p.length, 1, "no zero-amount leg for the unvalued pending request");
        assertEq(p[0].amount, 3 ether);
        assertEq(p[0].isLocked, false, "the surviving leg is the finalized one");

        (address[] memory assets,,) = adapter.getAdapterBalances(other);
        assertEq(assets.length, 0, "a pending-only account reports no balance");
        assertEq(adapter.getAdapterPositions(other, address(0)).length, 0, "and no legs");
    }

    /// @notice A live re-conversion starved of gas must make the whole read fail, on both surfaces — not report
    ///         the finalized leg with the pending request silently missing.
    function test_pendingRequest_starvedLiveRead_reverts() public {
        manager.addRequest(holder, 1, 0, 3 ether); // finalized
        manager.addRequest(holder, 8196, 5 ether, 0); // pending
        spm.setBurnAll(true);

        // Selector only: budget/consumed are whatever the capped frame held. The cap keeps the bomb from burning
        // the configured 1 GiB test gas limit.
        vm.expectPartialRevert(StaderWithdrawalQueueBalanceAdapter.PreviewWithdrawGasExhausted.selector);
        adapter.getAdapterPositions{gas: 10_000_000}(holder, address(0));

        vm.expectPartialRevert(StaderWithdrawalQueueBalanceAdapter.PreviewWithdrawGasExhausted.selector);
        adapter.getAdapterBalanceForAsset{gas: 10_000_000}(holder, address(weth));
    }

    function test_finalizedRequest_valuedAtEthFinalized_notLocked() public {
        manager.addRequest(holder, 8197, 5 ether, 3 ether); // finalized: exact ethFinalized takes precedence

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 3 ether, "finalized uses ethFinalized, not ethExpected");

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(holder, address(0));
        assertEq(p.length, 1);
        assertEq(p[0].amount, 3 ether);
        assertEq(p[0].isLocked, false, "finalized => claimable");
    }

    function test_multipleRequests_summedAndOnePerLeg() public {
        manager.addRequest(holder, 1, 5 ether, 0); // pending
        manager.addRequest(holder, 2, 0, 3 ether); // finalized

        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 8 ether);

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(holder, address(0));
        assertEq(p.length, 2);
    }

    function test_wrongAsset_reportsZero() public {
        manager.addRequest(holder, 1, 5 ether, 0);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(usdc));
        assertEq(amount, 0);
    }

    function test_assetFilterMismatch_noPositions() public {
        manager.addRequest(holder, 1, 5 ether, 0);
        assertEq(adapter.getAdapterPositions(holder, address(usdc)).length, 0);
    }

    /// @notice Defensive: a request in the account's enumeration whose on-chain owner is someone else contributes 0.
    function test_foreignOwnedRequest_contributesZero() public {
        manager.addForeignRequest(holder, 9, other, 5 ether);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 0);
        assertEq(adapter.getAdapterPositions(holder, address(0)).length, 0);
    }

    /// @notice There is no adapter-level cap: a large live-request list is read in full (every request contributes its
    ///         real, claimable value). A griefed queue makes the read expensive but never zeroes a real balance — see the
    ///         contract NatSpec / docs/operations/stader-withdrawal-queue-griefing.md.
    function test_largeList_readInFull() public {
        manager.bloat(holder, 600, 1 ether); // well beyond the old 500 cap and toward Stader's 1000 ceiling
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(holder, address(weth));
        assertEq(amount, 600 ether, "every request is summed, not skipped");
        assertEq(adapter.getAdapterPositions(holder, address(0)).length, 600, "one leg per request");
    }

    // ---- IPositionDescribable / ERC165 ----

    function test_protocolName() public view {
        assertEq(adapter.protocolName(), "Stader");
    }

    /// @dev Configuration-view probe: a consumer describing configuration has no positionId, so it can only call
    ///      `positionLabels("")`. This adapter's breadcrumb is positionId-independent and it emits a single
    ///      positionId (the per-request id rides in `positionInstanceId`, not the label), so the probe answers with
    ///      the full constant breadcrumb. What this pins is that the probe never silently collapses to `[]` — a
    ///      positionId-derived leaf added later must still return at least the `"Withdrawal Queue"` category per
    ///      the `_labels` empty-leaf convention, and this assertion should then be relaxed, not deleted.
    function test_positionLabels() public view {
        string[] memory labels = adapter.positionLabels("");
        assertEq(labels.length, 2);
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "ETHx");
    }

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(adapter.supportsInterface(0xffffffff));
    }
}

/// @title Stader withdrawal queue gas band, through the real NAV read
/// @notice An expensive live `previewWithdraw` must never make the WHOLE adapter — its healthy finalized leg
///         included — vanish from a successful NAV read.
/// @dev Pins the adapter's composition with `StaticCallLib.probeWordMetered`, not a threshold of its own: the
///      starvation classification lives in that library, and `_cappedPending` only decides what each verdict does
///      to the NAV (a genuine revert values the pending request 0; starvation raises `PreviewWithdrawGasExhausted`).
///      The raise happens inline in the adapter's frame, beneath `PriceFeedLib._getAdapterPositions`'s per-adapter
///      guard, which scores a failed adapter by the gas it consumed against the stipend it forwarded. If the raise
///      did not imply that guard's 7/8 — e.g. a read moved behind its own try/catch and measured against the 63/64
///      slice it forwards (~0.861 of the frame) — a burn between the two would reach the guard as a benign revert
///      and drop every leg from a read that succeeds with clean flags. Real NAVCalculator rather than a copy of its
///      guard, so the test follows the guard if it moves.
contract StaderWithdrawalQueueNavBandTest is SuperTest {
    StaderWithdrawalQueueBalanceAdapter internal adapter;
    MockStaderStakePoolManager internal spm;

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
        MockUserWithdrawalManager manager = new MockUserWithdrawalManager();
        spm = new MockStaderStakePoolManager();
        manager.setStaderConfig(address(new MockStaderConfig(address(spm))));
        // `weth` is registered and priced on the SuperTest NAV; it stands in for the native-ETH payout.
        adapter = new StaderWithdrawalQueueBalanceAdapter(address(manager), address(weth), address(nav));
        vm.prank(navCalculatorManager);
        nav.addBalanceAdapters(aa(address(adapter)));
        manager.addRequest(safe, 1, 0, 3 ether); // finalized
        manager.addRequest(safe, 8196, 5 ether, 0); // pending
    }

    /// @notice For every burn at a fixed gas limit, the NAV read either keeps the finalized leg (the pending read
    ///         genuinely reverted and is valued 0) or reverts `AdapterGasExhausted`.
    /// @dev The two `saw*` assertions keep the sweep honest: it must reach both regimes, or it is not bracketing
    ///      anything.
    function test_expensiveLiveReadSweep_neverDropsTheFinalizedLeg() public {
        bool sawFinalizedLeg;
        bool sawAdapterExhausted;
        for (uint256 burn = BURN_FROM; burn <= BURN_TO; burn += BURN_STEP) {
            spm.setBurnThenRevert(burn);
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
                assertEq(amount, 3 ether, "the surviving leg is the finalized one");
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
