// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {YoVaultsMetaBalanceAdapter} from "src/balances/MetaBalanceAdapters/YoVaultsMetaBalanceAdapter.sol";
import {FluidVaultsMetaBalanceAdapter} from "src/balances/MetaBalanceAdapters/FluidVaultsMetaBalanceAdapter.sol";
import {IFluidVaultResolver} from "src/balances/MetaBalanceAdapters/FluidVaultLib.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {MockFluidVaultT1, MockToken} from "test/balances/MetaBalanceAdapters/FluidVaultMocks.sol";

/// @notice Burns exactly `b` gas of its own frame, then reverts — a GENUINE revert whose cost the caller controls.
///         `b == type(uint256).max` never stops, so it consumes the whole forwarded stipend (real starvation).
abstract contract GasBurner {
    function _burnThenRevert(uint256 b) internal view {
        uint256 start = gasleft();
        while (start - gasleft() < b) {
            assembly {
                mstore(0x00, keccak256(0x00, 0x20))
            }
        }
        revert("burned");
    }
}

/// @notice YoVault surface with a 1:1 price and no fee, whose `previewRedeem` for exactly `burnShares` burns then
///         reverts. Held and pending share counts differ, so the burn lands on the pending read only.
contract BurnYoVault is GasBurner {
    address public asset;
    mapping(address => uint256) public balanceOf;
    uint256 internal _pAssets;
    uint256 internal _pShares;
    uint256 public burnShares;
    uint256 public burn;

    constructor(address asset_) {
        asset = asset_;
    }

    function stage(address user, uint256 held, uint256 pAssets, uint256 pShares) external {
        balanceOf[user] = held;
        _pAssets = pAssets;
        _pShares = pShares;
    }

    function setBurn(uint256 shares, uint256 b) external {
        burnShares = shares;
        burn = b;
    }

    function pendingRedeemRequest(address) external view returns (uint256, uint256) {
        return (_pAssets, _pShares);
    }

    function feeOnWithdraw() external pure returns (uint256) {
        return 0;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        if (shares == burnShares) _burnThenRevert(burn);
        return shares;
    }
}

/// @notice Fluid VaultResolver surface typing every vault T1, whose `positionByNftId(burnNft)` burns then reverts.
contract BurnFluidResolver is GasBurner {
    struct Pos {
        address vault;
        uint256 supply;
        uint256 borrow;
    }

    mapping(address => uint256[]) internal _nfts;
    mapping(uint256 => Pos) internal _pos;
    uint256 public burnNft;
    uint256 public burn;

    function push(address user, uint256 nftId, address vault, uint256 supply, uint256 borrow) external {
        _nfts[user].push(nftId);
        _pos[nftId] = Pos(vault, supply, borrow);
    }

    function setBurn(uint256 nftId, uint256 b) external {
        burnNft = nftId;
        burn = b;
    }

    function getVaultType(address) external pure returns (uint256) {
        return 10000;
    }

    function positionsNftIdOfUser(address user) external view returns (uint256[] memory) {
        return _nfts[user];
    }

    function vaultByNftId(uint256 nftId) external view returns (address) {
        return _pos[nftId].vault;
    }

    function positionByNftId(uint256 nftId) external view returns (IFluidVaultResolver.UserPosition memory p) {
        if (nftId == burnNft) _burnThenRevert(burn);
        p.nftId = nftId;
        p.supply = _pos[nftId].supply;
        p.borrow = _pos[nftId].borrow;
    }
}

/// @title Inner gas guards nested under `MetaBalanceAdapter`'s per-instance classifier
/// @notice A failing read inside a multi-item instance must never take the instance's HEALTHY legs down silently.
/// @dev `ERC4626RedeemLib.redeemValue` and `FluidVaultLib.aggregate` each classify their own failed read as starved
///      or genuine, and they run inside `MetaBalanceAdapter._positionsForInstances`, which classifies the whole
///      instance on its stipend `S` at `7/8 * S`. If an inner guard tested its OWN forwarded stipend it would fire
///      at `7/8 * 63/64 ≈ 0.861` of its frame: a genuine revert burning ~86-87% raises the inner error, the outer
///      catch scores that revert cheap, and the instance returns ZERO legs from a SUCCESSFUL call — the healthy
///      sibling leg included. Measured against the frame it sampled, an inner raise always implies the outer
///      consumed at least `7/8 * S`, so it surfaces as `InstanceGasExhausted`.
///
///      Each sweep fixes the adapter call's gas and walks the burn across 80-95% of it in steps far finer than
///      the ~1.3%-wide band, asserting for every step: reverted with `InstanceGasExhausted`, OR succeeded with the
///      healthy legs. It also requires both outcomes to be observed, so the sweep provably straddles the outer
///      threshold rather than passing on one side of it.
abstract contract GasBandSweep is Test {
    uint256 internal constant FRAME = 2_000_000;
    uint256 internal constant STEP = 2_000;

    address internal alice = makeAddr("alice");
    Mock_NAVCalculator internal nav;

    function _setBurn(uint256 b) internal virtual;

    function _adapter() internal view virtual returns (address);

    /// @dev True iff every leg the instance would report without the failing item is present and exact.
    function _healthyLegsPresent(INAVCalculator.PositionBalance[] memory p) internal pure virtual returns (bool);

    function _positions(uint256 gas_)
        internal
        view
        returns (bool ok, INAVCalculator.PositionBalance[] memory p, bytes memory err)
    {
        try IBalanceAdapter(_adapter()).getAdapterPositions{gas: gas_}(alice, address(0)) returns (
            INAVCalculator.PositionBalance[] memory r
        ) {
            return (true, r, "");
        } catch (bytes memory e) {
            return (false, p, e);
        }
    }

    function _sweep() internal {
        uint256 raised;
        uint256 healthy;
        for (uint256 b = FRAME * 80 / 100; b <= FRAME * 95 / 100; b += STEP) {
            _setBurn(b);
            (bool ok, INAVCalculator.PositionBalance[] memory p, bytes memory err) = _positions(FRAME);
            if (ok) {
                assertTrue(
                    _healthyLegsPresent(p),
                    string.concat("burn ", vm.toString(b), ": SUCCESS with the healthy legs silently missing")
                );
                healthy++;
            } else {
                assertGe(err.length, 4, string.concat("burn ", vm.toString(b), ": revert without a selector"));
                assertEq(
                    bytes4(err),
                    INAVCalculator.InstanceGasExhausted.selector,
                    string.concat("burn ", vm.toString(b), ": must raise InstanceGasExhausted")
                );
                raised++;
            }
        }
        assertGt(healthy, 0, "sweep never reached the benign side - it does not straddle the threshold");
        assertGt(raised, 0, "sweep never reached the exhausted side - it does not straddle the threshold");
    }

    function _assertWholeFrameBurnRaises() internal {
        _setBurn(type(uint256).max);
        (bool ok,, bytes memory err) = _positions(FRAME);
        assertFalse(ok, "a read that consumes its whole stipend must not return");
        assertGe(err.length, 4);
        assertEq(bytes4(err), INAVCalculator.InstanceGasExhausted.selector);
    }
}

/// @notice `ERC4626RedeemLib.redeemValue` through YoVaultsMeta: held leg healthy, the pending leg's
///         `previewRedeem` burns then reverts.
contract YoRedeemValueGasBandTest is GasBandSweep {
    uint256 internal constant HELD = 100e6;
    uint256 internal constant PENDING = 50e6;

    YoVaultsMetaBalanceAdapter internal adapter;
    BurnYoVault internal vault;

    function setUp() public {
        nav = new Mock_NAVCalculator();
        MockToken usdc = new MockToken("USDC", 6);
        nav.registerAsset(address(usdc), 6, "USDC");
        vault = new BurnYoVault(address(usdc));
        vault.stage(alice, HELD, PENDING, PENDING);
        adapter = new YoVaultsMetaBalanceAdapter(address(nav));
        bytes32[] memory ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(vault))));
        nav.setMetaInstances(address(adapter), ins);
    }

    function _setBurn(uint256 b) internal override {
        vault.setBurn(PENDING, b);
    }

    function _adapter() internal view override returns (address) {
        return address(adapter);
    }

    function _healthyLegsPresent(INAVCalculator.PositionBalance[] memory p) internal pure override returns (bool) {
        for (uint256 i; i < p.length; i++) {
            if (!p[i].isLocked && p[i].amount == HELD) return true;
        }
        return false;
    }

    function test_pendingBurnSweep_neverDropsHeldLegSilently() public {
        _sweep();
    }

    /// @notice A cheap genuine revert on the pending read drops only the pending leg.
    function test_pendingCheapRevert_omitsOnlyPendingLeg() public {
        _setBurn(0);
        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(alice, address(0));
        assertEq(p.length, 1, "only the pending leg may be omitted");
        assertEq(p[0].amount, HELD);
        assertFalse(p[0].isLocked);
    }

    function test_pendingStarved_raises() public {
        _assertWholeFrameBurnRaises();
    }
}

/// @notice `FluidVaultLib.aggregate` through FluidVaultsMeta: one vault, NFT1 healthy, NFT2's `positionByNftId`
///         burns then reverts.
contract FluidAggregateGasBandTest is GasBandSweep {
    uint256 internal constant SUPPLY1 = 100e18;
    uint256 internal constant BORROW1 = 1000e6;

    FluidVaultsMetaBalanceAdapter internal adapter;
    BurnFluidResolver internal resolver;

    function setUp() public {
        nav = new Mock_NAVCalculator();
        MockToken wsteth = new MockToken("wstETH", 18);
        MockToken usdc = new MockToken("USDC", 6);
        nav.registerAsset(address(wsteth), 18, "wstETH");
        nav.registerAsset(address(usdc), 6, "USDC");
        MockFluidVaultT1 vault = new MockFluidVaultT1();
        vault.setTokens(address(wsteth), address(usdc));
        resolver = new BurnFluidResolver();
        resolver.push(alice, 1, address(vault), SUPPLY1, BORROW1);
        resolver.push(alice, 2, address(vault), 7e18, 70e6);
        adapter = new FluidVaultsMetaBalanceAdapter(address(resolver), address(nav));
        bytes32[] memory ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(vault))));
        nav.setMetaInstances(address(adapter), ins);
    }

    function _setBurn(uint256 b) internal override {
        resolver.setBurn(2, b);
    }

    function _adapter() internal view override returns (address) {
        return address(adapter);
    }

    /// @dev Both of NFT1's legs: losing the debt with the collateral is an under-report, losing only the debt an
    ///      over-report — either way the healthy NFT must be reported whole.
    function _healthyLegsPresent(INAVCalculator.PositionBalance[] memory p) internal pure override returns (bool) {
        return p.length == 2 && p[0].positionKind == PositionKind.Collateral && p[0].amount == SUPPLY1
            && p[1].positionKind == PositionKind.Borrowed && p[1].isDebt && p[1].amount == BORROW1;
    }

    function test_nftBurnSweep_neverDropsHealthyNftSilently() public {
        _sweep();
    }

    /// @notice A cheap genuine revert on NFT2 omits only NFT2.
    function test_nftCheapRevert_omitsOnlyThatNft() public {
        _setBurn(0);
        assertTrue(_healthyLegsPresent(adapter.getAdapterPositions(alice, address(0))), "NFT1 must be reported whole");
    }

    function test_nftStarved_raises() public {
        _assertWholeFrameBurnRaises();
    }
}
