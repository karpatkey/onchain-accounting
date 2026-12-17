// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {
    YieldBasisMarketsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/YieldBasisMarketsMetaBalanceAdapter.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";

/// @dev LT mock: `pricePerShare` is asset per 1e18 LT; `staker` is the gauge.
contract MockLT {
    string public symbol = "yb-WETH";
    address public ASSET_TOKEN;
    address public staker;
    uint256 public pricePerShare = 1.0706e18;
    mapping(address => uint256) public balanceOf;

    constructor(address asset_) {
        ASSET_TOKEN = asset_;
    }

    function setStaker(address s) external {
        staker = s;
    }

    function setBalance(address a, uint256 b) external {
        balanceOf[a] = b;
    }

    function setPps(uint256 p) external {
        pricePerShare = p;
    }
}

/// @dev Gauge mock: ERC-4626 over the LT whose `totalAssets` lags its shares (the LT burns part of the staker's
///      balance each rebase), so `previewRedeem(shares) = shares * assetsPerShare / 1e18`, rounded down.
contract MockGauge {
    mapping(address => uint256) public balanceOf;
    uint256 public assetsPerShare = 0.98e18;
    bool public revertPreview;

    function setBalance(address a, uint256 b) external {
        balanceOf[a] = b;
    }

    function setAssetsPerShare(uint256 r) external {
        assetsPerShare = r;
    }

    function setRevertPreview(bool r) external {
        revertPreview = r;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        require(!revertPreview, "preview");
        return Math.mulDiv(shares, assetsPerShare, 1e18);
    }
}

contract MockToken {
    string public symbol;
    uint8 public decimals;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }
}

contract YieldBasisMarketsMetaBalanceAdapterTest is Test {
    Mock_NAVCalculator nav;
    YieldBasisMarketsMetaBalanceAdapter adapter;
    MockToken weth;
    MockLT lt;
    MockGauge gauge;
    address alice = makeAddr("alice");

    function setUp() public {
        nav = new Mock_NAVCalculator();
        weth = new MockToken("WETH", 18);
        nav.registerAsset(address(weth), 18, "WETH");
        lt = new MockLT(address(weth));
        gauge = new MockGauge();
        lt.setStaker(address(gauge));
        adapter = new YieldBasisMarketsMetaBalanceAdapter(address(nav));
    }

    function _ins() internal view returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(lt))));
    }

    function _positions() internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(alice, _ins(), address(0));
    }

    // ---- interfaces / identity ----

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
    }

    function test_protocolName_isYieldBasis() public view {
        assertEq(adapter.protocolName(), ProtocolNames.YIELD_BASIS);
        assertEq(adapter.protocolName(), "Yield Basis");
    }

    function test_positionLabels_marketSymbol() public view {
        string[] memory l = adapter.positionLabels(abi.encode(address(lt)));
        assertEq(l.length, 2);
        assertEq(l[0], "Market");
        assertEq(l[1], "yb-WETH");
    }

    function test_instanceAssets() public view {
        address[] memory a = adapter.underlyingAssetsSupportedForInstances(_ins());
        assertEq(a.length, 1);
        assertEq(a[0], address(weth));
    }

    // ---- wallet leg ----

    function test_walletOnly_oneSuppliedLeg_atPricePerShare() public {
        lt.setBalance(alice, 9.319e18);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1);
        assertEq(p[0].amount, Math.mulDiv(9.319e18, 1.0706e18, 1e18));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertFalse(p[0].isLocked);
        assertFalse(p[0].isDebt);
        assertEq(p[0].balanceAsset.asset, address(weth));
        assertEq(p[0].balanceAdapter, address(adapter));
        assertEq(p[0].protocolBrand, ProtocolIds.YIELD_BASIS);
        assertEq(p[0].protocolId, ProtocolIds.YIELD_BASIS);
        assertEq(p[0].protocolSubId, ProtocolIds.YIELD_BASIS_MARKETS);
        assertEq(p[0].positionId, abi.encode(address(lt)));
        assertEq(p[0].positionInstanceId, bytes32(0));
    }

    // ---- staked leg ----

    function test_stakedOnly_convertsGaugeSharesThroughPreviewRedeem() public {
        gauge.setBalance(alice, 5e18);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1);
        uint256 ltAmount = Math.mulDiv(5e18, 0.98e18, 1e18);
        assertEq(p[0].amount, Math.mulDiv(ltAmount, 1.0706e18, 1e18));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Staking));
        assertFalse(p[0].isLocked);
        assertEq(p[0].positionId, abi.encode(address(lt)));
    }

    /// @notice Gauge shares are NOT 1:1 with LT: valuing them as LT would over-report by the gauge's reduction.
    function test_stakedLeg_isNotGaugeSharesTimesPps() public {
        gauge.setBalance(alice, 5e18);
        uint256 naive = Math.mulDiv(5e18, 1.0706e18, 1e18);
        assertLt(adapter.stakedValue(address(lt), alice), naive);
    }

    function test_walletAndStaked_twoLegsSharePositionId() public {
        lt.setBalance(alice, 3e18);
        gauge.setBalance(alice, 2e18);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 2);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertEq(uint8(p[1].positionKind), uint8(PositionKind.Staking));
        assertEq(p[0].positionId, p[1].positionId);
        assertEq(p[0].amount, adapter.walletValue(address(lt), alice));
        assertEq(p[1].amount, adapter.stakedValue(address(lt), alice));
    }

    function test_noGauge_stakedZero() public {
        lt.setStaker(address(0));
        lt.setBalance(alice, 1e18);
        assertEq(adapter.stakedValue(address(lt), alice), 0);
        assertEq(_positions().length, 1);
    }

    function test_gaugePreviewReverts_stakedLegDropped_walletKept() public {
        lt.setBalance(alice, 1e18);
        gauge.setBalance(alice, 1e18);
        gauge.setRevertPreview(true);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
    }

    function testFuzz_legsAreLinearInPps(uint96 wallet, uint96 staked, uint64 pps) public {
        lt.setBalance(alice, wallet);
        gauge.setBalance(alice, staked);
        lt.setPps(pps);
        uint256 w = Math.mulDiv(wallet, pps, 1e18);
        uint256 s = Math.mulDiv(Math.mulDiv(staked, 0.98e18, 1e18), pps, 1e18);
        assertEq(adapter.walletValue(address(lt), alice), w);
        assertEq(adapter.stakedValue(address(lt), alice), s);
    }

    // ---- empty / filters ----

    function test_emptyHolder_noLegs() public view {
        assertEq(_positions().length, 0);
    }

    function test_zeroAccount_zero() public {
        lt.setBalance(address(0), 1e18);
        gauge.setBalance(address(0), 1e18);
        assertEq(adapter.walletValue(address(lt), address(0)), 0);
        assertEq(adapter.stakedValue(address(lt), address(0)), 0);
    }

    function test_assetFilter() public {
        lt.setBalance(alice, 1e18);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(), address(0xBEEF)).length, 0);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(), address(weth)).length, 1);
    }

    function test_unregisteredAsset_dropped() public {
        MockToken other = new MockToken("X", 18);
        MockLT lt2 = new MockLT(address(other));
        lt2.setBalance(alice, 1e18);
        bytes32[] memory ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(lt2))));
        assertEq(adapter.getAdapterPositionsForInstances(alice, ins, address(0)).length, 0);
    }
}
