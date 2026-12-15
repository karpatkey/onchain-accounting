// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SickleWalletBalanceAdapter} from "src/balances/BalanceAdapters/SickleWalletBalanceAdapter.sol";
import {ISickle, ISickleFactory} from "src/balances/MetaBalanceAdapters/vfat/ISickleFactory.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title SickleWalletBalanceForkTest
/// @notice Fork tests against Robinhood Chain (chain id 4663) and the REAL vfat Sickle of the kRHUSD Fund Avatar
///         Safe: the adapter must report the Sickle's idle token balances when asked about the Avatar, and never
///         the Avatar's own.
/// @dev Same chain, addresses and pinned block as `UniswapV3SicklePoolsMetaBalanceAdapter.fork.t.sol`, where the
///      two-way admission was measured. The idle balances at that block were not measured, so the assertions are
///      relational (each row equals the live `balanceOf` at the block) plus a `deal`-driven case with known amounts.
contract SickleWalletBalanceForkTest is BalanceAdapterTestBase {
    address public constant SICKLE_FACTORY = 0x3575Aa02Ae85D8Cd2AaE6DCaA5D8750cFc9622e6;
    address public constant AVATAR = 0x01F18eadd996e41235A9155Ec9aF5878c6ED6294; // kRHUSD Fund Avatar Safe
    address public constant SICKLE = 0x6f94B45B68d9d446706436eB9D55E3a600a723Ba; // its vfat Sickle
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // 6 decimals
    address public constant CRCL = 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5;
    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    uint256 public constant FORK_BLOCK = 90_186_157;

    SickleWalletBalanceAdapter public adapter;

    function setUp() public override {
        super.setUp();
        address[] memory tokens = new address[](2);
        tokens[0] = USDG;
        tokens[1] = CRCL;
        balances = _deployBalancesForAdapter(tokens);
        balances.registerAssetForTest(NATIVE, 18, "ETH");
        adapter = new SickleWalletBalanceAdapter(address(balances), SICKLE_FACTORY);
    }

    function _setupFork() internal override {
        fork = createForkWithCadence(getAlchemyUrl("robinhood-mainnet"));
        vm.selectFork(fork);
        vm.rollFork(FORK_BLOCK);
    }

    function _held(address holder, address asset) internal view returns (uint256) {
        return asset == NATIVE ? holder.balance : IERC20(asset).balanceOf(holder);
    }

    function test_sickleIndirection_isRealAndAdmitted() public view {
        assertEq(ISickleFactory(SICKLE_FACTORY).sickles(AVATAR), SICKLE, "forward map");
        assertEq(ISickle(SICKLE).owner(), AVATAR, "reverse attestation");
        assertEq(adapter.sickleOf(AVATAR), SICKLE, "admitted on both directions agreeing");
    }

    /// @notice Every row is the Sickle's live balance of a registered asset, and every non-zero one is reported.
    function test_reportsExactlyTheSicklesLiveBalances() public view {
        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(AVATAR, address(0));
        address[3] memory assets = [NATIVE, USDG, CRCL];
        uint256 nonZero;
        for (uint256 i; i < assets.length; ++i) {
            if (_held(SICKLE, assets[i]) != 0) ++nonZero;
        }
        assertEq(p.length, nonZero, "one row per registered asset the Sickle holds");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].amount, _held(SICKLE, p[i].balanceAsset.asset), "the Sickle's balance at the block");
            assertEq(p[i].balanceAdapter, address(adapter));
            assertEq(p[i].protocolSubId, ProtocolIds.WALLET);
            assertEq(uint8(p[i].positionKind), uint8(PositionKind.Wallet));
        }
    }

    /// @notice Known idle amounts in the Sickle are reported; tokens in the Avatar itself are not.
    function test_dealtIdleBalances_areReportedAndTheAvatarsAreNot() public {
        deal(USDG, SICKLE, 1_234e6);
        vm.deal(SICKLE, 0.5 ether);
        deal(USDG, AVATAR, 999e6);
        vm.deal(AVATAR, 7 ether);

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(AVATAR, USDG);
        assertEq(p.length, 1);
        assertEq(p[0].amount, 1_234e6, "the Sickle's USDG, not the Avatar's");
        assertEq(p[0].positionId, abi.encode(USDG));

        p = adapter.getAdapterPositions(AVATAR, NATIVE);
        assertEq(p.length, 1);
        assertEq(p[0].amount, 0.5 ether, "the Sickle's ether, not the Avatar's");
    }

    /// @notice Asking about the Sickle itself yields nothing: its own wallet is the default adapter's to report.
    function test_querySickleDirectly_reportsNothing() public {
        deal(USDG, SICKLE, 1_234e6);
        assertEq(adapter.getAdapterPositions(SICKLE, address(0)).length, 0);
    }
}
