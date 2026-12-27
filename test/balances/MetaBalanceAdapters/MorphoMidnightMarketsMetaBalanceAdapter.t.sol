// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IComputedLabelSegments} from "src/balances/IComputedLabelSegments.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IPositionEnumerable} from "src/balances/IPositionEnumerable.sol";
import {
    IMidnight,
    MorphoMidnightMarketsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/MorphoMidnightMarketsMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";

/// @title MorphoMidnightMarketsMetaBalanceAdapter unit tests (MockMidnight, no fork)
contract MorphoMidnightMarketsMetaBalanceAdapterTest is BalanceAdapterTestBase {
    MorphoMidnightMarketsMetaBalanceAdapter internal adapter;
    MockMidnight internal midnight;
    Mock_ERC20 internal unregistered;

    // High bits set, as in a real market id.
    bytes32 internal constant MARKET = keccak256("market");
    bytes32 internal constant OTHER_MARKET = keccak256("other market");
    bytes32 internal constant UNCREATED = keccak256("uncreated");
    uint256 internal constant MATURITY = 1_801_234_800; // 2027-01-29 15:00 UTC

    function setUp() public override {
        super.setUp();
        vm.warp(MATURITY - 30 days);
        unregistered = new Mock_ERC20("XYZ", 18);
        midnight = new MockMidnight();
        adapter = new MorphoMidnightMarketsMetaBalanceAdapter(address(midnight), address(balances));
        // The shape of the live XAUt/USDT markets: two collaterals, one of them the loan token.
        midnight.createMarket(MARKET, address(usdc), _tokens(address(weth), address(usdc)), MATURITY);
    }

    //
    // Helpers
    //

    function _tokens(address a) internal pure returns (address[] memory t) {
        t = new address[](1);
        t[0] = a;
    }

    function _tokens(address a, address b) internal pure returns (address[] memory t) {
        t = new address[](2);
        t[0] = a;
        t[1] = b;
    }

    function _one(bytes32 id) internal pure returns (bytes32[] memory ids) {
        ids = new bytes32[](1);
        ids[0] = id;
    }

    /// @dev Calls the instance read directly: the fan-out would turn a revert into an empty answer.
    function _rows(bytes32 id, address filter) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.instancePositions(alice, id, filter);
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

    function _leaf(bytes32 id) internal view returns (string memory) {
        string[] memory labels = adapter.positionLabels(abi.encode(id));
        assertEq(labels.length, 2, "category + leaf");
        assertEq(labels[0], "Midnight Market");
        return labels[1];
    }

    //
    // Construction and interfaces
    //

    function test_constructor_codelessMidnight_reverts() public {
        vm.expectRevert();
        new MorphoMidnightMarketsMetaBalanceAdapter(makeAddr("codeless"), address(balances));
    }

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(adapter.supportsInterface(type(IPositionEnumerable).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertTrue(adapter.supportsInterface(type(IComputedLabelSegments).interfaceId));
        assertFalse(adapter.supportsInterface(0xffffffff));
    }

    function test_computedLabelSegments_declaresOnlyTheLeaf() public view {
        assertEq(adapter.computedLabelSegments(), 2, "bit 1: the pair and maturity");
    }

    //
    // Borrower rows
    //

    function test_borrower_reportsCollateralAndDebt() public {
        midnight.setCollateral(MARKET, alice, 0, 20e18);
        midnight.setDebt(MARKET, alice, 45_000e6);

        INAVCalculator.PositionBalance[] memory rows =
            adapter.getAdapterPositionsForInstances(alice, _one(MARKET), address(0));
        assertEq(rows.length, 2);
        _assertRow(rows[0], address(weth), 20e18, false, PositionKind.Collateral, "collateral");
        _assertRow(rows[1], address(usdc), 45_000e6, true, PositionKind.Borrowed, "debt");
        for (uint256 i; i < rows.length; ++i) {
            assertEq(rows[i].balanceAdapter, address(adapter));
            assertEq(rows[i].protocolBrand, ProtocolIds.MORPHO);
            assertEq(rows[i].protocolId, ProtocolIds.MORPHO);
            assertEq(rows[i].protocolSubId, ProtocolIds.MORPHO_MIDNIGHT_MARKETS);
            assertEq(rows[i].positionId, abi.encode(MARKET));
            assertEq(rows[i].positionInstanceId, bytes32(0));
            assertFalse(rows[i].isLocked);
        }
    }

    /// @dev Face value does not move with time, before or after maturity.
    function test_debt_isFaceValueAtEveryDate() public {
        midnight.setCollateral(MARKET, alice, 0, 20e18);
        midnight.setDebt(MARKET, alice, 45_000e6);

        uint256[4] memory dates = [MATURITY - 30 days, MATURITY - 1, MATURITY, MATURITY + 10 days];
        for (uint256 i; i < dates.length; ++i) {
            vm.warp(dates[i]);
            INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(0));
            assertEq(rows.length, 2);
            assertEq(rows[1].amount, 45_000e6, "debt stays at face");
        }
    }

    function test_loanTokenAsCollateral_givesTwoRowsInTheSameAsset() public {
        midnight.setCollateral(MARKET, alice, 0, 20e18);
        midnight.setCollateral(MARKET, alice, 1, 1_000e6);
        midnight.setDebt(MARKET, alice, 45_000e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(0));
        assertEq(rows.length, 3);
        _assertRow(rows[0], address(weth), 20e18, false, PositionKind.Collateral, "first collateral");
        _assertRow(rows[1], address(usdc), 1_000e6, false, PositionKind.Collateral, "loan token collateral");
        _assertRow(rows[2], address(usdc), 45_000e6, true, PositionKind.Borrowed, "debt");
    }

    /// @dev Only the held indices give a row, up to the last one a market can have.
    function test_collateral_isReadAtItsOwnIndex() public {
        address[] memory tokens = new address[](128);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i] = address(uint160(0x1000 + i));
        }
        tokens[1] = address(weth);
        tokens[127] = address(dai);
        midnight.createMarket(OTHER_MARKET, address(usdc), tokens, MATURITY);
        midnight.setCollateral(OTHER_MARKET, alice, 1, 3e18);
        midnight.setCollateral(OTHER_MARKET, alice, 127, 7e18);
        midnight.setDebt(OTHER_MARKET, alice, 100e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(OTHER_MARKET, address(0));
        assertEq(rows.length, 3);
        _assertRow(rows[0], address(weth), 3e18, false, PositionKind.Collateral, "index 1");
        _assertRow(rows[1], address(dai), 7e18, false, PositionKind.Collateral, "index 127");
        _assertRow(rows[2], address(usdc), 100e6, true, PositionKind.Borrowed, "debt");
    }

    //
    // Registration guards
    //

    function test_unregisteredCollateral_isSkippedAndTheRestStays() public {
        midnight.createMarket(OTHER_MARKET, address(usdc), _tokens(address(unregistered), address(weth)), MATURITY);
        midnight.setCollateral(OTHER_MARKET, alice, 0, 5e18);
        midnight.setCollateral(OTHER_MARKET, alice, 1, 2e18);
        midnight.setDebt(OTHER_MARKET, alice, 100e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(OTHER_MARKET, address(0));
        assertEq(rows.length, 2);
        _assertRow(rows[0], address(weth), 2e18, false, PositionKind.Collateral, "registered collateral");
        _assertRow(rows[1], address(usdc), 100e6, true, PositionKind.Borrowed, "debt");
    }

    /// @dev Reporting the collateral alone would overstate the NAV by the whole debt.
    function test_unregisteredLoanToken_withDebt_reportsNothing() public {
        midnight.createMarket(OTHER_MARKET, address(unregistered), _tokens(address(weth)), MATURITY);
        midnight.setCollateral(OTHER_MARKET, alice, 0, 5e18);
        midnight.setDebt(OTHER_MARKET, alice, 1);

        assertEq(_rows(OTHER_MARKET, address(0)).length, 0, "collateral must not stand alone");
        assertEq(_rows(OTHER_MARKET, address(weth)).length, 0, "nor through an asset filter");
    }

    function test_unregisteredLoanToken_withoutDebt_stillReportsCollateral() public {
        midnight.createMarket(OTHER_MARKET, address(unregistered), _tokens(address(weth)), MATURITY);
        midnight.setCollateral(OTHER_MARKET, alice, 0, 5e18);
        midnight.setCredit(OTHER_MARKET, alice, 10e18, 10e18);

        INAVCalculator.PositionBalance[] memory rows = _rows(OTHER_MARKET, address(0));
        assertEq(rows.length, 1);
        _assertRow(rows[0], address(weth), 5e18, false, PositionKind.Collateral, "collateral");
    }

    //
    // Credit
    //

    /// @dev Losses and fees since the account's last update are not in the stored figure.
    function test_credit_isTheClaimableAmountNotTheStoredOne() public {
        midnight.setCredit(MARKET, alice, 1_000e6, 950e6);
        midnight.setWithdrawable(MARKET, 950e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(0));
        assertEq(rows.length, 1);
        _assertRow(rows[0], address(usdc), 950e6, false, PositionKind.Supplied, "credit");
        assertFalse(rows[0].isLocked);
    }

    /// @dev Beyond what borrowers have repaid, credit cannot be taken out at par.
    function test_credit_isCappedAtWhatCanBeWithdrawn() public {
        midnight.setCredit(MARKET, alice, 1_000e6, 950e6);
        assertEq(_rows(MARKET, address(0)).length, 0, "nothing repaid yet");

        midnight.setWithdrawable(MARKET, 400e6);
        INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(0));
        assertEq(rows.length, 1);
        _assertRow(rows[0], address(usdc), 400e6, false, PositionKind.Supplied, "credit");
    }

    function test_credit_fullyLost_givesNoRow() public {
        midnight.setCredit(MARKET, alice, 1_000e6, 0);
        midnight.setWithdrawable(MARKET, 1_000e6);
        assertEq(_rows(MARKET, address(0)).length, 0);
    }

    function test_credit_nextToCollateral() public {
        midnight.setCollateral(MARKET, alice, 0, 1e18);
        midnight.setCredit(MARKET, alice, 1_000e6, 1_000e6);
        midnight.setWithdrawable(MARKET, 1_000e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(0));
        assertEq(rows.length, 2);
        _assertRow(rows[0], address(weth), 1e18, false, PositionKind.Collateral, "collateral");
        _assertRow(rows[1], address(usdc), 1_000e6, false, PositionKind.Supplied, "credit");
    }

    //
    // Asset filter, empty and uncreated markets
    //

    function test_assetFilter() public {
        midnight.setCollateral(MARKET, alice, 0, 20e18);
        midnight.setCollateral(MARKET, alice, 1, 1_000e6);
        midnight.setDebt(MARKET, alice, 45_000e6);

        INAVCalculator.PositionBalance[] memory rows = _rows(MARKET, address(weth));
        assertEq(rows.length, 1);
        _assertRow(rows[0], address(weth), 20e18, false, PositionKind.Collateral, "collateral only");

        rows = _rows(MARKET, address(usdc));
        assertEq(rows.length, 2);
        _assertRow(rows[0], address(usdc), 1_000e6, false, PositionKind.Collateral, "loan token collateral");
        _assertRow(rows[1], address(usdc), 45_000e6, true, PositionKind.Borrowed, "debt");

        assertEq(_rows(MARKET, address(dai)).length, 0, "an asset outside the market");
    }

    function test_noPosition_isEmpty() public view {
        assertEq(_rows(MARKET, address(0)).length, 0);
    }

    /// @dev Called without the fan-out's `try`, so a revert would fail the test.
    function test_uncreatedMarket_isEmptyAndDoesNotRevert() public {
        vm.expectRevert(MockMidnight.MarketNotCreated.selector);
        midnight.toMarket(UNCREATED);

        assertEq(_rows(UNCREATED, address(0)).length, 0, "rows");
        assertEq(adapter.instanceAssets(UNCREATED).length, 0, "assets");
        assertEq(adapter.instancePositionId(UNCREATED), abi.encode(UNCREATED), "positionId");
    }

    function test_uncreatedMarket_leavesTheOtherInstances() public {
        midnight.setCollateral(MARKET, alice, 0, 20e18);
        midnight.setDebt(MARKET, alice, 45_000e6);
        bytes32[] memory ids = new bytes32[](2);
        ids[0] = UNCREATED;
        ids[1] = MARKET;
        assertEq(adapter.getAdapterPositionsForInstances(alice, ids, address(0)).length, 2);
    }

    //
    // Assets
    //

    function test_underlyingAssets_listsTheLoanTokenOnce() public view {
        address[] memory assets = adapter.underlyingAssetsSupportedForInstances(_one(MARKET));
        assertEq(assets.length, 2);
        assertEq(assets[0], address(usdc), "loan token");
        assertEq(assets[1], address(weth), "collateral");
    }

    //
    // Labels
    //

    function test_labels_pairAndMaturity() public {
        assertEq(_leaf(MARKET), "WETH+USDC/USDC 2027-01-29");

        midnight.createMarket(OTHER_MARKET, address(usdc), _tokens(address(weth), address(usdc)), MATURITY + 28 days);
        assertEq(_leaf(OTHER_MARKET), "WETH+USDC/USDC 2027-02-26", "same pair, other maturity");
    }

    function test_labels_dates() public {
        _assertDate(0, "1970-01-01");
        _assertDate(951_782_399, "2000-02-28");
        _assertDate(951_782_400, "2000-02-29");
        _assertDate(1_798_761_599, "2026-12-31");
        _assertDate(1_798_761_600, "2027-01-01");
        _assertDate(1_835_395_200, "2028-02-29");
        _assertDate(4_107_456_000, "2100-02-28");
        _assertDate(4_107_542_400, "2100-03-01");
        _assertDate(4_956_508_800, "2127-01-25");
    }

    function _assertDate(uint256 maturity, string memory expected) internal {
        bytes32 id = keccak256(abi.encode("date", maturity));
        midnight.createMarket(id, address(usdc), _tokens(address(weth)), maturity);
        assertEq(_leaf(id), string.concat("WETH/USDC ", expected));
    }

    function test_labels_unreadableSymbol_isAQuestionMark() public {
        midnight.createMarket(OTHER_MARKET, address(usdc), _tokens(makeAddr("codeless")), MATURITY);
        assertEq(_leaf(OTHER_MARKET), "?/USDC 2027-01-29");
    }

    /// @dev The worst market Midnight allows, with every symbol read burning its whole allowance, inside the gas
    ///      NAVCalculator gives one label read.
    function test_labels_manyCollaterals_areCappedWithinTheLabelGas() public {
        address[] memory tokens = new address[](128);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i] = address(new GasBurningToken());
        }
        midnight.createMarket(OTHER_MARKET, tokens[0], tokens, MATURITY);

        string[] memory labels = adapter.positionLabels{gas: 1_000_000}(abi.encode(OTHER_MARKET));
        assertEq(labels.length, 2);
        assertEq(labels[1], "?+?+?+?+124 more/? 2027-01-29");
    }

    function test_labels_uncreatedMarket_isTheCategoryOnly() public view {
        string[] memory labels = adapter.positionLabels(abi.encode(UNCREATED));
        assertEq(labels.length, 1);
        assertEq(labels[0], "Midnight Market");
    }

    function test_labels_malformedPositionId_isEmpty() public view {
        assertEq(adapter.positionLabels("").length, 0, "empty");
        assertEq(adapter.positionLabels(hex"0102030405060708090a0b0c").length, 0, "truncated");
        assertEq(adapter.positionLabels(abi.encode(MARKET, uint256(1))).length, 0, "over-long");
    }
}

/// @notice Mock of the Midnight reads the adapter uses, with the deployed contract's behaviour for an uncreated
///         market: `position` answers zeros, `tickSpacing` answers 0 and `toMarket` reverts.
/// @dev Keeps each market in contract code, as Midnight does: read from storage, a 128-collateral market would cost
///      more than a label read is given.
contract MockMidnight {
    error MarketNotCreated();

    struct Stored {
        uint128 credit;
        uint128 claimable;
        uint128 debt;
        uint128 collateralBitmap;
        mapping(uint256 => uint128) collateral;
    }

    mapping(bytes32 => address) private _markets;
    mapping(bytes32 => mapping(address => Stored)) private _positions;
    mapping(bytes32 => uint128) public withdrawable;

    function setWithdrawable(bytes32 id, uint128 units) external {
        withdrawable[id] = units;
    }

    function createMarket(bytes32 id, address loanToken, address[] memory collaterals, uint256 maturity) external {
        IMidnight.Market memory market;
        market.chainId = block.chainid;
        market.midnight = address(this);
        market.loanToken = loanToken;
        market.maturity = maturity;
        market.collateralParams = new IMidnight.CollateralParams[](collaterals.length);
        for (uint256 i; i < collaterals.length; ++i) {
            market.collateralParams[i] = IMidnight.CollateralParams(collaterals[i], 0.86e18, 0.3e18, address(1));
        }
        // Init code that returns whatever follows its own 11 bytes.
        bytes memory initCode = abi.encodePacked(hex"600b380380600b5f395ff3", abi.encode(market));
        address stored;
        assembly ("memory-safe") {
            stored := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(stored != address(0), "market not stored");
        _markets[id] = stored;
    }

    function setCollateral(bytes32 id, address user, uint256 index, uint128 amount) external {
        _positions[id][user].collateral[index] = amount;
        _positions[id][user].collateralBitmap |= uint128(1 << index);
    }

    function setDebt(bytes32 id, address user, uint128 debt) external {
        _positions[id][user].debt = debt;
    }

    /// @param claimable What {updatePositionView} answers: `stored` less losses and accrued fees.
    function setCredit(bytes32 id, address user, uint128 stored, uint128 claimable) external {
        _positions[id][user].credit = stored;
        _positions[id][user].claimable = claimable;
    }

    function position(bytes32 id, address user)
        external
        view
        returns (uint128, uint128, uint128, uint128, uint128, uint128)
    {
        Stored storage p = _positions[id][user];
        return (p.credit, 0, 0, 0, p.debt, p.collateralBitmap);
    }

    function collateral(bytes32 id, address user, uint256 index) external view returns (uint128) {
        return _positions[id][user].collateral[index];
    }

    function tickSpacing(bytes32 id) external view returns (uint8) {
        return _markets[id] == address(0) ? 0 : 4;
    }

    function toMarket(bytes32 id) external view returns (IMidnight.Market memory) {
        if (_markets[id] == address(0)) revert MarketNotCreated();
        return abi.decode(_markets[id].code, (IMidnight.Market));
    }

    function updatePositionView(IMidnight.Market memory market, bytes32 id, address user)
        external
        view
        returns (uint128, uint128, uint128)
    {
        require(keccak256(abi.encode(market)) == keccak256(_markets[id].code), "market does not match the id");
        return (_positions[id][user].claimable, 0, 0);
    }
}

/// @notice A token whose `symbol()` burns all the gas it is given.
contract GasBurningToken {
    function symbol() external pure returns (string memory) {
        while (true) {}
        return "";
    }
}
