// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {
    INonfungiblePositionManager,
    IUniswapV3Pool,
    UniswapV3PoolLib
} from "src/balances/MetaBalanceAdapters/uniswap/UniswapV3PoolLib.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";

/// @title UniswapV3 Position Vaults Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter for kpk's `UniswapV3PositionVault` shares (karpatkey/amm-vaults). A vault is an
///         ERC-20 share token over one Uniswap V3 pool: one main position NFT, at most one ranged-order NFT, and idle
///         balances of the pool's two tokens. The instance coordinate is the vault (proxy) address; the vault set is
///         governed on NAVCalculator. The NonfungiblePositionManager is the chain's, pinned in the constructor, and
///         its factory is read once there.
/// @dev **What is reported: what `redeem(balanceOf(account))` would pay now, at spot (ADR 0017).** Redeem collects
///      both NFTs' fees into the idle balance, withdraws `floor(liquidity × shares / supply)` of each NFT's
///      liquidity, and pays `floor(idle × shares / supply)` of each token. Per token, the account gets:
///        - `Supplied`: its slice of each NFT's principal, from that floored liquidity, plus its share of the idle
///          balance. Fees the vault already collected sit in the idle balance and cannot be told apart from
///          principal, so they are counted here.
///        - `Fees`: its share of what collecting both NFTs pays: each NFT's fees on the position manager (recorded
///          plus accrued since the last touch), capped by what its pool-level position holds once updated. The pool
///          rounds fees down once per update of the whole tick range and the position manager once per NFT, so with
///          other NFTs on the same range the pool can hold a few wei less than the NFT is owed, and `collect` pays
///          the smaller figure.
///      Every term rounds down, and `floor(idle) + floor(fees) <= floor(idle + fees)`, so per token the two legs come
///      to at most the payout `redeem` computes at the same price, and at most 1 wei under it. The vault charges no
///      management or performance fee.
///      pinned: test/balances/MetaBalanceAdapters/UniswapV3PositionVaultsMetaBalanceAdapter.t.sol::test_legsNeverExceedRedeemPayout
///      pinned: test/balances/MetaBalanceAdapters/fork/UniswapV3PositionVaultsMetaBalanceAdapter.fork.t.sol::test_fork_liveHolder_legsMatchTheRedeemPayout
///
///      **Legs are `isLocked` when the account is not an investor** (ADR 0016: locked = not withdrawable). The vault
///      refuses both `redeem` and transfers out for an account without INVESTOR, which is where a holder lands when
///      the admin revokes its role or closes an open vault. The value is still reported: a re-grant releases it.
///
///      **The vault is UUPS-upgradeable, so what it reports about Uniswap is checked against Uniswap.** Its pool must
///      be the factory's pool for its `(token0, token1, fee)`, and each NFT must be owned by the vault on the pinned
///      position manager and be in that pool. Its own answers are only checked for consistency: its position manager
///      must be the pinned one, the two NFT ids must differ, and the account's shares must not exceed the supply. A
///      failed check reverts the instance, which the base's per-instance isolation records as no legs. Prices,
///      ticks, liquidity, fees and idle balances therefore come from the canonical pool, position manager and
///      tokens. The vault still answers `balanceOf`, `totalSupply` and `positionManager`, so a vault upgraded to lie
///      can still report each account it is asked about as holding all of it, or collect elsewhere than it reports.
///
///      **This adapter re-derives `redeem`'s payout rather than asking the vault for it**, so an upgrade that changes
///      what `redeem` pays (an exit fee, a reserved balance, another slicing rule) is not detected and would be
///      over-reported. Re-check the adapter against the new implementation whenever a configured vault emits
///      `Upgraded`.
///
///      **Both pool tokens must be registered** or the instance reports nothing, as for Uniswap V3 pools: a share is
///      a claim on both, and a half-priced share would understate it. `assetFilter` only picks which legs are emitted.
///
///      Licensing: links the GPL-2.0-or-later Uniswap math through `UniswapV3PoolLib`, so this adapter is
///      GPL-2.0-or-later (docs/decisions/0008-uniswap-v3-math-libs-gpl-license.md).
contract UniswapV3PositionVaultsMetaBalanceAdapter is MetaBalanceAdapter {
    /// @notice The vault's pool is not the factory's pool for the tokens and fee it reports.
    error NonCanonicalPool(address vault, address pool);

    /// @notice An NFT the vault names is not owned by it on the pinned position manager, is in another pool, or is
    ///         named as both the position and the ranged order.
    error UnverifiedVaultPosition(address vault, uint256 tokenId);

    /// @notice The vault reports more shares for the account than its total supply.
    error SharesExceedSupply(address vault, uint256 shares, uint256 supply);

    /// @notice The vault keeps its NFTs on another position manager than the pinned one.
    error ForeignPositionManager(address vault, address positionManager);

    /// @notice The Uniswap V3 NonfungiblePositionManager every configured vault must hold its NFTs on.
    address public immutable POSITION_MANAGER;

    /// @notice The Uniswap V3 factory behind `POSITION_MANAGER`, which a vault's pool must belong to.
    address public immutable FACTORY;

    /// @dev One instance read: the vault, its verified pool, the spot price, and the account's share.
    struct VaultRead {
        address vault;
        address pool;
        address token0;
        address token1;
        uint24 fee;
        uint160 sqrtPriceX96;
        int24 tick;
        uint256 shares;
        uint256 supply;
    }

    /// @dev One vault NFT, as the vault's redeem draws on it.
    struct NftRead {
        // The account's slice of the NFT's principal.
        uint256 principal0;
        uint256 principal1;
        // The NFT's whole fee entitlement on the position manager.
        uint256 owed0;
        uint256 owed1;
        // The pool-level position the NFT sits in: Uniswap's key for (position manager, tickLower, tickUpper).
        bytes32 poolKey;
        // The NFT has liquidity, so its collect updates the pool position's fees before paying.
        bool updates;
        // What the pool position holds for collection before that update, and what the update adds.
        uint256 held0;
        uint256 held1;
        uint256 accruing0;
        uint256 accruing1;
    }

    /// @param positionManager_ The chain's Uniswap V3 NonfungiblePositionManager. Must be a contract.
    /// @param navCalculator_   The NAVCalculator contract for asset-registry access. Must be a contract.
    constructor(address positionManager_, address navCalculator_) MetaBalanceAdapter(navCalculator_) {
        AddressCheckLib.requireContract(positionManager_, "PositionManager");
        address factory = INonfungiblePositionManager(positionManager_).factory();
        AddressCheckLib.requireContract(factory, "Factory");
        POSITION_MANAGER = positionManager_;
        FACTORY = factory;
    }

    //
    // Identity hooks
    //

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.KPK;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.KPK_AMM_VAULTS;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.KPK_UNISWAP_V3_POSITION_VAULTS;
    }

    //
    // Meta hooks
    //

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `instance` is the vault. Up to four legs under `abi.encode(vault)`: `Supplied` and `Fees` in token0 and
    ///      token1, zeros dropped, all locked when the account is not an investor. The share balance is read first
    ///      because most accounts hold none.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        VaultRead memory r;
        r.vault = _toAddress(instance);
        r.shares = IUniswapV3PositionVault(r.vault).balanceOf(account);
        if (r.shares == 0) return positions;
        r.supply = IUniswapV3PositionVault(r.vault).totalSupply();
        // Load-bearing beyond the cap it states: it keeps every `liquidity × shares / supply` below at most the NFT's
        // liquidity, which is what makes the uint128 cast in {_nftClaim} exact.
        if (r.shares > r.supply) revert SharesExceedSupply(r.vault, r.shares, r.supply);

        (r.pool, r.token0, r.token1, r.fee) = _canonicalPool(r.vault);
        bool want0 = assetFilter == address(0) || assetFilter == r.token0;
        bool want1 = assetFilter == address(0) || assetFilter == r.token1;
        if (!want0 && !want1) return positions;
        (INAVCalculator.Asset memory asset0, bool registered0) = _getAssetInfo(r.token0);
        (INAVCalculator.Asset memory asset1, bool registered1) = _getAssetInfo(r.token1);
        if (!registered0 || !registered1) return positions;

        (r.sqrtPriceX96, r.tick,,,,,) = IUniswapV3Pool(r.pool).slot0();

        uint256 positionTokenId = IUniswapV3PositionVault(r.vault).activeTokenId();
        (uint256 orderTokenId,) = IUniswapV3PositionVault(r.vault).rangedOrderId();
        if (orderTokenId != 0 && orderTokenId == positionTokenId) {
            revert UnverifiedVaultPosition(r.vault, orderTokenId);
        }

        NftRead memory position = _nftClaim(r, positionTokenId);
        NftRead memory order = _nftClaim(r, orderTokenId);
        uint256 supplied0 = position.principal0 + order.principal0
            + Math.mulDiv(IERC20(r.token0).balanceOf(r.vault), r.shares, r.supply);
        uint256 supplied1 = position.principal1 + order.principal1
            + Math.mulDiv(IERC20(r.token1).balanceOf(r.vault), r.shares, r.supply);
        (uint256 collected0, uint256 collected1) = _collectedFees(position, order);
        uint256 fees0 = Math.mulDiv(collected0, r.shares, r.supply);
        uint256 fees1 = Math.mulDiv(collected1, r.shares, r.supply);

        bool locked = !IUniswapV3PositionVault(r.vault).isInvestor(account);
        bytes memory positionId = _instancePositionId(instance);
        INAVCalculator.PositionBalance[] memory legs = new INAVCalculator.PositionBalance[](4);
        uint256 count;
        if (want0 && supplied0 != 0) legs[count++] = _leg(asset0, supplied0, false, positionId, PositionKind.Supplied);
        if (want1 && supplied1 != 0) legs[count++] = _leg(asset1, supplied1, false, positionId, PositionKind.Supplied);
        if (want0 && fees0 != 0) legs[count++] = _leg(asset0, fees0, false, positionId, PositionKind.Fees);
        if (want1 && fees1 != 0) legs[count++] = _leg(asset1, fees1, false, positionId, PositionKind.Fees);

        positions = new INAVCalculator.PositionBalance[](count);
        for (uint256 i; i < count; ++i) {
            positions[i] = legs[i];
            positions[i].isLocked = locked;
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The verified pool's two tokens, so this agrees with what {_instancePositions} can emit.
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        (, address token0, address token1,) = _canonicalPool(_toAddress(instance));
        assets = new address[](2);
        assets[0] = token0;
        assets[1] = token1;
    }

    //
    // Display
    //

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `["Vault", <vault name>]`, e.g. `["Vault", "KPK WETH/USDG 0.01% Position Vault"]`; an unreadable name
    ///      collapses to `["Vault"]`.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        return _addressLabels(pid, "Vault", false);
    }

    //
    // Internal reads
    //

    /// @dev The vault's pool and its `(token0, token1, fee)`, read from the pool itself and accepted only when the
    ///      factory maps them back to the same pool. A contract imitating a pool's getters fails here, because the
    ///      factory returns the real pool for those tokens and fee.
    ///
    ///      The vault's own position manager is checked first. Redeem collects and burns on that one, while
    ///      {_nftClaim} checks ownership on the pinned one: if they differed, an NFT on the pinned manager sent to
    ///      the vault under the vault's token id would pass the ownership check and be valued, and redeem would
    ///      never pay it out.
    function _canonicalPool(address vault)
        private
        view
        returns (address pool, address token0, address token1, uint24 fee)
    {
        address positionManager = IUniswapV3PositionVault(vault).positionManager();
        if (positionManager != POSITION_MANAGER) revert ForeignPositionManager(vault, positionManager);
        pool = IUniswapV3PositionVault(vault).pool();
        token0 = IUniswapV3Pool(pool).token0();
        token1 = IUniswapV3Pool(pool).token1();
        fee = IUniswapV3Pool(pool).fee();
        if (IUniswapV3Factory(FACTORY).getPool(token0, token1, fee) != pool) revert NonCanonicalPool(vault, pool);
    }

    /// @dev One vault NFT as redeem draws on it, or all zeros for `tokenId == 0`: the account's slice of its
    ///      principal, floored as redeem floors it, and what collecting the WHOLE NFT's fees draws on. The caller
    ///      turns the latter into what the collect pays ({_collectedFees}) and takes the account's share of it, as
    ///      redeem does once it has collected.
    function _nftClaim(VaultRead memory r, uint256 tokenId) private view returns (NftRead memory n) {
        if (tokenId == 0) return n;
        if (INonfungiblePositionManager(POSITION_MANAGER).ownerOf(tokenId) != r.vault) {
            revert UnverifiedVaultPosition(r.vault, tokenId);
        }
        UniswapV3PoolLib.Position memory p = UniswapV3PoolLib.readPosition(POSITION_MANAGER, tokenId);
        if (p.token0 != r.token0 || p.token1 != r.token1 || p.fee != r.fee) {
            revert UnverifiedVaultPosition(r.vault, tokenId);
        }

        // Its first two returns, the whole NFT's principal, are not the holder's: the holder's liquidity is floored
        // BEFORE it is valued, below.
        (,, n.owed0, n.owed1) = UniswapV3PoolLib.positionAmounts(r.pool, p, r.sqrtPriceX96, r.tick);
        uint128 slice = uint128(Math.mulDiv(p.liquidity, r.shares, r.supply));
        if (slice != 0) {
            (n.principal0, n.principal1) = LiquidityAmounts.getAmountsForLiquidity(
                r.sqrtPriceX96,
                TickMath.getSqrtRatioAtTick(p.tickLower),
                TickMath.getSqrtRatioAtTick(p.tickUpper),
                slice
            );
        }

        n.updates = p.liquidity != 0;
        n.poolKey = keccak256(abi.encodePacked(POSITION_MANAGER, p.tickLower, p.tickUpper));
        (uint128 poolLiquidity, uint256 poolLast0, uint256 poolLast1, uint128 poolHeld0, uint128 poolHeld1) =
            IUniswapV3PoolPositions(r.pool).positions(n.poolKey);
        n.held0 = poolHeld0;
        n.held1 = poolHeld1;
        // What the pool position's update adds is its own fee growth since its last update, over its whole
        // liquidity: the NFT's arithmetic with the pool position's figures and nothing already recorded.
        p.liquidity = poolLiquidity;
        p.feeGrowthInside0LastX128 = poolLast0;
        p.feeGrowthInside1LastX128 = poolLast1;
        p.tokensOwed0 = 0;
        p.tokensOwed1 = 0;
        (,, n.accruing0, n.accruing1) = UniswapV3PoolLib.positionAmounts(r.pool, p, r.sqrtPriceX96, r.tick);
    }

    /// @dev What redeem's two fee collects pay, position NFT first, then the ranged order. Each pays
    ///      `min(the NFT's position-manager entitlement, what its pool position holds)`, the pool position having
    ///      been updated first when the NFT has liquidity. Two NFTs on one tick range draw on one pool position:
    ///      the second sees what the first left, and its update adds nothing once the first has updated.
    function _collectedFees(NftRead memory a, NftRead memory b)
        private
        pure
        returns (uint256 collected0, uint256 collected1)
    {
        uint256 available0 = a.held0 + (a.updates ? a.accruing0 : 0);
        uint256 available1 = a.held1 + (a.updates ? a.accruing1 : 0);
        collected0 = Math.min(a.owed0, available0);
        collected1 = Math.min(a.owed1, available1);
        if (b.poolKey == a.poolKey) {
            bool firstUpdate = b.updates && !a.updates;
            available0 = available0 - collected0 + (firstUpdate ? b.accruing0 : 0);
            available1 = available1 - collected1 + (firstUpdate ? b.accruing1 : 0);
        } else {
            available0 = b.held0 + (b.updates ? b.accruing0 : 0);
            available1 = b.held1 + (b.updates ? b.accruing1 : 0);
        }
        collected0 += Math.min(b.owed0, available0);
        collected1 += Math.min(b.owed1, available1);
    }
}

/// @notice The `UniswapV3PositionVault` reads this adapter makes (karpatkey/amm-vaults `IUniswapV3PositionVault`).
interface IUniswapV3PositionVault {
    function pool() external view returns (address);
    function activeTokenId() external view returns (uint256);
    function rangedOrderId() external view returns (uint256 tokenId, bool zeroForOne);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function isInvestor(address account) external view returns (bool);
    function positionManager() external view returns (address);
}

/// @notice A Uniswap V3 pool's per-owner position: what its fee updates and collects work on.
interface IUniswapV3PoolPositions {
    function positions(bytes32 key)
        external
        view
        returns (
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

/// @notice The Uniswap V3 factory's pool lookup.
interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}
