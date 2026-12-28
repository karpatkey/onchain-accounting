// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {SingleAssetBalanceAdapterBase} from "../SingleAssetBalanceAdapterBase.sol";
import {IBalanceAdapter} from "../IBalanceAdapter.sol";
import {IPositionDescribable} from "../IPositionDescribable.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {RegisteredAssetLib} from "src/balances/RegisteredAssetLib.sol";
import {InvalidArguments} from "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

/// @title Lido Withdrawal Queue Balance Adapter
/// @author KPK
/// @notice Reports the ETH owed to an account from open requests in Lido's `WithdrawalQueueERC721`.
/// @dev When a user requests an unstake, stETH is locked and an ERC721 request id is minted. The
///      claim pays out **native ETH** (the stETH is burned), so the position is denominated in ETH —
///      not stETH — matching what the account actually receives (and pricing it via ETH/USD rather
///      than stETH/USD, so a stETH depeg can't mis-value a claim that settles in full ETH). While
///      queued the value is invisible to wallet/receipt-token adapters. This adapter enumerates the
///      account's request ids (`getWithdrawalRequests`), reads their status (`getWithdrawalStatus`),
///      and emits **one position per open request**, all under a single static positionId
///      (`abi.encode(address(WITHDRAWAL_QUEUE))`) denominated in `UNDERLYING_TOKEN` (native ETH). Each
///      request's `isLocked` reflects its own state — `false` for a finalized (claimable) request,
///      `true` for a not-yet-finalized one — and its ERC721 request id rides in the typed
///      `positionInstanceId` field, never in `positionId` (the id is
///      ephemeral — the NFT is burned on claim). `amountOfStETH` is fixed at request time and equals the
///      ETH paid on claim (verified on-chain; it can differ only on a negative rebase between request and
///      finalization, where Lido caps the payout — for finalized requests the exact `getClaimableEther`
///      is used). NAVCalculator prices each via the registered ETH feed; the balance methods
///      (`getAdapterBalances`) still report the summed total.
contract LidoWithdrawalQueueBalanceAdapter is SingleAssetBalanceAdapterBase {
    //
    // Constants
    //

    bytes32 private constant PROTOCOL_BRAND = ProtocolIds.LIDO;
    bytes32 private constant PROTOCOL_ID = ProtocolIds.LIDO;
    bytes32 private constant PROTOCOL_SUB_ID = ProtocolIds.LIDO_WITHDRAWAL;

    //
    // Errors
    //

    /// @notice Thrown when the live `getPooledEthByShares` read ran out of the gas it was given rather than
    ///         answering.
    /// @dev Valuing a starved read at 0 would return successfully with a pending request missing, and a read that
    ///      succeeds is invisible to `PriceFeedLib._getAdapterPositions`'s per-adapter gas guard, which only
    ///      classifies calls that fail. The read must fail instead. It is raised inline in this adapter's frame
    ///      and classified against that frame by `StaticCallLib.probeWordMetered`, so the per-adapter guard
    ///      always re-scores it as `INAVCalculator.AdapterGasExhausted` rather than as a benign revert that drops
    ///      every leg of the adapter.
    error PooledEthGasExhausted(address steth, uint256 budget, uint256 consumed);

    //
    // State
    //

    /// @notice Lido WithdrawalQueueERC721 contract.
    ILidoWithdrawalQueue public immutable WITHDRAWAL_QUEUE;

    /// @notice Lido's stETH — its `getPooledEthByShares` gives the LIVE ETH value of a pending request's shares, used
    ///         to cap the request-time `amountOfStETH` (see {_cappedOwed}). Resolved once at construction from
    ///         `WITHDRAWAL_QUEUE.STETH()`, so a misconfigured queue fails the deploy rather than every read.
    IStETH public immutable STETH;

    /// @notice Reference to NAVCalculator for asset registry access.
    INAVCalculator public immutable NAV_CALCULATOR;

    //
    // Constructor
    //

    /// @param withdrawalQueue_ Address of Lido's WithdrawalQueueERC721 contract.
    /// @param underlyingToken_ Address of the asset positions are denominated in — what Lido pays on
    ///        claim (native ETH; the ERC-7528 sentinel on mainnet).
    /// @param navCalculator_ The NAVCalculator address used for asset-registry filtering.
    constructor(address withdrawalQueue_, address underlyingToken_, address navCalculator_)
        SingleAssetBalanceAdapterBase(underlyingToken_)
    {
        if (withdrawalQueue_ == address(0)) revert InvalidArguments();
        AddressCheckLib.requireContract(withdrawalQueue_, "WithdrawalQueue");
        AddressCheckLib.requireContract(navCalculator_, "NAVCalculator");

        WITHDRAWAL_QUEUE = ILidoWithdrawalQueue(withdrawalQueue_);
        NAV_CALCULATOR = INAVCalculator(navCalculator_);

        // Derived from the queue's own wiring, so no extra constructor arg. A reverting `STETH()` bubbles and
        // requireContract rejects a code-less answer: either would otherwise leave the live cap unreadable for the
        // adapter's whole life.
        address steth = ILidoWithdrawalQueue(withdrawalQueue_).STETH();
        AddressCheckLib.requireContract(steth, "StETH");
        STETH = IStETH(steth);
    }

    //
    // Balance computation
    //

    /// @notice Sums the ETH owed across `account`'s open (un-claimed) withdrawal requests.
    /// @dev Reads `balanceOf` (the count of open request NFTs — claiming burns the NFT) FIRST, in
    ///      O(1), to short-circuit the common zero case without materialising the id list. There is
    ///      **no adapter-level cap**: the full request set is read and summed. A third party can inflate
    ///      an account's list (arbitrary `_owner` on `requestWithdrawals`, or transferring withdrawal
    ///      NFTs in), but every such request is real, claimable ETH donated to the account — capping
    ///      would silently *under-report* a real balance, whereas reading it fully is always honest. The
    ///      only residual is gas: a griefed list makes that account's own NAV read expensive; under
    ///      NAVCalculator's fail-open try/catch that degrades to an omitted leg or a fail-safe revert for
    ///      **that account only**, never a mis-valuation of any other account (see the Stader sibling's
    ///      `docs/operations/stader-withdrawal-queue-griefing.md` — same reasoning; Lido is unbounded).
    /// @dev Per request (since the position is denominated in ETH):
    ///      - **finalized** → use Lido's exact claimable ETH (`getClaimableEther`). Finalization can
    ///        lock in *less* than `amountOfStETH` after a negative rebase, so using `amountOfStETH`
    ///        here would overstate NAV.
    ///      - **not yet finalized** → `_cappedOwed(amountOfStETH, amountOfShares)`, the conservative min
    ///        of the live share value and the request-time `amountOfStETH` (the redemption rate isn't
    ///        fixed until finalization; never invent one). It equals `amountOfStETH` — the ETH paid in
    ///        the normal case — except after a negative rebase, and is 0 if the live read fails.
    ///      The claimable lookup is done per request (single-element arrays) — see the inline note on
    ///      `findCheckpointHints`'s ascending-sorted requirement. Claimed requests are skipped.
    function _ethOwed(address account) internal view returns (uint256 total) {
        if (account == address(0)) {
            return 0;
        }

        if (WITHDRAWAL_QUEUE.balanceOf(account) == 0) {
            return 0;
        }

        uint256[] memory ids = WITHDRAWAL_QUEUE.getWithdrawalRequests(account);
        ILidoWithdrawalQueue.WithdrawalRequestStatus[] memory statuses = WITHDRAWAL_QUEUE.getWithdrawalStatus(ids);
        uint256 lastCheckpoint = WITHDRAWAL_QUEUE.getLastCheckpointIndex();

        for (uint256 i = 0; i < statuses.length; i++) {
            if (statuses[i].isClaimed) {
                continue;
            }
            if (statuses[i].isFinalized && lastCheckpoint != 0) {
                // Resolve the exact claimable ETH one request at a time. `findCheckpointHints`
                // reverts (`RequestIdsNotSorted`) unless its id array is ascending-sorted, and
                // `getWithdrawalRequests` returns the owner's EnumerableSet order — NOT guaranteed
                // sorted (a claim does swap-and-pop, reordering the set). A single-element array is
                // trivially sorted, so this sidesteps the requirement without sorting in-contract;
                // it also avoids the hint/claimable calls entirely for not-yet-finalized requests.
                uint256[] memory one = new uint256[](1);
                one[0] = ids[i];
                uint256[] memory hint = WITHDRAWAL_QUEUE.findCheckpointHints(one, 1, lastCheckpoint);
                total += WITHDRAWAL_QUEUE.getClaimableEther(one, hint)[0];
            } else {
                total += _cappedOwed(statuses[i].amountOfStETH, statuses[i].amountOfShares);
            }
        }
    }

    //
    // IBalanceAdapter
    //

    /// @inheritdoc SingleAssetBalanceAdapterBase
    function _owedAmount(address account) internal view override returns (uint256) {
        return _ethOwed(account);
    }

    /// @inheritdoc IPositionDescribable
    function protocolName() external pure returns (string memory) {
        return "Lido";
    }

    /// @inheritdoc IPositionDescribable
    /// @dev `["Withdrawal Queue", "stETH"]` — category + the receipt-token symbol (matching the sibling queues). All
    ///      requests share the queue `positionId`; the per-request ERC721 token id is the typed `positionInstanceId`
    ///      on each leg (ephemeral — burned on claim), NOT a label.
    function positionLabels(bytes calldata) external pure override returns (string[] memory out) {
        out = new string[](2);
        out[0] = "Withdrawal Queue";
        out[1] = "stETH";
    }

    /// @inheritdoc IBalanceAdapter
    /// @notice Returns ONE ETH-denominated `Supplied` leg per open (un-claimed) withdrawal request, all sharing the
    ///         static `positionId = abi.encode(address(WITHDRAWAL_QUEUE))`. Each leg's `isLocked` reflects that
    ///         request's state (finalized → `false`, pending → `true`) and its request id is the typed `positionInstanceId`.
    /// @dev Per request: a finalized request (`isFinalized && lastCheckpoint != 0`) is valued at its exact
    ///      `getClaimableEther` with `isLocked = false`; any other un-claimed request is valued at
    ///      `_cappedOwed(amountOfStETH, amountOfShares)` (the conservative min of the live share value and the
    ///      request-time stETH) with `isLocked = true`. Claimed requests are skipped (the NFT is burned), as are
    ///      zero-amount legs — including a pending request whose live read failed (see {_cappedOwed}). The
    ///      legs sum to `_ethOwed`'s total. The request id rides in the typed `positionInstanceId` (ephemeral), NOT in
    ///      `positionId`, so multiple requests share the static positionId and are distinguished by their
    ///      `positionInstanceId` (and for NAV by summing). Dropped entirely if the underlying asset is not registered in
    ///      NAVCalculator. No adapter-level request cap — the full set is emitted (see `_ethOwed`).
    function getAdapterPositions(address account, address assetFilter)
        external
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        // Asset-filter mismatch → no positions for this adapter.
        if (assetFilter != address(0) && assetFilter != UNDERLYING_TOKEN) {
            return new INAVCalculator.PositionBalance[](0);
        }
        if (account == address(0)) {
            return new INAVCalculator.PositionBalance[](0);
        }

        // O(1) short-circuit for the common zero case before materialising the id list (see `_ethOwed`).
        if (WITHDRAWAL_QUEUE.balanceOf(account) == 0) {
            return new INAVCalculator.PositionBalance[](0);
        }

        // Underlying must be registered in NAVCalculator for the position to count in NAV.
        INAVCalculator.Asset[] memory reg = NAV_CALCULATOR.getRegisteredAssets();
        (INAVCalculator.Asset memory underlying, bool registered) = RegisteredAssetLib.find(reg, UNDERLYING_TOKEN);
        if (!registered) {
            return new INAVCalculator.PositionBalance[](0);
        }

        uint256[] memory ids = WITHDRAWAL_QUEUE.getWithdrawalRequests(account);
        ILidoWithdrawalQueue.WithdrawalRequestStatus[] memory statuses = WITHDRAWAL_QUEUE.getWithdrawalStatus(ids);
        uint256 lastCheckpoint = WITHDRAWAL_QUEUE.getLastCheckpointIndex();

        bytes memory positionId = abi.encode(address(WITHDRAWAL_QUEUE));
        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](ids.length);
        uint256 n;
        for (uint256 i = 0; i < ids.length; i++) {
            if (statuses[i].isClaimed) {
                continue;
            }

            uint256 amount;
            bool locked;
            if (statuses[i].isFinalized && lastCheckpoint != 0) {
                // Per-request claimable lookup (single-element array sidesteps the ascending-sort
                // requirement of `findCheckpointHints` — see `_ethOwed`).
                uint256[] memory one = new uint256[](1);
                one[0] = ids[i];
                uint256[] memory hint = WITHDRAWAL_QUEUE.findCheckpointHints(one, 1, lastCheckpoint);
                amount = WITHDRAWAL_QUEUE.getClaimableEther(one, hint)[0];
                locked = false;
            } else {
                amount = _cappedOwed(statuses[i].amountOfStETH, statuses[i].amountOfShares);
                locked = true;
            }
            if (amount == 0) {
                continue;
            }

            temp[n++] = INAVCalculator.PositionBalance({
                balanceAsset: underlying,
                balanceAdapter: address(this),
                amount: amount,
                isDebt: false,
                protocolBrand: PROTOCOL_BRAND,
                protocolId: PROTOCOL_ID,
                protocolSubId: PROTOCOL_SUB_ID,
                positionId: positionId,
                positionKind: PositionKind.Supplied,
                isLocked: locked,
                positionInstanceId: bytes32(ids[i])
            });
        }

        positions = new INAVCalculator.PositionBalance[](n);
        for (uint256 i = 0; i < n; i++) {
            positions[i] = temp[i];
        }
    }

    /// @notice Conservative ETH owed for a not-yet-finalized request: min(live share value, request-time stETH).
    /// @dev `amountOfStETH` is snapshotted at request time; a Lido NEGATIVE rebase caps the eventual payout at the
    ///      lower post-rebase share value (`getPooledEthByShares(amountOfShares)`), so `amountOfStETH` alone would
    ///      overstate. Take the min. A pending request does not accrue positive rebases, so in the normal case the
    ///      min picks `amountOfStETH` (no value change).
    ///
    ///      **A failed live read is 0, not `amountOfStETH`.** The request-time amount is an upper bound that a
    ///      negative rebase can push above what Lido will pay, so it cannot stand in for a missing live value;
    ///      reporting nothing errs in the only safe direction (as the EtherFi queue sibling and
    ///      `ERC4626RedeemLib.redeemValue` do) and the leg is omitted.
    ///
    ///      **A starved live read reverts.** Valued at 0 it would vanish from a read that still succeeds, which no
    ///      outer gas guard can see. `StaticCallLib.probeWordMetered` runs inline in this adapter's frame and
    ///      classifies starvation against that frame, so the raise always reaches `PriceFeedLib`'s per-adapter
    ///      guard as an out-of-gas (`AdapterGasExhausted`), never as a benign revert that drops every leg.
    function _cappedOwed(uint256 amountOfStETH, uint256 amountOfShares) private view returns (uint256) {
        (, bool hasWord, uint256 shareValue, bool starved, uint256 budget, uint256 consumed) = StaticCallLib.probeWordMetered(
            address(STETH), abi.encodeCall(IStETH.getPooledEthByShares, (amountOfShares))
        );
        if (starved) revert PooledEthGasExhausted(address(STETH), budget, consumed);
        if (!hasWord) return 0;
        return shareValue < amountOfStETH ? shareValue : amountOfStETH;
    }
}

/// @notice Minimal interface for Lido's WithdrawalQueueERC721.
interface ILidoWithdrawalQueue {
    /// @notice Per-request status tuple.
    /// @param amountOfStETH stETH locked at request time (the value owed).
    /// @param amountOfShares Lido shares locked at request time.
    /// @param owner Owner of the request NFT.
    /// @param timestamp Request creation timestamp.
    /// @param isFinalized Whether the request has been finalized by Lido's oracle/accounting report (claimable).
    /// @param isClaimed Whether the ETH has already been claimed (request burned).
    struct WithdrawalRequestStatus {
        uint256 amountOfStETH;
        uint256 amountOfShares;
        address owner;
        uint256 timestamp;
        bool isFinalized;
        bool isClaimed;
    }

    /// @notice ERC721 balance = number of the account's open (un-claimed) request NFTs.
    /// @dev O(1); used to bound work before calling `getWithdrawalRequests` (which returns the full set).
    function balanceOf(address owner) external view returns (uint256);

    /// @notice Returns all request ids owned by `_owner` (full on-chain enumeration).
    function getWithdrawalRequests(address _owner) external view returns (uint256[] memory requestsIds);

    /// @notice Returns the status for each of `_requestIds`.
    function getWithdrawalStatus(uint256[] calldata _requestIds)
        external
        view
        returns (WithdrawalRequestStatus[] memory statuses);

    /// @notice Index of the last finalization checkpoint (0 if none yet).
    function getLastCheckpointIndex() external view returns (uint256);

    /// @notice Per-request checkpoint hint for `getClaimableEther`; 0 for requests not yet finalized.
    function findCheckpointHints(uint256[] calldata _requestIds, uint256 _firstIndex, uint256 _lastIndex)
        external
        view
        returns (uint256[] memory hintIds);

    /// @notice Exact ETH claimable per request given its checkpoint hint; 0 for not-finalized/claimed.
    function getClaimableEther(uint256[] calldata _requestIds, uint256[] calldata _hints)
        external
        view
        returns (uint256[] memory claimableEthValues);

    /// @notice The stETH (Lido) token this queue burns from — read once, by the adapter's constructor.
    function STETH() external view returns (address);
}

/// @notice Minimal stETH view: the live ETH value of a share amount (reflects rebases, incl. negative).
interface IStETH {
    function getPooledEthByShares(uint256 _sharesAmount) external view returns (uint256);
}
