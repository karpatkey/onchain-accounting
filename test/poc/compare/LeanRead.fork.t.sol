// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test, console2} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// Layout of the deployed NAVCalculator's `getPriceData` return (12 static words).
struct PriceDataLike {
    address priceFeed;
    uint8 priceType;
    int256 price;
    uint8 decimals;
    uint256 chainlinkHeartbeat;
    uint256 updatedAt;
    bool stale;
    bool sequencerDown;
    uint256 healthyFeedCount;
    bool irregular;
    uint256 divergenceBps;
    uint256 monitorFeedCount;
}

interface INavPrices {
    function getPriceData(address asset) external view returns (PriceDataLike memory);
}

interface IERC4626Like {
    function balanceOf(address account) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

interface IAttestedLike {
    function getAdapterBalances(address account)
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt);
}

interface IMorphoBlueLike {
    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);
}

interface IAavePoolLike {
    /// Returns `UserConfigurationMap { uint256 data }`: bit 2·id is "borrowing reserve id".
    function getUserConfiguration(address user) external view returns (uint256);
}

interface IScaledBalanceLike {
    function scaledBalanceOf(address user) external view returns (uint256);
}

/// Prototype: each declared position read as what it is on chain, priced from one cached feed read per asset.
///   Balance  — a token whose balance IS the underlying amount: wallet tokens, Aave aTokens, Compound III comets
///              (all three already include accrued interest in `balanceOf`).
///   Debt     — an Aave variable-debt token, subtracted.
///   Vault    — an ERC-4626 vault (Morpho Vault V2, yoVault): shares converted with `convertToAssets`.
/// Attested caches (Merkl rewards) are read through their own `getAdapterBalances`.
contract LeanFundReader {
    INavPrices public immutable NAV;

    enum Kind {
        Balance,
        Debt,
        Vault
    }
    struct Leg {
        address token;
        address underlying;
        Kind kind;
    }

    /// One Aave-style market (Aave V3, Spark), its reserves in reserve-id order.
    struct AaveMarket {
        address pool;
        address[] aTokens;
        address[] debtTokens;
        address[] underlyings;
    }

    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    struct Px {
        address[] seen;
        uint256[] usd18;
        uint8[] dec;
        uint256 n;
    }

    // A fund's declared positions kept on-chain, as a FundConfig-style registry would: the settlement read loads
    // them from storage instead of trusting a list in calldata.
    mapping(address account => Leg[]) internal _declaredLegs;
    mapping(address account => address[]) internal _declaredAttested;

    constructor(address nav) {
        NAV = INavPrices(nav);
    }

    function declare(address account, Leg[] calldata legs, address[] calldata attested) external {
        delete _declaredLegs[account];
        for (uint256 i; i < legs.length; ++i) {
            _declaredLegs[account].push(legs[i]);
        }
        _declaredAttested[account] = attested;
    }

    function valueDeclared(address account, address quote) external view returns (int256) {
        return _value(account, quote, _declaredLegs[account], _declaredAttested[account]);
    }

    function value(address account, address quote, Leg[] calldata legs, address[] calldata attested)
        external
        view
        returns (int256)
    {
        return _value(account, quote, legs, attested);
    }

    function _value(address account, address quote, Leg[] memory legs, address[] memory attested)
        private
        view
        returns (int256)
    {
        Px memory px = _newPx();
        int256 usd = _legsUsd(px, account, legs) + _adaptersUsd(px, account, attested, false);
        return _toQuote(px, usd, quote);
    }

    function _newPx() private pure returns (Px memory) {
        return Px(new address[](64), new uint256[](64), new uint8[](64), 0);
    }

    function _legsUsd(Px memory px, address account, Leg[] memory legs) private view returns (int256 usd) {
        for (uint256 i; i < legs.length; ++i) {
            Leg memory l = legs[i];
            uint256 amount = l.token == NATIVE ? account.balance : IERC4626Like(l.token).balanceOf(account);
            if (amount == 0) continue;
            if (l.kind == Kind.Vault) amount = IERC4626Like(l.token).convertToAssets(amount);
            int256 v = int256(_usdValue(px, l.underlying, amount));
            usd += l.kind == Kind.Debt ? -v : v;
        }
    }

    /// Adapters read through their own `getAdapterBalances` (attested caches, and in the full scan every adapter
    /// not yet given a lean read). `tolerant`: an adapter that reverts is counted, not fatal.
    function _adaptersUsd(Px memory px, address account, address[] memory adapters, bool tolerant)
        private
        view
        returns (int256 usd)
    {
        for (uint256 i; i < adapters.length; ++i) {
            try IAttestedLike(adapters[i]).getAdapterBalances(account) returns (
                address[] memory assets, uint256[] memory amounts, bool[] memory isDebt
            ) {
                for (uint256 j; j < assets.length; ++j) {
                    if (amounts[j] == 0) continue;
                    int256 v = int256(_usdValue(px, assets[j], amounts[j]));
                    usd += isDebt[j] ? -v : v;
                }
            } catch {
                require(tolerant, "adapter read reverted");
            }
        }
    }

    /// Aave-style market without touching empty reserves' interest maths: `scaledBalanceOf` (one storage read in
    /// the aToken) gates the full `balanceOf`; debt is read only where the user-configuration bitmap says
    /// "borrowing". Supply is NOT taken from the bitmap: a supplied reserve need not be flagged as collateral.
    function _aaveUsd(Px memory px, address account, AaveMarket memory m) private view returns (int256 usd) {
        uint256 cfg = IAavePoolLike(m.pool).getUserConfiguration(account);
        for (uint256 i; i < m.aTokens.length; ++i) {
            bool borrowing = (cfg >> (2 * i)) & 1 == 1;
            // Reserves whose asset has no NAV price feed are left out of the market list (address(0)). Supply
            // there is skipped, as the deployed Aave adapter does (`if (!found) continue`): anyone can send dust
            // to it, and it can't be valued. Debt there can't be created by a third party and would make the
            // supplies look like pure credit, so it fails the read (the deployed adapter drops the instance).
            if (m.aTokens[i] == address(0)) {
                require(!borrowing, "unpriced Aave debt");
                continue;
            }
            if (IScaledBalanceLike(m.aTokens[i]).scaledBalanceOf(account) != 0) {
                usd += int256(_usdValue(px, m.underlyings[i], IERC4626Like(m.aTokens[i]).balanceOf(account)));
            }
            if (borrowing) {
                usd -= int256(_usdValue(px, m.underlyings[i], IERC4626Like(m.debtTokens[i]).balanceOf(account)));
            }
        }
    }

    function _toQuote(Px memory px, int256 usd, address quote) private view returns (int256) {
        (uint256 q, uint8 qd) = _px(px, quote);
        return usd * int256(10 ** qd) / int256(q);
    }

    /// Full lean scan of the registry: every Aave-style market (bitmap-gated), every vault / comet / registered
    /// wallet asset (legs), every Morpho Blue market (empty check), and every remaining adapter valued by the NAV
    /// calculator itself in one `getAccountNavForAdapters` call — those are NOT lean yet, so this is an upper
    /// bound. (Their own `getAdapterBalances` is not enough: meta adapters return nothing from it, which dropped
    /// staking-token positions in an earlier version of this scan.)
    function fullScan(
        address account,
        address quote,
        AaveMarket[] calldata markets,
        Leg[] calldata legs,
        address[] calldata adapters,
        address morphoBlue,
        bytes32[] calldata blueIds
    ) external view returns (int256) {
        Px memory px = _newPx();
        int256 usd;
        for (uint256 i; i < markets.length; ++i) {
            usd += _aaveUsd(px, account, markets[i]);
        }
        usd += _legsUsd(px, account, legs);
        for (uint256 i; i < blueIds.length; ++i) {
            (uint256 s, uint128 b, uint128 c) = IMorphoBlueLike(morphoBlue).position(blueIds[i], account);
            require(s == 0 && b == 0 && c == 0, "Morpho Blue position valuation not prototyped");
        }
        return _toQuote(px, usd, quote) + _restInQuote(account, quote, adapters);
    }

    /// The remaining adapters through the NAV calculator's own slice read, in the quote asset. A revert fails
    /// the scan. (PartialNAV word 0 is the struct offset, word 1 is `value`.)
    function _restInQuote(address account, address quote, address[] calldata adapters)
        private
        view
        returns (int256 value)
    {
        if (adapters.length == 0) return 0;
        (bool ok, bytes memory ret) = address(NAV).staticcall(
            abi.encodeWithSignature("getAccountNavForAdapters(address,address,address[])", account, quote, adapters)
        );
        require(ok, "remaining adapters read reverted");
        assembly {
            value := mload(add(ret, 64))
        }
    }

    /// Registry-scan variant: the same lean read over EVERY registered instance of the scanned families, plus a
    /// Morpho Blue market check per registered market id. Prototype limit: a non-empty Blue position reverts, as
    /// valuing it is not implemented here (USD Alpha holds none).
    function valueScan(
        address account,
        address quote,
        Leg[] calldata legs,
        address[] calldata attested,
        address morphoBlue,
        bytes32[] calldata blueIds
    ) external view returns (int256) {
        for (uint256 i; i < blueIds.length; ++i) {
            (uint256 s, uint128 b, uint128 c) = IMorphoBlueLike(morphoBlue).position(blueIds[i], account);
            require(s == 0 && b == 0 && c == 0, "Morpho Blue position valuation not prototyped");
        }
        return _value(account, quote, legs, attested);
    }

    function _usdValue(Px memory px, address asset, uint256 amount) private view returns (uint256) {
        (uint256 u, uint8 d) = _px(px, asset);
        return Math.mulDiv(amount, u, 10 ** d);
    }

    /// Feed price normalised to 18 decimals and the token's decimals; refuses a stale or irregular feed.
    function _px(Px memory px, address asset) private view returns (uint256, uint8) {
        for (uint256 i; i < px.n; ++i) {
            if (px.seen[i] == asset) return (px.usd18[i], px.dec[i]);
        }
        PriceDataLike memory p = NAV.getPriceData(asset);
        require(!p.stale && !p.irregular && p.price > 0, "unusable price");
        px.seen[px.n] = asset;
        px.usd18[px.n] = uint256(p.price) * 10 ** (18 - p.decimals);
        px.dec[px.n] = asset == NATIVE ? 18 : IERC20Metadata(asset).decimals();
        return (px.usd18[px.n], px.dec[px.n++]);
    }
}

interface IAaveDataProviderLike {
    struct TokenData {
        string symbol;
        address tokenAddress;
    }

    function getAllReservesTokens() external view returns (TokenData[] memory);
    function getReserveTokensAddresses(address asset) external view returns (address, address, address);
}

interface INavRegistryLike {
    function getMetaInstances(address adapter) external view returns (bytes32[] memory);
    function getAllAdapters() external view returns (address[] memory);
}

interface IAavePoolReservesLike {
    function getReservesList() external view returns (address[] memory);
    function getReserveData(address asset)
        external
        view
        returns (
            uint256 configuration,
            uint128 liquidityIndex,
            uint128 currentLiquidityRate,
            uint128 variableBorrowIndex,
            uint128 currentVariableBorrowRate,
            uint128 currentStableBorrowRate,
            uint40 lastUpdateTimestamp,
            uint16 id,
            address aTokenAddress,
            address stableDebtTokenAddress,
            address variableDebtTokenAddress,
            address interestRateStrategyAddress,
            uint128 accruedToTreasury,
            uint128 unbacked,
            uint128 isolationModeTotalDebt
        );
}

interface IAaveSupplyLike {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
}

interface IAaveBorrowLike {
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
}

interface IVaultDepositLike {
    function deposit(uint256 assets, address receiver) external returns (uint256);
}

interface ICometSupplyLike {
    function supplyTo(address dst, address asset, uint256 amount) external;
}

interface IRegisteredAssetsLike {
    struct AssetInfo {
        address asset;
        string symbol;
        uint8 decimals;
    }

    function getRegisteredAssets() external view returns (AssetInfo[] memory);
}

interface ISupportedAssetsLike {
    function underlyingAssetsSupported() external view returns (address[] memory);
}

interface IVaultAssetLike {
    function asset() external view returns (address);
}

interface ICometBaseLike {
    function baseToken() external view returns (address);
}

/// Run cold: `forge test --match-path test/poc/v4linear/AaveLeanRead.fork.t.sol --isolate -vv`
contract AaveLeanReadForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_548_683;

    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant AAVE_ADAPTER = 0xa1b3c695A768A6Ce571fF699F463224CB32260C1;
    address internal constant MORPHO_ADAPTER = 0x72a012B30b240458C3f79fd20E5c2A907d77e54f;
    address internal constant COMPOUND_ADAPTER = 0xDf85833a69B74e86e38160405a12bA7356AcdCdf;
    address internal constant MERKL_ADAPTER = 0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF;

    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant USDS = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address internal constant SUSDS = 0xa3931d71877C0E7a3148CB7Eb4463524FEc27fbD;
    // Aave V3 Core aTokens / variable-debt tokens, from the data provider's getReserveTokensAddresses.
    address internal constant A_WETH = 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8;
    address internal constant D_WETH = 0xeA51d7853EEFb32b6ee06b1C12E6dcCA88Be0fFE;
    address internal constant A_USDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address internal constant D_USDC = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;
    address internal constant A_USDT = 0x23878914EFE38d27C4D67Ab83ed1b93A74D4086a;
    address internal constant D_USDT = 0x6df1C1E379bC5a00a7b4C6e67A203333772f45A8;
    // USD Alpha's vaults and comet.
    address internal constant KPK_USDC_PRIME = 0x4Ef53d2cAa51C447fdFEEedee8F07FD1962C9ee6;
    address internal constant KPK_USDC_YIELD = 0xD5cCe260E7a755DDf0Fb9cdF06443d593AaeaA13;
    address internal constant KPK_USDC_YIELD_RWA = 0x7a72bcD2c3F7F7e4D6679170a0625bAB15D7DDa1;
    address internal constant YO_ECO_VAULT = 0x355A1c6A3f1946d4DbD7cE932492925AB9F261a7;
    address internal constant KPK_USDT_PRIME = 0x870F0BF29A25A40E7CC087cD5C53e70C11F2C8A8;
    address internal constant CI_USDC_V3 = 0x207158a267CBD2598BB3d611D8CBdEE2709F2F8C;

    address internal constant ETH_ALPHA_SAFE = 0x99b9F5F24205Cb88E33b1CC72008f644Fc23768b;
    address internal constant USD_ALPHA_SAFE = 0x38F6a1B46144fAEe6a6D9F79D8dE264C18e23848;
    // Carry funds: collateral supplied on Aave, USDC borrowed and lent into Morpho/yo vaults.
    address internal constant XAUT = 0x68749665FF8D2d112Fa859AA293F07A622782F38;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant A_XAUT = 0x8A2b6f94Ff3A89a03E8c02Ee92b55aF90c9454A2;
    address internal constant A_WBTC = 0x5Ee5bf7ae06D1Be5997A1A72006FE6C607eC6DE8;
    address internal constant A_CBBTC = 0x5c647cE0Ae10658ec44FA4E11A51c96e94efd1Dd;
    address internal constant XAUT_SAFE = 0x67269455871526A052cA89329218a41e810Ecc15;
    address internal constant BTC_SAFE = 0x0295E5d0530C23E560CdbFc097C488a0A0D7752D;
    address internal constant CBBTC_SAFE = 0xc7B7Fe7DFfb11869023dA5C327e725B361bdFe5D;

    LeanFundReader internal reader;

    function setUp() public virtual {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), FORK_BLOCK);
        reader = new LeanFundReader(NAV);
    }

    function _leg(address token, address underlying, LeanFundReader.Kind kind)
        internal
        pure
        returns (LeanFundReader.Leg memory)
    {
        return LeanFundReader.Leg(token, underlying, kind);
    }

    // ---- per protocol, against the deployed adapter ----

    function test_ethAlphaAave() public {
        LeanFundReader.Leg[] memory legs = new LeanFundReader.Leg[](2);
        legs[0] = _leg(A_WETH, WETH, LeanFundReader.Kind.Balance);
        legs[1] = _leg(D_WETH, WETH, LeanFundReader.Kind.Debt);
        _compare("ETH Alpha Aave", ETH_ALPHA_SAFE, WETH, AAVE_ADAPTER, legs, new address[](0));
    }

    function test_usdAlphaAave() public {
        LeanFundReader.Leg[] memory legs = new LeanFundReader.Leg[](4);
        legs[0] = _leg(A_USDC, USDC, LeanFundReader.Kind.Balance);
        legs[1] = _leg(D_USDC, USDC, LeanFundReader.Kind.Debt);
        legs[2] = _leg(A_USDT, USDT, LeanFundReader.Kind.Balance);
        legs[3] = _leg(D_USDT, USDT, LeanFundReader.Kind.Debt);
        _compare("USD Alpha Aave", USD_ALPHA_SAFE, USDC, AAVE_ADAPTER, legs, new address[](0));
    }

    function test_usdAlphaMorpho() public {
        _compare("USD Alpha Morpho", USD_ALPHA_SAFE, USDC, MORPHO_ADAPTER, _vaultLegs(), new address[](0));
    }

    function test_usdAlphaCompound() public {
        LeanFundReader.Leg[] memory legs = new LeanFundReader.Leg[](1);
        legs[0] = _leg(CI_USDC_V3, USDC, LeanFundReader.Kind.Balance);
        _compare("USD Alpha Compound", USD_ALPHA_SAFE, USDC, COMPOUND_ADAPTER, legs, new address[](0));
    }

    function test_usdAlphaMerkl() public {
        address[] memory att = new address[](1);
        att[0] = MERKL_ADAPTER;
        _compare("USD Alpha Merkl", USD_ALPHA_SAFE, USDC, MERKL_ADAPTER, new LeanFundReader.Leg[](0), att);
    }

    // ---- whole funds, against the full getAccountNav ----

    /// Aave WETH legs plus wallet WETH. The fund's LST dust (rsETH, wstETH, stETH: 0.004 bps) is left out.
    function test_ethAlphaFund() public {
        LeanFundReader.Leg[] memory legs = new LeanFundReader.Leg[](3);
        legs[0] = _leg(A_WETH, WETH, LeanFundReader.Kind.Balance);
        legs[1] = _leg(D_WETH, WETH, LeanFundReader.Kind.Debt);
        legs[2] = _leg(WETH, WETH, LeanFundReader.Kind.Balance);
        _compareFull("ETH Alpha fund", ETH_ALPHA_SAFE, WETH, legs, new address[](0), 1e13);
    }

    /// Every material position: 5 vaults, the comet, Aave USDC/USDT supply and debt, wallet USDC/USDT/USDS/sUSDS,
    /// and Merkl rewards. Symbiotic LiquidLane and sGHO dust are left out.
    function test_usdAlphaFund() public {
        LeanFundReader.Leg[] memory vaults = _vaultLegs();
        LeanFundReader.Leg[] memory legs = new LeanFundReader.Leg[](vaults.length + 9);
        for (uint256 i; i < vaults.length; ++i) {
            legs[i] = vaults[i];
        }
        uint256 k = vaults.length;
        legs[k++] = _leg(CI_USDC_V3, USDC, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(A_USDC, USDC, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(D_USDC, USDC, LeanFundReader.Kind.Debt);
        legs[k++] = _leg(A_USDT, USDT, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(D_USDT, USDT, LeanFundReader.Kind.Debt);
        legs[k++] = _leg(USDC, USDC, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(USDT, USDT, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(USDS, USDS, LeanFundReader.Kind.Balance);
        legs[k++] = _leg(SUSDS, SUSDS, LeanFundReader.Kind.Balance);
        address[] memory att = new address[](1);
        att[0] = MERKL_ADAPTER;
        _compareFull("USD Alpha fund", USD_ALPHA_SAFE, USDC, legs, att, 1e14);
    }

    function test_xautFund() public {
        address[] memory v = new address[](3);
        v[0] = KPK_USDC_YIELD;
        v[1] = KPK_USDC_YIELD_RWA;
        v[2] = YO_ECO_VAULT;
        _carry("XAUt Yield", XAUT_SAFE, XAUT, A_XAUT, v);
    }

    function test_btcFund() public {
        address[] memory v = new address[](2);
        v[0] = KPK_USDC_YIELD;
        v[1] = KPK_USDC_YIELD_RWA;
        _carry("BTC Alpha", BTC_SAFE, WBTC, A_WBTC, v);
    }

    function test_cbbtcFund() public {
        address[] memory v = new address[](1);
        v[0] = YO_ECO_VAULT;
        _carry("cbBTC Carry", CBBTC_SAFE, CBBTC, A_CBBTC, v);
    }

    /// Per adapter (Aave, Morpho, Merkl) against the deployed adapter, then the whole fund against getAccountNav.
    function _carry(string memory name, address safe, address collateral, address aCollateral, address[] memory vaults)
        internal
    {
        LeanFundReader.Leg[] memory aave = new LeanFundReader.Leg[](2);
        aave[0] = _leg(aCollateral, collateral, LeanFundReader.Kind.Balance);
        aave[1] = _leg(D_USDC, USDC, LeanFundReader.Kind.Debt);
        LeanFundReader.Leg[] memory morpho = new LeanFundReader.Leg[](vaults.length);
        for (uint256 i; i < vaults.length; ++i) {
            morpho[i] = _leg(vaults[i], USDC, LeanFundReader.Kind.Vault);
        }
        address[] memory none = new address[](0);
        address[] memory att = new address[](1);
        att[0] = MERKL_ADAPTER;

        _compare(string.concat(name, " Aave"), safe, collateral, AAVE_ADAPTER, aave, none);
        _compare(string.concat(name, " Morpho"), safe, collateral, MORPHO_ADAPTER, morpho, none);
        _compare(string.concat(name, " Merkl"), safe, collateral, MERKL_ADAPTER, new LeanFundReader.Leg[](0), att);

        LeanFundReader.Leg[] memory all = new LeanFundReader.Leg[](aave.length + morpho.length + 2);
        uint256 k;
        for (uint256 i; i < aave.length; ++i) {
            all[k++] = aave[i];
        }
        for (uint256 i; i < morpho.length; ++i) {
            all[k++] = morpho[i];
        }
        all[k++] = _leg(collateral, collateral, LeanFundReader.Kind.Balance);
        all[k++] = _leg(USDC, USDC, LeanFundReader.Kind.Balance);
        _compareFull(string.concat(name, " fund"), safe, collateral, all, att, 1e13);
    }

    // ---- lean scan of the registry: every registered instance of the scanned families, not the fund's list ----

    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant MORPHO_BLUE_ADAPTER = 0x08e590BcFc753fC6383aFE327253558C962D3EB6;

    /// Aave V3 (both registered data providers: every reserve's aToken and variable-debt token), every Morpho/yo
    /// vault, every Compound III comet, every Morpho Blue market id, Merkl, plus the fund's wallet tokens.
    /// The other 38 registered adapters (staking tokens, Curve, Convex, Pendle-style, ...) are NOT scanned here.
    function _registryLegs(address[] memory wallet)
        internal
        view
        returns (LeanFundReader.Leg[] memory legs, bytes32[] memory blueIds, uint256 instances)
    {
        bytes32[] memory aaveDps = INavRegistryLike(NAV).getMetaInstances(AAVE_ADAPTER);
        bytes32[] memory vaults = INavRegistryLike(NAV).getMetaInstances(MORPHO_ADAPTER);
        bytes32[] memory comets = INavRegistryLike(NAV).getMetaInstances(COMPOUND_ADAPTER);
        blueIds = INavRegistryLike(NAV).getMetaInstances(MORPHO_BLUE_ADAPTER);

        legs = new LeanFundReader.Leg[](256);
        uint256 n;
        for (uint256 d; d < aaveDps.length; ++d) {
            IAaveDataProviderLike dp = IAaveDataProviderLike(address(uint160(uint256(aaveDps[d]))));
            IAaveDataProviderLike.TokenData[] memory reserves = dp.getAllReservesTokens();
            for (uint256 i; i < reserves.length; ++i) {
                (address aToken,, address debt) = dp.getReserveTokensAddresses(reserves[i].tokenAddress);
                legs[n++] = _leg(aToken, reserves[i].tokenAddress, LeanFundReader.Kind.Balance);
                legs[n++] = _leg(debt, reserves[i].tokenAddress, LeanFundReader.Kind.Debt);
            }
        }
        for (uint256 i; i < vaults.length; ++i) {
            address v = address(uint160(uint256(vaults[i])));
            legs[n++] = _leg(v, IVaultAssetLike(v).asset(), LeanFundReader.Kind.Vault);
        }
        for (uint256 i; i < comets.length; ++i) {
            address c = address(uint160(uint256(comets[i])));
            legs[n++] = _leg(c, ICometBaseLike(c).baseToken(), LeanFundReader.Kind.Balance);
        }
        for (uint256 i; i < wallet.length; ++i) {
            legs[n++] = _leg(wallet[i], wallet[i], LeanFundReader.Kind.Balance);
        }
        instances = n + blueIds.length;
        assembly {
            mstore(legs, n)
        }
    }

    function _scan(string memory name, address safe, address quote, address[] memory wallet, int256 fundListLean)
        internal
    {
        (LeanFundReader.Leg[] memory legs, bytes32[] memory blueIds, uint256 instances) = _registryLegs(wallet);
        address[] memory att = new address[](1);
        att[0] = MERKL_ADAPTER;
        uint256 g = gasleft();
        int256 scanned = reader.valueScan(safe, quote, legs, att, MORPHO_BLUE, blueIds);
        uint256 gScan = g - gasleft();
        console2.log(name, ": lean registry scan gas, instances checked", gScan, instances);
        console2.logInt(scanned);
        assertApproxEqRel(scanned, fundListLean, 1e12, "registry scan finds the same value as the fund list");
    }

    function test_usdAlphaScan() public {
        address[] memory w = new address[](4);
        w[0] = USDC;
        w[1] = USDT;
        w[2] = USDS;
        w[3] = SUSDS;
        _scan("USD Alpha", USD_ALPHA_SAFE, USDC, w, 3502115386900);
    }

    function test_ethAlphaScan() public {
        address[] memory w = new address[](1);
        w[0] = WETH;
        _scan("ETH Alpha", ETH_ALPHA_SAFE, WETH, w, 341394278902661185388);
    }

    function test_btcScan() public {
        address[] memory w = new address[](2);
        w[0] = WBTC;
        w[1] = USDC;
        _scan("BTC Alpha", BTC_SAFE, WBTC, w, 3180275536);
    }

    // ---- full lean scan: the whole registry ----

    address internal constant AAVE_CORE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address internal constant AAVE_PRIME_POOL = 0x4e033931ad43597d96D6bcc25c280717730B58B1;
    address internal constant SPARK_POOL = 0xC13e21B648A5Ee794902342038FF3aDAB66BE987;
    address internal constant WALLET_ADAPTER = 0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6;
    address internal constant SPARK_ADAPTER = 0x9ad8dDaAD5166f2f0Fe4e883aFe78902f8BF0CAE;
    address internal constant SYMBIOTIC_ADAPTER = 0x320699dE0693d71C28f5559a68635495AdA0826c;

    function _market(address pool) internal view returns (LeanFundReader.AaveMarket memory m) {
        address[] memory list = IAavePoolReservesLike(pool).getReservesList();
        m.pool = pool;
        m.aTokens = new address[](list.length);
        m.debtTokens = new address[](list.length);
        m.underlyings = new address[](list.length);
        IRegisteredAssetsLike.AssetInfo[] memory reg = IRegisteredAssetsLike(NAV).getRegisteredAssets();
        for (uint256 i; i < list.length; ++i) {
            (,,,,,,, uint16 id, address aToken,, address debt,,,,) = IAavePoolReservesLike(pool).getReserveData(list[i]);
            m.underlyings[id] = list[i];
            bool priced;
            for (uint256 j; j < reg.length && !priced; ++j) {
                priced = reg[j].asset == list[i];
            }
            // Unpriced reserves stay address(0) and are skipped by the reader; `underlyings` keeps them so the dust
            // test can still attack them.
            if (!priced) continue;
            m.aTokens[id] = aToken;
            m.debtTokens[id] = debt;
        }
    }

    /// Lean families: Aave Core, Aave Prime and Spark (bitmap-gated), every Morpho/yo vault, the Symbiotic vault,
    /// every comet, every wallet asset the Wallet adapter supports, every Morpho Blue market. The remaining
    /// adapters go through their own `getAdapterBalances`, unchanged: this measures an upper bound.
    function _fullScanInputs()
        internal
        view
        returns (
            LeanFundReader.AaveMarket[] memory markets,
            LeanFundReader.Leg[] memory legs,
            address[] memory rest,
            bytes32[] memory blueIds
        )
    {
        markets = new LeanFundReader.AaveMarket[](3);
        markets[0] = _market(AAVE_CORE_POOL);
        markets[1] = _market(AAVE_PRIME_POOL);
        markets[2] = _market(SPARK_POOL);

        bytes32[] memory vaults = INavRegistryLike(NAV).getMetaInstances(MORPHO_ADAPTER);
        bytes32[] memory sym = INavRegistryLike(NAV).getMetaInstances(SYMBIOTIC_ADAPTER);
        bytes32[] memory comets = INavRegistryLike(NAV).getMetaInstances(COMPOUND_ADAPTER);
        address[] memory wallet = ISupportedAssetsLike(WALLET_ADAPTER).underlyingAssetsSupported();
        blueIds = INavRegistryLike(NAV).getMetaInstances(MORPHO_BLUE_ADAPTER);

        legs = new LeanFundReader.Leg[](vaults.length + sym.length + comets.length + wallet.length);
        uint256 n;
        for (uint256 i; i < vaults.length; ++i) {
            address v = address(uint160(uint256(vaults[i])));
            legs[n++] = _leg(v, IVaultAssetLike(v).asset(), LeanFundReader.Kind.Vault);
        }
        for (uint256 i; i < sym.length; ++i) {
            address v = address(uint160(uint256(sym[i])));
            legs[n++] = _leg(v, IVaultAssetLike(v).asset(), LeanFundReader.Kind.Vault);
        }
        for (uint256 i; i < comets.length; ++i) {
            address c = address(uint160(uint256(comets[i])));
            legs[n++] = _leg(c, ICometBaseLike(c).baseToken(), LeanFundReader.Kind.Balance);
        }
        for (uint256 i; i < wallet.length; ++i) {
            legs[n++] = _leg(wallet[i], wallet[i], LeanFundReader.Kind.Balance);
        }

        address[] memory all = INavRegistryLike(NAV).getAllAdapters();
        rest = new address[](all.length);
        uint256 r;
        for (uint256 i; i < all.length; ++i) {
            address a = all[i];
            if (
                a == WALLET_ADAPTER || a == AAVE_ADAPTER || a == SPARK_ADAPTER || a == MORPHO_ADAPTER
                    || a == MORPHO_BLUE_ADAPTER || a == COMPOUND_ADAPTER || a == SYMBIOTIC_ADAPTER
            ) continue;
            rest[r++] = a;
        }
        assembly {
            mstore(rest, r)
        }
    }

    function _fullScan(string memory name, address safe, address quote) internal {
        (
            LeanFundReader.AaveMarket[] memory markets,
            LeanFundReader.Leg[] memory legs,
            address[] memory rest,
            bytes32[] memory blueIds
        ) = _fullScanInputs();

        uint256 g = gasleft();
        (bool ok, bytes memory ret) =
            NAV.staticcall{gas: 100_000_000}(abi.encodeWithSignature("getAccountNav(address,address)", safe, quote));
        uint256 gFull = g - gasleft();
        require(ok, "full NAV read reverted");
        int256 full;
        assembly {
            full := mload(add(ret, 64))
        }

        g = gasleft();
        int256 scanned = reader.fullScan(safe, quote, markets, legs, rest, MORPHO_BLUE, blueIds);
        uint256 gScan = g - gasleft();

        console2.log(name, ": full getAccountNav gas / full lean scan gas", gFull, gScan);
        console2.log("  remaining adapters read unchanged", rest.length);
        console2.logInt(full);
        console2.logInt(scanned);
        console2.log("  scan vs full, bps x100");
        console2.logInt((scanned - full) * 1e6 / full);
        assertApproxEqRel(scanned, full, 1e12, "full lean scan matches the full NAV");
    }

    function test_fullScanUsdAlpha() public {
        _fullScan("USD Alpha", USD_ALPHA_SAFE, USDC);
    }

    function test_fullScanEthAlpha() public {
        _fullScan("ETH Alpha", ETH_ALPHA_SAFE, WETH);
    }

    function test_fullScanXaut() public {
        _fullScan("XAUt Yield", XAUT_SAFE, XAUT);
    }

    function test_fullScanBtc() public {
        _fullScan("BTC Alpha", BTC_SAFE, WBTC);
    }

    function test_fullScanCbbtc() public {
        _fullScan("cbBTC Carry", CBBTC_SAFE, CBBTC);
    }

    // ---- scan cost model: fixed cost per family, and the worst case when every instance holds dust ----

    struct ScanParts {
        LeanFundReader.AaveMarket[] markets;
        LeanFundReader.Leg[] vaults; // Morpho/yo vaults
        LeanFundReader.Leg[] symbiotic;
        LeanFundReader.Leg[] comets;
        LeanFundReader.Leg[] wallet;
        address[] rest;
        bytes32[] blueIds;
    }

    function _parts() internal view returns (ScanParts memory p) {
        LeanFundReader.Leg[] memory legs;
        (p.markets, legs, p.rest, p.blueIds) = _fullScanInputs();
        uint256 nv = INavRegistryLike(NAV).getMetaInstances(MORPHO_ADAPTER).length;
        uint256 ns = INavRegistryLike(NAV).getMetaInstances(SYMBIOTIC_ADAPTER).length;
        uint256 nc = INavRegistryLike(NAV).getMetaInstances(COMPOUND_ADAPTER).length;
        p.vaults = _slice(legs, 0, nv);
        p.symbiotic = _slice(legs, nv, nv + ns);
        p.comets = _slice(legs, nv + ns, nv + ns + nc);
        p.wallet = _slice(legs, nv + ns + nc, legs.length);
    }

    function _slice(LeanFundReader.Leg[] memory a, uint256 from, uint256 to)
        internal
        pure
        returns (LeanFundReader.Leg[] memory out)
    {
        out = new LeanFundReader.Leg[](to - from);
        for (uint256 i; i < out.length; ++i) {
            out[i] = a[from + i];
        }
    }

    function _concat(ScanParts memory p) internal pure returns (LeanFundReader.Leg[] memory out) {
        out = new LeanFundReader.Leg[](p.vaults.length + p.symbiotic.length + p.comets.length + p.wallet.length);
        uint256 k;
        for (uint256 i; i < p.vaults.length; ++i) out[k++] = p.vaults[i];
        for (uint256 i; i < p.symbiotic.length; ++i) out[k++] = p.symbiotic[i];
        for (uint256 i; i < p.comets.length; ++i) out[k++] = p.comets[i];
        for (uint256 i; i < p.wallet.length; ++i) out[k++] = p.wallet[i];
    }

    /// One `fullScan` call, measured. A revert propagates: a scan that fails fails the test instead of logging a figure.
    function _scanGas(
        address account,
        LeanFundReader.AaveMarket[] memory markets,
        LeanFundReader.Leg[] memory legs,
        address[] memory rest,
        bytes32[] memory blueIds
    ) internal returns (uint256 gasUsed) {
        uint256 g = gasleft();
        reader.fullScan(account, USDC, markets, legs, rest, MORPHO_BLUE, blueIds);
        gasUsed = g - gasleft();
    }

    /// Fixed cost of the registry: an account that holds nothing, scanned in ONE call, then each family alone
    /// minus the empty-call baseline (call overhead plus the quote price read).
    function test_scanEmptyAccount() public {
        ScanParts memory p = _parts();
        address empty = address(uint160(uint256(keccak256("kpk lean scan: empty account"))));
        LeanFundReader.AaveMarket[] memory noM = new LeanFundReader.AaveMarket[](0);
        LeanFundReader.Leg[] memory noL = new LeanFundReader.Leg[](0);
        address[] memory noR = new address[](0);
        bytes32[] memory noB = new bytes32[](0);

        uint256 whole = _scanGas(empty, p.markets, _concat(p), p.rest, p.blueIds);
        uint256 base = _scanGas(empty, noM, noL, noR, noB);
        uint256 aave = _scanGas(empty, p.markets, noL, noR, noB);
        uint256 vaults = _scanGas(empty, noM, p.vaults, noR, noB);
        uint256 sym = _scanGas(empty, noM, p.symbiotic, noR, noB);
        uint256 comets = _scanGas(empty, noM, p.comets, noR, noB);
        uint256 wallet = _scanGas(empty, noM, p.wallet, noR, noB);
        uint256 blue = _scanGas(empty, noM, noL, noR, p.blueIds);
        uint256 rest = _scanGas(empty, noM, noL, p.rest, noB);

        uint256 reserves;
        for (uint256 i; i < p.markets.length; ++i) {
            reserves += p.markets[i].aTokens.length;
        }
        console2.log("empty account, whole registry in one call", whole);
        console2.log("  baseline (empty call)", base);
        console2.log("  Aave/Spark markets: gas above baseline, reserves", aave - base, reserves);
        console2.log("  Morpho/yo vaults: gas above baseline, count", vaults - base, p.vaults.length);
        console2.log("  Symbiotic: gas above baseline, count", sym - base, p.symbiotic.length);
        console2.log("  Compound comets: gas above baseline, count", comets - base, p.comets.length);
        console2.log("  wallet assets: gas above baseline, count", wallet - base, p.wallet.length);
        console2.log("  Morpho Blue markets: gas above baseline, count", blue - base, p.blueIds.length);
        console2.log("  unchanged adapters: gas above baseline, count", rest - base, p.rest.length);
    }

    // Dust seeding: anyone can send these to a fund's Safe. External so a failing seed is skipped, not fatal.

    function _dustAmount(address token) internal view returns (uint256) {
        uint8 d = IERC20Metadata(token).decimals();
        return d > 3 ? 10 ** (d - 3) : 1;
    }

    function seedAave(address pool, address asset, address to) external {
        uint256 amt = _dustAmount(asset);
        deal(asset, address(this), amt);
        _approve(asset, pool, amt);
        IAaveSupplyLike(pool).supply(asset, amt, to, 0);
    }

    function seedVault(address vault, address to) external {
        address asset = IVaultAssetLike(vault).asset();
        uint256 amt = _dustAmount(asset);
        deal(asset, address(this), amt);
        _approve(asset, vault, amt);
        IVaultDepositLike(vault).deposit(amt, to);
    }

    function seedComet(address comet, address to) external {
        address base = ICometBaseLike(comet).baseToken();
        uint256 amt = _dustAmount(base);
        deal(base, address(this), amt);
        _approve(base, comet, amt);
        ICometSupplyLike(comet).supplyTo(to, base, amt);
    }

    function seedToken(address token, address to) external {
        if (token == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE) {
            vm.deal(to, 1e15);
        } else {
            deal(token, to, _dustAmount(token));
        }
    }

    /// USDT-style tokens return nothing from `approve`; a low-level call accepts both.
    function _approve(address token, address spender, uint256 amt) internal {
        (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, amt));
        require(ok, "approve failed");
    }

    /// Worst case for the scan: dust in every Aave/Spark reserve, every vault, the Symbiotic vault, every comet
    /// and every registered asset (which also exercises the unchanged adapters that value staking tokens etc.).
    function test_scanDustEverywhere() public {
        ScanParts memory p = _parts();
        address victim = address(uint160(uint256(keccak256("kpk lean scan: dusted account"))));
        uint256 seeded;
        uint256 failed;
        for (uint256 m; m < p.markets.length; ++m) {
            for (uint256 i; i < p.markets[m].underlyings.length; ++i) {
                try this.seedAave(p.markets[m].pool, p.markets[m].underlyings[i], victim) {
                    ++seeded;
                } catch {
                    ++failed;
                }
            }
        }
        for (uint256 i; i < p.vaults.length; ++i) {
            try this.seedVault(p.vaults[i].token, victim) {
                ++seeded;
            } catch {
                ++failed;
            }
        }
        for (uint256 i; i < p.symbiotic.length; ++i) {
            try this.seedVault(p.symbiotic[i].token, victim) {
                ++seeded;
            } catch {
                ++failed;
            }
        }
        for (uint256 i; i < p.comets.length; ++i) {
            try this.seedComet(p.comets[i].token, victim) {
                ++seeded;
            } catch {
                ++failed;
            }
        }
        IRegisteredAssetsLike.AssetInfo[] memory reg = IRegisteredAssetsLike(NAV).getRegisteredAssets();
        for (uint256 i; i < reg.length; ++i) {
            try this.seedToken(reg[i].asset, victim) {
                ++seeded;
            } catch {
                ++failed;
            }
        }
        console2.log("dust seeded / seeding failed", seeded, failed);
        // Not every target accepts seeding: at FORK_BLOCK 60 of 172 seed calls revert (reasons not classified). The
        // figure below is the scan over the 112 seeded targets and is cited as such: a lower bound on a fully dusted
        // account, not the worst case.
        assertGt(seeded, 0, "some dust was seeded");

        uint256 gScan = _scanGas(victim, p.markets, _concat(p), p.rest, p.blueIds);
        console2.log("dusted account: full lean scan gas", gScan);

        uint256 g = gasleft();
        (bool navOk,) = NAV.staticcall{gas: 100_000_000}(
            abi.encodeWithSignature("getAccountNav(address,address)", victim, USDC)
        );
        uint256 gNav = g - gasleft();
        assertTrue(navOk, "today's getAccountNav succeeds on the dusted account");
        console2.log("dusted account: today's getAccountNav gas", gNav);
    }

    function borrowAs(address pool, address asset, uint256 amount, address who) external {
        vm.prank(who);
        IAaveBorrowLike(pool).borrow(asset, amount, 2, 0, who);
    }

    /// The trade-off of skipping unpriced reserves: a REAL (not dust) supply there is left out of the value
    /// without any signal. Only Roles keeping funds out of unpriced assets prevents that under-report.
    function test_unpricedSupplyIsSilentlySkipped() public {
        ScanParts memory p = _parts();
        address who = address(uint160(uint256(keccak256("kpk lean scan: unpriced supply"))));
        LeanFundReader.AaveMarket memory core = p.markets[0];
        address unpriced;
        for (uint256 i; i < core.aTokens.length && unpriced == address(0); ++i) {
            if (core.aTokens[i] != address(0)) continue;
            uint8 d = IERC20Metadata(core.underlyings[i]).decimals();
            uint256 amt = 1000 * 10 ** d;
            try this.dealAndSupply(core.pool, core.underlyings[i], amt, who) {
                unpriced = core.underlyings[i];
            } catch {}
        }
        require(unpriced != address(0), "no unpriced reserve accepted a supply");
        int256 v = reader.fullScan(who, USDC, p.markets, _concat(p), p.rest, MORPHO_BLUE, p.blueIds);
        console2.log("1000-unit supply in unpriced reserve, scan value (USDC units):");
        console2.logAddress(unpriced);
        console2.logInt(v);
        assertEq(v, 0, "the unpriced supply is not counted");
    }

    function dealAndSupply(address pool, address asset, uint256 amount, address to) external {
        deal(asset, address(this), amount);
        _approve(asset, pool, amount);
        IAaveSupplyLike(pool).supply(asset, amount, to, 0);
    }

    /// What the prototype scan gets for free: building its instance lists from the on-chain registry. A real
    /// settlement read must do this inside the transaction (or keep a cached copy), so it is part of the cost.
    function buildScanInputs() external view returns (uint256 instances) {
        (
            LeanFundReader.AaveMarket[] memory markets,
            LeanFundReader.Leg[] memory legs,
            address[] memory rest,
            bytes32[] memory blueIds
        ) = _fullScanInputs();
        for (uint256 i; i < markets.length; ++i) {
            instances += markets[i].aTokens.length;
        }
        instances += legs.length + rest.length + blueIds.length;
    }

    function test_registryResolutionCost() public {
        uint256 g = gasleft();
        uint256 n = this.buildScanInputs();
        console2.log("resolving the registry on-chain: gas, instances", g - gasleft(), n);
    }

    /// Measured, not extrapolated: one account gains real positions one family at a time (priced Aave/Spark
    /// reserves, then vaults, then comets), and the full registry scan is re-measured after every few. Gives
    /// the actual gas per held position on top of the registry's fixed cost.
    function test_scanCostCurve() public {
        ScanParts memory p = _parts();
        LeanFundReader.Leg[] memory legs = _concat(p);
        address who = address(uint160(uint256(keccak256("kpk lean scan: growing account"))));
        uint256 held;
        _curvePoint(p, legs, who, held, "start");
        for (uint256 m; m < p.markets.length; ++m) {
            for (uint256 i; i < p.markets[m].aTokens.length; ++i) {
                if (p.markets[m].aTokens[i] == address(0)) continue; // unpriced: not valued anyway
                try this.seedAave(p.markets[m].pool, p.markets[m].underlyings[i], who) {
                    ++held;
                    if (held % 10 == 0) _curvePoint(p, legs, who, held, "aave");
                } catch {}
            }
        }
        _curvePoint(p, legs, who, held, "aave done");
        for (uint256 i; i < p.vaults.length; ++i) {
            try this.seedVault(p.vaults[i].token, who) {
                ++held;
            } catch {}
        }
        _curvePoint(p, legs, who, held, "vaults done");
        for (uint256 i; i < p.comets.length; ++i) {
            try this.seedComet(p.comets[i].token, who) {
                ++held;
            } catch {}
        }
        _curvePoint(p, legs, who, held, "comets done");
    }

    function _curvePoint(
        ScanParts memory p,
        LeanFundReader.Leg[] memory legs,
        address who,
        uint256 held,
        string memory label
    ) internal {
        uint256 gasUsed = _scanGas(who, p.markets, legs, p.rest, p.blueIds);
        console2.log(label, held, gasUsed);
    }

    /// Debt in an unpriced reserve must fail the read: skipping it would count the collateral as pure credit.
    function test_unpricedDebtReverts() public {
        ScanParts memory p = _parts();
        address who = address(uint160(uint256(keccak256("kpk lean scan: unpriced debt"))));
        LeanFundReader.AaveMarket memory core = p.markets[0];
        this.dealAndSupply(core.pool, WETH, 100 ether, who);
        address borrowed;
        for (uint256 i; i < core.aTokens.length && borrowed == address(0); ++i) {
            if (core.aTokens[i] != address(0)) continue;
            uint8 d = IERC20Metadata(core.underlyings[i]).decimals();
            try this.borrowAs(core.pool, core.underlyings[i], 10 ** d, who) {
                borrowed = core.underlyings[i];
            } catch {}
        }
        require(borrowed != address(0), "no unpriced reserve allowed a borrow");
        console2.log("borrowed unpriced reserve:");
        console2.logAddress(borrowed);
        vm.expectRevert(bytes("unpriced Aave debt"));
        reader.fullScan(who, USDC, p.markets, _concat(p), p.rest, MORPHO_BLUE, p.blueIds);
    }

    function _vaultLegs() internal pure returns (LeanFundReader.Leg[] memory legs) {
        legs = new LeanFundReader.Leg[](5);
        legs[0] = _leg(KPK_USDC_PRIME, USDC, LeanFundReader.Kind.Vault);
        legs[1] = _leg(KPK_USDC_YIELD, USDC, LeanFundReader.Kind.Vault);
        legs[2] = _leg(KPK_USDC_YIELD_RWA, USDC, LeanFundReader.Kind.Vault);
        legs[3] = _leg(YO_ECO_VAULT, USDC, LeanFundReader.Kind.Vault);
        legs[4] = _leg(KPK_USDT_PRIME, USDT, LeanFundReader.Kind.Vault);
    }

    function _compare(
        string memory name,
        address safe,
        address quote,
        address adapter,
        LeanFundReader.Leg[] memory legs,
        address[] memory att
    ) internal {
        address[] memory only = new address[](1);
        only[0] = adapter;
        uint256 g = gasleft();
        (bool ok, bytes memory ret) = NAV.staticcall{gas: 100_000_000}(
            abi.encodeWithSignature("getAccountNavForAdapters(address,address,address[])", safe, quote, only)
        );
        uint256 gDeployed = g - gasleft();
        require(ok, "deployed read reverted");
        int256 deployed;
        assembly {
            deployed := mload(add(ret, 64))
        }

        g = gasleft();
        int256 lean = reader.value(safe, quote, legs, att);
        uint256 gLean = g - gasleft();

        console2.log(name, ": deployed adapter gas / lean gas", gDeployed, gLean);
        console2.logInt(deployed);
        console2.logInt(lean);
        // Pricing once per asset instead of per row rounds differently by a unit or two; on tiny positions (Merkl
        // dust) that is more than 0.01 bp, so accept either bound.
        if (lean > deployed ? lean - deployed > 2 : deployed - lean > 2) {
            assertApproxEqRel(lean, deployed, 1e12, "lean read matches the deployed adapter within 0.01 bp");
        }
    }

    function _compareFull(
        string memory name,
        address safe,
        address quote,
        LeanFundReader.Leg[] memory legs,
        address[] memory att,
        uint256 tolerance
    ) internal {
        uint256 g = gasleft();
        (bool ok, bytes memory ret) =
            NAV.staticcall{gas: 100_000_000}(abi.encodeWithSignature("getAccountNav(address,address)", safe, quote));
        uint256 gFull = g - gasleft();
        require(ok, "full NAV read reverted");
        int256 full;
        assembly {
            full := mload(add(ret, 64))
        }

        g = gasleft();
        int256 lean = reader.value(safe, quote, legs, att);
        uint256 gLean = g - gasleft();

        reader.declare(safe, legs, att);
        g = gasleft();
        int256 declared = reader.valueDeclared(safe, quote);
        uint256 gDeclared = g - gasleft();
        assertEq(declared, lean, "declared-from-storage read equals the calldata read");

        console2.log(name, ": full getAccountNav gas / lean gas", gFull, gLean);
        console2.log("  lean read with positions declared in storage", gDeclared, legs.length + att.length);
        console2.logInt(full);
        console2.logInt(lean);
        console2.log("  lean vs full, bps x100");
        console2.logInt((lean - full) * 1e6 / full);
        assertApproxEqRel(lean, full, tolerance, "lean fund read matches the full NAV (dust left out)");
    }
}
