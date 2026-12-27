// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {
    IMidnight,
    MorphoMidnightMarketsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/MorphoMidnightMarketsMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ConfigReader} from "script/utils/ConfigReader.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";

interface IOraclePrice {
    function price() external view returns (uint256);
}

interface IAccessControlView {
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @notice The Midnight entry points and single-value getters the tests use beside the adapter's own reads.
interface IMidnightFull is IMidnight {
    struct Offer {
        Market market;
        bool buy;
        address maker;
        uint256 start;
        uint256 expiry;
        uint256 tick;
        bytes32 group;
        address callback;
        bytes callbackData;
        address receiverIfMakerIsSeller;
        address ratifier;
        bool reduceOnly;
        uint128 maxUnits;
        uint128 maxAssets;
        uint256 continuousFeeCap;
    }

    function credit(bytes32 id, address user) external view returns (uint128);
    function debt(bytes32 id, address user) external view returns (uint128);
    function touchMarket(Market memory market) external returns (bytes32);
    function updatePosition(Market memory market, address user) external returns (uint128, uint128, uint128);
    function setIsAuthorized(address authorized, bool newIsAuthorized, address onBehalf) external;
    function supplyCollateral(Market memory market, uint256 index, uint256 assets, address onBehalf) external;
    function withdrawCollateral(Market memory market, uint256 index, uint256 assets, address onBehalf, address receiver)
        external;
    function repay(Market memory market, uint256 units, address onBehalf, address callback, bytes memory data) external;
    function withdraw(Market memory market, uint256 units, address onBehalf, address receiver) external;
    function liquidate(
        Market memory market,
        uint256 collateralIndex,
        uint256 seizedAssets,
        uint256 repaidUnits,
        address borrower,
        bool postMaturityMode,
        address receiver,
        address callback,
        bytes memory data
    ) external returns (uint256 seized, uint256 repaid);
    function take(
        Offer memory offer,
        bytes memory ratifierData,
        uint256 units,
        address taker,
        address receiverIfTakerIsSeller,
        address takerCallback,
        bytes memory takerCallbackData
    ) external returns (uint256 buyerAssets, uint256 sellerAssets);
}

/// @notice Accepts every offer of a maker that authorised it.
contract AcceptingRatifier {
    function isRatified(IMidnightFull.Offer memory, bytes memory, address) external pure returns (bytes32) {
        return keccak256("morpho.midnight.callbackSuccess");
    }
}

/// @title MorphoMidnightMarketsMetaBalanceAdapter fork tests (live Midnight, live NAVCalculator)
/// @notice Real borrowers and lenders compared with direct contract reads, and an XAUt/USDT loan opened on the fork
///         and followed through the live NAV, with and without the adapter.
contract MorphoMidnightMarketsMetaBalanceAdapterForkTest is BalanceAdapterTestBase {
    using SafeERC20 for IERC20;

    uint256 internal constant FORK_BLOCK = 26_724_126;

    IMidnightFull internal constant MIDNIGHT = IMidnightFull(0x471686c42792F93528B000beF54bC10E3aa2045f);
    INAVCalculator internal constant NAV = INAVCalculator(0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214);
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2; // MANAGER on the NAV
    address internal constant XAUT_CARRY_SAFE = 0x67269455871526A052cA89329218a41e810Ecc15;

    address internal constant XAUT = 0x68749665FF8D2d112Fa859AA293F07A622782F38;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    bytes32 internal constant XAUT_JAN = 0x11a68cf6733fde721e1adc2ff0cd79e5897971e866840a3fc4e856f2fbec9591;
    bytes32 internal constant XAUT_FEB = 0x20dda3788a58377a4207dac9cbd7da88ee3d9d2b48741d91a098a6bedd86ab29;
    bytes32 internal constant XAUT_MAR = 0xd980dbb18736467c54254933d4df9d8d050d79716e645f2fc8c712ae9abb7a76;
    bytes32 internal constant UNCREATED = keccak256("a maturity nobody has created yet");

    // Live accounts at the fork block.
    bytes32 internal constant CBBTC_USDC_JAN = 0x9ea83106928cf45829a89c02cea7c73cb3a066d2429d7ca2fcdc0015dc191df1;
    address internal constant CBBTC_BORROWER = 0xB561B1e79E448bC3A7aC4Dc377EeECBc99505f60;
    bytes32 internal constant LOSS_MARKET = 0xbd6a19559ca14acff13ac124ac0302c0ce6c41ff6a34841242752601e8b0e42c;
    address internal constant LOSS_LENDER = 0x381057Dc45B98Cc2187Bb0C5091FcDfB871D9626;
    address internal constant TWO_COLLATERAL_BORROWER = 0x37572Bf30F51A3076E1586000a856D7Ee25800B6;
    bytes32 internal constant WIPED_MARKET = 0x0345450d862f689f611b4db3b660186db24cd48817913a2701c1b6d1f4dfbd2f;
    address internal constant WIPED_LENDER = 0x8784cAe96271F965754F2b2e109eb2b5aEAd3A80;

    uint256 internal constant XAUT_COLLATERAL = 20e6;
    uint256 internal constant USDT_COLLATERAL = 1_000e6;
    uint256 internal constant UNITS = 45_000e6;
    /// @dev Prices the January market at 99.55326% of face, about 5% a year.
    uint256 internal constant TICK = 4456;

    MorphoMidnightMarketsMetaBalanceAdapter internal adapter;
    address internal borrower = makeAddr("midnightBorrower");
    address internal lender = makeAddr("midnightLender");

    function _setupFork() internal override {
        fork = createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
    }

    function setUp() public override {
        super.setUp();
        // Midnight's state-changing functions use CLZ, which the repo's cancun setting does not have.
        vm.setEvmVersion("osaka");
        assertTrue(
            IAccessControlView(address(NAV)).hasRole(keccak256("MANAGER"), TIMELOCK), "MANAGER holder: update TIMELOCK"
        );
        adapter = new MorphoMidnightMarketsMetaBalanceAdapter(address(MIDNIGHT), address(NAV));
    }

    //
    // Helpers
    //

    function _rows(address account, bytes32 id) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.instancePositions(account, id, address(0));
    }

    function _assertRow(
        INAVCalculator.PositionBalance memory row,
        address asset,
        uint256 amount,
        bool isDebt,
        PositionKind kind,
        string memory what
    ) internal pure {
        assertEq(row.balanceAsset.asset, asset, string.concat(what, ": asset"));
        assertEq(row.amount, amount, string.concat(what, ": amount"));
        assertEq(row.isDebt, isDebt, string.concat(what, ": isDebt"));
        assertEq(uint8(row.positionKind), uint8(kind), string.concat(what, ": kind"));
    }

    function _register() internal {
        bytes32[] memory ids = new bytes32[](4);
        ids[0] = XAUT_JAN;
        ids[1] = XAUT_FEB;
        ids[2] = XAUT_MAR;
        ids[3] = UNCREATED;
        vm.prank(TIMELOCK);
        NAV.addMetaBalanceAdapter(address(adapter), ids);
    }

    /// @dev In USDT, 6 decimals: a USDT row moves it by exactly its amount.
    function _nav(address account) internal view returns (int256) {
        return NAV.getAccountNav(account, USDT).value;
    }

    function _supplyCollateral() internal {
        _supplyCollateral(XAUT_JAN);
    }

    function _supplyCollateral(bytes32 id) internal {
        IMidnight.Market memory market = MIDNIGHT.toMarket(id);
        vm.startPrank(borrower);
        IERC20(XAUT).forceApprove(address(MIDNIGHT), XAUT_COLLATERAL);
        IERC20(USDT).forceApprove(address(MIDNIGHT), USDT_COLLATERAL);
        MIDNIGHT.supplyCollateral(market, 0, XAUT_COLLATERAL, borrower);
        MIDNIGHT.supplyCollateral(market, 1, USDT_COLLATERAL, borrower);
        vm.stopPrank();
    }

    /// @return cash The USDT received for a debt of `UNITS`.
    function _borrow() internal returns (uint256 cash) {
        return _borrow(XAUT_JAN);
    }

    function _borrow(bytes32 id) internal returns (uint256 cash) {
        address ratifier = address(new AcceptingRatifier());
        deal(USDT, lender, UNITS);
        vm.startPrank(lender);
        IERC20(USDT).forceApprove(address(MIDNIGHT), UNITS);
        MIDNIGHT.setIsAuthorized(ratifier, true, lender);
        vm.stopPrank();

        IMidnightFull.Offer memory offer;
        offer.market = MIDNIGHT.toMarket(id);
        offer.buy = true;
        offer.maker = lender;
        offer.expiry = type(uint256).max;
        offer.tick = TICK;
        offer.ratifier = ratifier;
        offer.group = bytes32(bytes20(ratifier)); // one per offer: a maker's offers in the same group share their limit
        offer.maxUnits = uint128(UNITS);
        offer.continuousFeeCap = type(uint256).max;

        uint256 before = IERC20(USDT).balanceOf(borrower);
        vm.prank(borrower);
        MIDNIGHT.take(offer, "", UNITS, borrower, borrower, address(0), "");
        cash = IERC20(USDT).balanceOf(borrower) - before;
    }

    /// @notice The borrower buys `units` of January debt from another borrower, below par.
    /// @return cost The USDT paid.
    function _buyBack(uint256 units) internal returns (uint256 cost) {
        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        address seller = makeAddr("midnightSeller");
        address ratifier = address(new AcceptingRatifier());
        deal(XAUT, seller, XAUT_COLLATERAL);
        vm.startPrank(seller);
        IERC20(XAUT).forceApprove(address(MIDNIGHT), XAUT_COLLATERAL);
        MIDNIGHT.supplyCollateral(market, 0, XAUT_COLLATERAL, seller);
        MIDNIGHT.setIsAuthorized(ratifier, true, seller);
        vm.stopPrank();

        IMidnightFull.Offer memory offer;
        offer.market = market;
        offer.maker = seller;
        offer.expiry = type(uint256).max;
        offer.tick = TICK;
        offer.ratifier = ratifier;
        offer.group = bytes32(bytes20(ratifier)); // one per offer: a maker's offers in the same group share their limit
        offer.receiverIfMakerIsSeller = seller;
        offer.maxUnits = uint128(units);
        offer.continuousFeeCap = type(uint256).max;

        uint256 before = IERC20(USDT).balanceOf(borrower);
        vm.startPrank(borrower);
        IERC20(USDT).forceApprove(address(MIDNIGHT), units);
        MIDNIGHT.take(offer, "", units, borrower, address(0), address(0), "");
        vm.stopPrank();
        cost = before - IERC20(USDT).balanceOf(borrower);
    }

    function _fundBorrower() internal {
        deal(XAUT, borrower, XAUT_COLLATERAL);
        deal(USDT, borrower, USDT_COLLATERAL);
    }

    //
    // Configured markets
    //

    /// @notice DECLARED PIN: the ids in nav-config are one XAUt/USDT market in three maturities, the ones used here.
    function test_fork_configuredIds_areTheXautUsdtMaturities() public {
        bytes32[] memory ids = ConfigReader.readAdapterBytes32Array(
            vm, 1, "navMetaBalanceAdapters", "MorphoMidnightMarketsMeta", "instancesRaw"
        );
        assertEq(ids.length, 3);
        assertEq(ids[0], XAUT_JAN);
        assertEq(ids[1], XAUT_FEB);
        assertEq(ids[2], XAUT_MAR);
        uint256[3] memory maturities = [uint256(1_801_234_800), 1_803_654_000, 1_806_073_200];
        string[3] memory dates = ["2027-01-29", "2027-02-26", "2027-03-26"];
        for (uint256 i; i < ids.length; ++i) {
            IMidnight.Market memory market = MIDNIGHT.toMarket(ids[i]);
            assertEq(MIDNIGHT.touchMarket(market), ids[i], "the id is this market's id");
            assertEq(market.loanToken, USDT);
            assertEq(market.maturity, maturities[i]);
            assertEq(market.collateralParams.length, 2);
            assertEq(market.collateralParams[0].token, XAUT);
            assertEq(market.collateralParams[0].lltv, 0.77e18);
            assertEq(market.collateralParams[1].token, USDT);
            assertEq(market.collateralParams[1].lltv, 0.98e18);

            string[] memory labels = adapter.positionLabels(abi.encode(ids[i]));
            assertEq(labels.length, 2);
            assertEq(labels[0], "Midnight Market");
            assertEq(labels[1], string.concat("XAUt+USDT/USDT ", dates[i]));

            address[] memory assets = adapter.instanceAssets(ids[i]);
            assertEq(assets.length, 2);
            assertEq(assets[0], USDT);
            assertEq(assets[1], XAUT);
        }
    }

    function test_fork_uncreatedMarket_isEmptyAndDoesNotRevert() public {
        vm.expectRevert(abi.encodeWithSignature("MarketNotCreated()"));
        MIDNIGHT.toMarket(UNCREATED);

        assertEq(_rows(borrower, UNCREATED).length, 0);
        assertEq(adapter.instanceAssets(UNCREATED).length, 0);
        assertEq(adapter.positionLabels(abi.encode(UNCREATED)).length, 1);
    }

    //
    // Live accounts
    //

    /// @dev Its collateral is number 1 of the market, not number 0.
    function test_fork_liveBorrower_matchesDirectReads() public view {
        uint256 collateral = MIDNIGHT.collateral(CBBTC_USDC_JAN, CBBTC_BORROWER, 1);
        uint256 debt = MIDNIGHT.debt(CBBTC_USDC_JAN, CBBTC_BORROWER);
        assertGt(collateral, 0);
        assertGt(debt, 0);

        INAVCalculator.PositionBalance[] memory rows = _rows(CBBTC_BORROWER, CBBTC_USDC_JAN);
        assertEq(rows.length, 2);
        _assertRow(rows[0], CBBTC, collateral, false, PositionKind.Collateral, "collateral");
        _assertRow(rows[1], USDC, debt, true, PositionKind.Borrowed, "debt");
    }

    /// @dev Of its two collaterals the live NAV prices WETH and does not know the other.
    function test_fork_liveBorrower_unregisteredCollateralIsSkipped() public view {
        address other = MIDNIGHT.toMarket(LOSS_MARKET).collateralParams[0].token;
        assertFalse(NAV.isAssetRegistered(other));
        assertGt(MIDNIGHT.collateral(LOSS_MARKET, TWO_COLLATERAL_BORROWER, 0), 0);

        INAVCalculator.PositionBalance[] memory rows = _rows(TWO_COLLATERAL_BORROWER, LOSS_MARKET);
        assertEq(rows.length, 2);
        _assertRow(
            rows[0],
            WETH,
            MIDNIGHT.collateral(LOSS_MARKET, TWO_COLLATERAL_BORROWER, 1),
            false,
            PositionKind.Collateral,
            "WETH"
        );
        _assertRow(
            rows[1], USDC, MIDNIGHT.debt(LOSS_MARKET, TWO_COLLATERAL_BORROWER), true, PositionKind.Borrowed, "debt"
        );
    }

    /// @dev The stored credit still includes a loss the market has taken. With enough repaid units to withdraw, the row
    ///      must be what the contract itself leaves once it updates the position.
    function test_fork_liveLender_afterALoss_matchesTheUpdatedCredit() public {
        vm.mockCall(
            address(MIDNIGHT), abi.encodeCall(IMidnight.withdrawable, (LOSS_MARKET)), abi.encode(type(uint128).max)
        );
        uint256 stored = MIDNIGHT.credit(LOSS_MARKET, LOSS_LENDER);
        INAVCalculator.PositionBalance[] memory rows = _rows(LOSS_LENDER, LOSS_MARKET);
        assertEq(rows.length, 1);
        assertLt(rows[0].amount, stored, "the loss is taken off");

        MIDNIGHT.updatePosition(MIDNIGHT.toMarket(LOSS_MARKET), LOSS_LENDER);
        _assertRow(
            rows[0], USDC, MIDNIGHT.credit(LOSS_MARKET, LOSS_LENDER), false, PositionKind.Supplied, "updated credit"
        );
    }

    function test_fork_liveLender_wipedOut_hasNoRow() public view {
        assertGt(MIDNIGHT.credit(WIPED_MARKET, WIPED_LENDER), 0, "the stored credit is still there");
        assertEq(_rows(WIPED_LENDER, WIPED_MARKET).length, 0);
    }

    //
    // An XAUt/USDT loan opened on the fork
    //

    function test_fork_xautLoan_rowsMatchDirectReadsUntilRepaid() public {
        _fundBorrower();
        _supplyCollateral();
        uint256 cash = _borrow();
        assertLt(cash, UNITS, "the borrower receives less than face");

        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        uint256[3] memory dates = [block.timestamp, market.maturity, market.maturity + 1 days];
        for (uint256 i; i < dates.length; ++i) {
            vm.warp(dates[i]);
            INAVCalculator.PositionBalance[] memory rows = _rows(borrower, XAUT_JAN);
            assertEq(rows.length, 3);
            _assertRow(rows[0], XAUT, XAUT_COLLATERAL, false, PositionKind.Collateral, "XAUt");
            _assertRow(rows[1], USDT, USDT_COLLATERAL, false, PositionKind.Collateral, "USDT collateral");
            _assertRow(rows[2], USDT, MIDNIGHT.debt(XAUT_JAN, borrower), true, PositionKind.Borrowed, "debt");
            assertEq(rows[2].amount, UNITS, "face value on every date");
        }

        deal(USDT, borrower, UNITS);
        vm.startPrank(borrower);
        IERC20(USDT).forceApprove(address(MIDNIGHT), UNITS);
        MIDNIGHT.repay(market, UNITS, borrower, address(0), "");
        assertEq(IERC20(USDT).balanceOf(borrower), 0, "the reported debt is exactly what repaying cost");
        assertEq(_rows(borrower, XAUT_JAN).length, 2, "collateral only");
        MIDNIGHT.withdrawCollateral(market, 0, XAUT_COLLATERAL, borrower, borrower);
        MIDNIGHT.withdrawCollateral(market, 1, USDT_COLLATERAL, borrower, borrower);
        vm.stopPrank();
        assertEq(_rows(borrower, XAUT_JAN).length, 0, "closed");
    }

    /// @notice A liquidation with bad debt seizes collateral, repays part of the debt and writes off another part. Both
    ///         sides of the loan must read as Midnight then stores them.
    function test_fork_xautLoan_liquidatedWithBadDebt_matchesDirectReads() public {
        _fundBorrower();
        _supplyCollateral();
        _borrow();
        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        address oracle = market.collateralParams[0].oracle;
        vm.mockCall(oracle, abi.encodeCall(IOraclePrice.price, ()), abi.encode(IOraclePrice(oracle).price() / 4));

        address liquidator = makeAddr("liquidator");
        deal(USDT, liquidator, UNITS);
        vm.startPrank(liquidator);
        IERC20(USDT).forceApprove(address(MIDNIGHT), UNITS);
        (uint256 seized, uint256 repaid) =
            MIDNIGHT.liquidate(market, 0, XAUT_COLLATERAL / 2, 0, borrower, false, liquidator, address(0), "");
        vm.stopPrank();
        uint256 debt = MIDNIGHT.debt(XAUT_JAN, borrower);
        assertGt(debt, 0);
        assertLt(debt, UNITS - repaid, "part of the debt is written off");

        INAVCalculator.PositionBalance[] memory rows = _rows(borrower, XAUT_JAN);
        assertEq(rows.length, 3);
        _assertRow(rows[0], XAUT, XAUT_COLLATERAL - seized, false, PositionKind.Collateral, "XAUt left");
        _assertRow(rows[1], USDT, USDT_COLLATERAL, false, PositionKind.Collateral, "USDT collateral");
        _assertRow(rows[2], USDT, debt, true, PositionKind.Borrowed, "debt left");

        rows = _rows(lender, XAUT_JAN);
        assertEq(rows.length, 1);
        _assertRow(rows[0], USDT, repaid, false, PositionKind.Supplied, "what the liquidator repaid");
    }

    /// @notice After maturity a healthy loan can be liquidated. What is left must read as Midnight then stores it.
    function test_fork_xautLoan_liquidatedAfterMaturity_matchesDirectReads() public {
        _fundBorrower();
        _supplyCollateral();
        _borrow();
        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        vm.warp(market.maturity + 61 minutes);

        address liquidator = makeAddr("liquidator");
        deal(USDT, liquidator, UNITS);
        vm.startPrank(liquidator);
        IERC20(USDT).forceApprove(address(MIDNIGHT), UNITS);
        (uint256 seized,) = MIDNIGHT.liquidate(market, 0, 0, 30_000e6, borrower, true, liquidator, address(0), "");
        vm.stopPrank();
        assertGt(seized, 0);

        INAVCalculator.PositionBalance[] memory rows = _rows(borrower, XAUT_JAN);
        assertEq(rows.length, 3);
        _assertRow(rows[0], XAUT, XAUT_COLLATERAL - seized, false, PositionKind.Collateral, "XAUt left");
        _assertRow(rows[1], USDT, USDT_COLLATERAL, false, PositionKind.Collateral, "USDT collateral");
        _assertRow(rows[2], USDT, UNITS - 30_000e6, true, PositionKind.Borrowed, "debt left");
    }

    /// @notice The largest position Midnight allows, 16 held collaterals of a market's 128, all registered on the live
    ///         NAV: every row is there, and the read stays far below what a NAV read spends.
    function test_fork_largestPosition_isCompleteWithinTheGas() public {
        INAVCalculator.Asset[] memory registered = NAV.getRegisteredAssets();
        address[] memory tokens = new address[](128);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i] = i < 16 ? registered[i].asset : address(uint160(uint256(keccak256(abi.encode("filler", i)))));
        }
        _sort(tokens);

        address oracle = makeAddr("oracle");
        vm.mockCall(oracle, abi.encodeCall(IOraclePrice.price, ()), abi.encode(1e36));
        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        IMidnight.CollateralParams memory params = market.collateralParams[0];
        market.collateralParams = new IMidnight.CollateralParams[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            market.collateralParams[i] =
                IMidnight.CollateralParams(tokens[i], params.lltv, params.liquidationCursor, oracle);
        }
        bytes32 id = MIDNIGHT.touchMarket(market);

        vm.startPrank(borrower);
        for (uint256 i; i < tokens.length; ++i) {
            if (!NAV.isAssetRegistered(tokens[i])) continue;
            // Only the bookkeeping matters here, so no token has to move.
            vm.mockCall(tokens[i], abi.encodeWithSelector(IERC20.transferFrom.selector), abi.encode(true));
            MIDNIGHT.supplyCollateral(market, i, i + 1, borrower);
        }
        vm.stopPrank();

        uint256 gasBefore = gasleft();
        INAVCalculator.PositionBalance[] memory rows = _rows(borrower, id);
        assertLt(gasBefore - gasleft(), 1_500_000);
        assertEq(rows.length, 16);
        for (uint256 i; i < rows.length; ++i) {
            assertEq(rows[i].balanceAsset.asset, tokens[rows[i].amount - 1], "each amount sits on its own token");
        }
    }

    function _sort(address[] memory a) internal pure {
        for (uint256 i = 1; i < a.length; ++i) {
            address x = a[i];
            uint256 j = i;
            for (; j > 0 && a[j - 1] > x; --j) {
                a[j] = a[j - 1];
            }
            a[j] = x;
        }
    }

    /// @notice The lender's side of the same loan: nothing until the borrower repays, then exactly what it can take out.
    function test_fork_xautLoan_lenderCreditIsWhatCanBeWithdrawn() public {
        _fundBorrower();
        _supplyCollateral();
        _borrow();
        assertEq(MIDNIGHT.credit(XAUT_JAN, lender), UNITS);
        assertEq(_rows(lender, XAUT_JAN).length, 0, "nothing repaid yet");

        IMidnight.Market memory market = MIDNIGHT.toMarket(XAUT_JAN);
        vm.startPrank(borrower);
        IERC20(USDT).forceApprove(address(MIDNIGHT), 10_000e6);
        MIDNIGHT.repay(market, 10_000e6, borrower, address(0), "");
        vm.stopPrank();
        INAVCalculator.PositionBalance[] memory rows = _rows(lender, XAUT_JAN);
        assertEq(rows.length, 1);
        _assertRow(rows[0], USDT, 10_000e6, false, PositionKind.Supplied, "credit");

        vm.startPrank(lender);
        vm.expectRevert();
        MIDNIGHT.withdraw(market, 10_000e6 + 1, lender, lender);
        MIDNIGHT.withdraw(market, 10_000e6, lender, lender);
        vm.stopPrank();
    }

    //
    // The live NAV
    //

    function test_fork_nav_registered_followsTheLoan() public {
        _register();
        _fundBorrower();
        int256 start = _nav(borrower);
        assertGt(start, 0);

        _supplyCollateral();
        assertApproxEqAbs(_nav(borrower), start, 1, "posting collateral moves nothing");

        uint256 cash = _borrow();
        int256 opened = _nav(borrower);
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 interest = int256(UNITS - cash);
        assertApproxEqAbs(start - opened, interest, 1, "the whole term's interest is booked at the borrow");

        vm.startPrank(borrower);
        IERC20(USDT).forceApprove(address(MIDNIGHT), 10_000e6);
        MIDNIGHT.repay(MIDNIGHT.toMarket(XAUT_JAN), 10_000e6, borrower, address(0), "");
        vm.stopPrank();
        assertApproxEqAbs(_nav(borrower), opened, 1, "repaying early moves nothing");
    }

    /// @notice Buying debt back below par raises the NAV by the discount. Buying more than the debt makes the account a
    ///         lender, and the extra units must not count above what they cost.
    function test_fork_nav_buyback_countsNoMoreThanTheDebtClosed() public {
        _register();
        _fundBorrower();
        deal(USDT, borrower, 20_000e6); // the second buyback costs more than the loan leaves
        _supplyCollateral();
        _borrow();
        int256 opened = _nav(borrower);

        uint256 cost = _buyBack(20_000e6);
        assertEq(MIDNIGHT.debt(XAUT_JAN, borrower), UNITS - 20_000e6);
        // forge-lint: disable-next-line(unsafe-typecast)
        assertApproxEqAbs(_nav(borrower) - opened, int256(20_000e6 - cost), 1, "the discount obtained");

        int256 before = _nav(borrower);
        cost = _buyBack(UNITS - 20_000e6 + 10_000e6);
        assertEq(MIDNIGHT.debt(XAUT_JAN, borrower), 0);
        assertEq(MIDNIGHT.credit(XAUT_JAN, borrower), 10_000e6, "now a lender");
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 change = int256(UNITS - 20_000e6) - int256(cost);
        assertApproxEqAbs(_nav(borrower) - before, change, 1, "the extra units count for nothing");
    }

    /// @notice A roll: both maturities are open at once, each with its own collateral and debt, then January closes.
    function test_fork_nav_twoMaturities_countOnceEach() public {
        _register();
        deal(XAUT, borrower, 2 * XAUT_COLLATERAL);
        deal(USDT, borrower, 2 * USDT_COLLATERAL);
        int256 start = _nav(borrower);

        _supplyCollateral(XAUT_JAN);
        uint256 cash = _borrow(XAUT_JAN);
        _supplyCollateral(XAUT_FEB);
        cash += _borrow(XAUT_FEB);
        int256 both = _nav(borrower);
        // forge-lint: disable-next-line(unsafe-typecast)
        assertApproxEqAbs(start - both, int256(2 * UNITS - cash), 2, "the interest of both terms");

        vm.startPrank(borrower);
        IERC20(USDT).forceApprove(address(MIDNIGHT), UNITS);
        MIDNIGHT.repay(MIDNIGHT.toMarket(XAUT_JAN), UNITS, borrower, address(0), "");
        vm.stopPrank();
        assertApproxEqAbs(_nav(borrower), both, 2, "closing January at par moves nothing");
        assertEq(_rows(borrower, XAUT_JAN).length, 2);
        assertEq(_rows(borrower, XAUT_FEB).length, 3);
    }

    /// @notice DECLARED PIN: without the adapter the same loan loses its collateral and its debt, and the NAV is left
    ///         with only the borrowed cash.
    function test_fork_nav_unregistered_dropsThePosition() public {
        _fundBorrower();
        int256 start = _nav(borrower);

        _supplyCollateral();
        assertEq(_nav(borrower), 0, "the collateral has disappeared");

        uint256 cash = _borrow();
        // forge-lint: disable-next-line(unsafe-typecast)
        assertApproxEqAbs(_nav(borrower), int256(cash), 1, "only the borrowed cash is left");

        _register();
        // forge-lint: disable-next-line(unsafe-typecast)
        assertApproxEqAbs(_nav(borrower), start - int256(UNITS - cash), 1, "registering brings the net position back");
    }

    /// @notice Registering the adapter and its ids, one of them not created yet, leaves the live fund's NAV as it is.
    function test_fork_nav_registration_isNeutralForTheXautCarryFund() public {
        int256 before = _nav(XAUT_CARRY_SAFE);
        assertGt(before, 0);
        _register();
        assertEq(_nav(XAUT_CARRY_SAFE), before);
    }
}
