// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {
    YieldBasisMarketsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/YieldBasisMarketsMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {DeploySalts} from "script/deploy/DeploySalts.sol";

interface IYbLT {
    function ASSET_TOKEN() external view returns (address);
    function amm() external view returns (address);
    function staker() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function pricePerShare() external view returns (uint256);
    function preview_withdraw(uint256 tokens) external view returns (uint256);
    function deposit(uint256 assets, uint256 debt, uint256 minShares, address receiver) external returns (uint256);
    function withdraw(uint256 shares, uint256 minAssets, address receiver) external returns (uint256);
}

interface IYbGauge {
    function balanceOf(address) external view returns (uint256);
    function deposit(uint256 assets, address receiver) external returns (uint256);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
}

interface ICryptoPoolScale {
    function price_scale() external view returns (uint256);
    function calc_token_amount(uint256[2] calldata amounts, bool deposit) external view returns (uint256);
}

interface IYbAmm {
    function get_debt() external view returns (uint256);
    function collateral_amount() external view returns (uint256);
}

interface IYbAgg {
    function price() external view returns (uint256);
}

interface INavGovYb {
    function addMetaBalanceAdapter(address adapter, bytes32[] calldata instances) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @notice Mainnet fork: real WETH into the real yb-WETH LT, part staked in its gauge. Asserts each leg against an
///         independent `pricePerShare` computation, that staking moves value between legs without changing the total,
///         that the reported value does not exceed what an actual withdraw returns by more than the exit cost, and,
///         with the adapter registered on the live NAV, that the holder's NAV in WETH is flat across the stake.
contract YieldBasisMarketsMetaBalanceAdapterForkTest is BalanceAdapterTestBase {
    uint256 internal constant FORK_BLOCK = 26_599_500;

    address internal constant LT = 0x2B9c9f3BdcEb5d8E36a4704F08a78Fca53343cEa; // yb-WETH
    address internal constant GAUGE = 0xd829456FD63Ada7DE0657714A3A7A26DE403E3D8; // g(yb-WETH)
    address internal constant CRYPTOPOOL = 0x656341Ef90b622c6634e0573772FfB7f3669b9f3; // crvUSD/WETH
    address internal constant AGG = 0x18672b1b0c623a30089A280Ed9256379fb0E4E62; // crvUSD/USD aggregator
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2; // MANAGER on the NAV
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant FUND_SAFE = 0xE21A7cb34d32a5d3493ddf61eF4Ba4Ee7643bB5c; // ETH Alpha Fund V2 Portfolio
    bytes32 internal constant MANAGER = keccak256("MANAGER");

    uint256 internal constant DEPOSIT = 10 ether;
    /// @dev Exit cost bound: a real withdraw pays the pool's single-sided exit, so it may trail `pricePerShare`.
    uint256 internal constant EXIT_TOLERANCE = 0.01e18;

    IYbLT internal lt = IYbLT(LT);
    IYbGauge internal gauge = IYbGauge(GAUGE);
    YieldBasisMarketsMetaBalanceAdapter internal adapter;
    address internal holder;

    function _setupFork() internal override {
        fork = createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
    }

    function setUp() public override {
        super.setUp();
        assertTrue(INavGovYb(NAV).hasRole(MANAGER, TIMELOCK), "MANAGER holder rotated - update TIMELOCK");
        assertEq(lt.staker(), GAUGE, "gauge moved");
        assertEq(lt.ASSET_TOKEN(), WETH);
        bytes32 salt =
            keccak256(abi.encodePacked("YieldBasisMarketsMetaBalanceAdapter", DeploySalts.YIELD_BASIS_MARKETS_META));
        bytes memory init = abi.encodePacked(type(YieldBasisMarketsMetaBalanceAdapter).creationCode, abi.encode(NAV));
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok, "CREATE2 deploy failed");
        adapter = YieldBasisMarketsMetaBalanceAdapter(vm.computeCreate2Address(salt, keccak256(init), CREATE2_DEPLOYER));
        assertGt(address(adapter).code.length, 0, "CREATE2 address mismatch");
        holder = makeAddr("ybHolder");
    }

    function _instance() internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(LT)));
    }

    function _legs(address who) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(who, _instance(), address(0));
    }

    function _total(address who) internal view returns (uint256 v) {
        INAVCalculator.PositionBalance[] memory p = _legs(who);
        for (uint256 i; i < p.length; ++i) {
            v += p[i].amount;
        }
    }

    function _navWeth(address account) internal view returns (int256 v) {
        (bool ok, bytes memory ret) =
            NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, WETH));
        require(ok, "getAccountNav reverted");
        assembly {
            v := mload(add(ret, 0x40))
        }
    }

    /// @dev Debt for an `assets` deposit that keeps the LevAMM's debt/collateral ratio, as the pool's LT gate requires
    ///      (`added_debt ~ added_lp * debt / collateral`). Fixed point from the oracle-price guess; each step halves
    ///      the error, so a few iterations land well inside the gate's tolerance.
    function _debtFor(uint256 assets) internal view returns (uint256 debt) {
        IYbAmm amm = IYbAmm(lt.amm());
        uint256 ammDebt = amm.get_debt();
        uint256 ammCollateral = amm.collateral_amount();
        debt = assets * (ICryptoPoolScale(CRYPTOPOOL).price_scale() * IYbAgg(AGG).price() / 1e18) / 1e18;
        for (uint256 i; i < 8; ++i) {
            uint256 lp = ICryptoPoolScale(CRYPTOPOOL).calc_token_amount([debt, assets], true);
            debt = lp * ammDebt / ammCollateral;
        }
    }

    function _deposit(uint256 amount) internal returns (uint256 shares) {
        deal(WETH, holder, IERC20(WETH).balanceOf(holder) + amount);
        vm.startPrank(holder);
        IERC20(WETH).approve(LT, amount);
        shares = lt.deposit(amount, _debtFor(amount), 0, holder);
        vm.stopPrank();
    }

    function _stake(uint256 ltAmount) internal returns (uint256 gaugeShares) {
        vm.startPrank(holder);
        lt.approve(GAUGE, ltAmount);
        gaugeShares = gauge.deposit(ltAmount, holder);
        vm.stopPrank();
    }

    function test_fork_walletLeg_equalsBalanceTimesPricePerShare() public {
        uint256 shares = _deposit(DEPOSIT);
        INAVCalculator.PositionBalance[] memory p = _legs(holder);
        assertEq(p.length, 1);
        assertEq(p[0].amount, Math.mulDiv(shares, lt.pricePerShare(), 1e18));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertEq(p[0].balanceAsset.asset, WETH);
        assertEq(p[0].protocolBrand, ProtocolIds.YIELD_BASIS);
        assertEq(p[0].protocolSubId, ProtocolIds.YIELD_BASIS_MARKETS);
        assertEq(p[0].positionId, abi.encode(LT));
        assertFalse(p[0].isLocked);
        // Value right after the deposit: within 1% of the WETH that went in (deposit fees and pool rounding).
        assertApproxEqRel(p[0].amount, DEPOSIT, 0.01e18, "fresh deposit worth about what went in");
        emit log_named_decimal_uint("wallet leg (WETH) for 10 WETH in", p[0].amount, 18);
    }

    function test_fork_stakePart_totalUnchanged_stakedLegViaGauge() public {
        uint256 shares = _deposit(DEPOSIT);
        uint256 before = _total(holder);

        uint256 toStake = shares * 4 / 10;
        uint256 gShares = _stake(toStake);
        INAVCalculator.PositionBalance[] memory p = _legs(holder);
        assertEq(p.length, 2);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertEq(uint8(p[1].positionKind), uint8(PositionKind.Staking));
        assertEq(p[0].positionId, p[1].positionId);

        uint256 pps = lt.pricePerShare();
        assertEq(p[0].amount, Math.mulDiv(lt.balanceOf(holder), pps, 1e18), "wallet leg");
        assertEq(
            p[1].amount, Math.mulDiv(gauge.previewRedeem(gShares), pps, 1e18), "staked leg via gauge previewRedeem"
        );
        assertApproxEqRel(p[0].amount + p[1].amount, before, 1e12, "staking moves value between legs (1e-6)");
        assertLe(p[0].amount + p[1].amount, before + 2, "staking never raises the total");
    }

    /// @notice Unstake and withdraw everything: the reported value may not exceed the WETH received by more than
    ///         the exit cost, and the staked leg's LT conversion matches what the gauge actually returns.
    function test_fork_reportedVsRealised_withinExitCost() public {
        uint256 shares = _deposit(DEPOSIT);
        uint256 gShares = _stake(shares / 2);
        uint256 reported = _total(holder);
        uint256 previewLt = gauge.previewRedeem(gShares);

        vm.startPrank(holder);
        uint256 ltBack = gauge.redeem(gShares, holder, holder);
        assertEq(ltBack, previewLt, "gauge previewRedeem == realised LT");
        uint256 all = lt.balanceOf(holder);
        uint256 got = lt.withdraw(all, 0, holder);
        vm.stopPrank();

        emit log_named_decimal_uint("reported (WETH)", reported, 18);
        emit log_named_decimal_uint("realised (WETH)", got, 18);
        assertApproxEqRel(got, reported, EXIT_TOLERANCE, "realised within exit cost of reported");
        assertEq(_total(holder), 0, "fully exited holder reports nothing");
    }

    /// @notice With the adapter on the live NAV, staking leaves the holder's NAV in WETH flat.
    function test_fork_liveNav_flatAcrossStake_andCapturesDeposit() public {
        vm.prank(TIMELOCK);
        INavGovYb(NAV).addMetaBalanceAdapter(address(adapter), _instance());

        deal(WETH, holder, DEPOSIT);
        int256 n0 = _navWeth(holder);
        uint256 shares;
        vm.startPrank(holder);
        IERC20(WETH).approve(LT, DEPOSIT);
        shares = lt.deposit(DEPOSIT, _debtFor(DEPOSIT), 0, holder);
        vm.stopPrank();
        int256 n1 = _navWeth(holder);
        assertApproxEqRel(n1, n0, 0.01e18, "deposit: NAV within deposit cost");
        assertLe(n1, n0, "deposit does not raise NAV");

        _stake(shares / 3);
        int256 n2 = _navWeth(holder);
        assertApproxEqRel(n2, n1, 1e12, "stake: NAV flat (1e-6)");
    }

    function test_fork_emptyHolder_zero() public {
        assertEq(_legs(makeAddr("nobody")).length, 0);
        assertEq(_legs(FUND_SAFE).length, 0);
        assertEq(adapter.walletValue(LT, FUND_SAFE), 0);
        assertEq(adapter.stakedValue(LT, FUND_SAFE), 0);
    }
}
