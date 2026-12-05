// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {Cond} from "poc/fundconfig/PermissionMerge.sol";

interface IERC4626Min {
    function asset() external view returns (address);
}

interface IERC20BalanceMin {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice MetaMorpho (V1-era) factory: `isMetaMorpho` is the on-chain registry of vaults it created
///         (mainnet 0x1897A8997241C1cD4bD0698647e4EB7213535c24).
interface IMetaMorphoFactory {
    function isMetaMorpho(address vault) external view returns (bool);
}

/// @notice Morpho Vault V2 factory: `isVaultV2` is the on-chain registry of vaults it created
///         (mainnet 0xA1D94F746dEfa1928926b84fB2596c06926C0405).
interface IVaultV2Factory {
    function isVaultV2(address vault) external view returns (bool);
}

/// @notice Position module for Morpho ERC4626 vaults (`MorphoVaultsMetaBalanceAdapter`).
/// @dev Instance = vault address widened to bytes32. Asset = `vault.asset()`.
///      The vault must be claimed by one of the canonical Morpho factories (checked on-chain at
///      `validate`, and again by implication in `hasHolding` through the vault itself): any contract that
///      merely answers `asset()` is not declarable, so a curator cannot point a fund at a look-alike vault.
///      `MorphoVaultsMeta` spans two vault generations with two registries, hence two factory immutables;
///      either may be `address(0)` to disable that generation.
contract MorphoVaultModule is IPositionModule {
    error InvalidInstance(bytes32 instance);

    bytes32 public constant MODULE_ID = keccak256("morpho-vaults");

    bytes4 private constant SEL_APPROVE = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant SEL_DEPOSIT = bytes4(keccak256("deposit(uint256,address)"));
    bytes4 private constant SEL_REDEEM = bytes4(keccak256("redeem(uint256,address,address)"));
    bytes4 private constant SEL_WITHDRAW = bytes4(keccak256("withdraw(uint256,address,address)"));

    /// @notice Meta adapter that values this module's positions.
    address public immutable ADAPTER;

    /// @notice MetaMorpho factory that canonically claims first-generation vaults.
    address public immutable META_MORPHO_FACTORY;

    /// @notice Vault V2 factory that canonically claims second-generation vaults.
    address public immutable VAULT_V2_FACTORY;

    constructor(address adapter_, address metaMorphoFactory_, address vaultV2Factory_) {
        ADAPTER = adapter_;
        META_MORPHO_FACTORY = metaMorphoFactory_;
        VAULT_V2_FACTORY = vaultV2Factory_;
    }

    /// @inheritdoc IPositionModule
    function moduleId() external pure returns (bytes32) {
        return MODULE_ID;
    }

    /// @inheritdoc IPositionModule
    function validate(bytes32 instance) external view {
        _vault(instance);
    }

    /// @inheritdoc IPositionModule
    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address vault = _vault(instance);
        address asset = IERC4626Min(vault).asset();

        leaves = new PermissionLeaf[](4);
        leaves[0] = PermissionLeaf({
            target: asset,
            selector: SEL_APPROVE,
            conditions: Cond.t2(Cond.equalTo(vault), Cond.pass()),
            options: ExecutionOptions.None
        });
        leaves[1] = PermissionLeaf({
            target: vault,
            selector: SEL_DEPOSIT,
            conditions: Cond.t2(Cond.pass(), Cond.equalToAvatar()),
            options: ExecutionOptions.None
        });
        leaves[2] = PermissionLeaf({
            target: vault,
            selector: SEL_REDEEM,
            conditions: Cond.t3(Cond.pass(), Cond.equalToAvatar(), Cond.equalToAvatar()),
            options: ExecutionOptions.None
        });
        leaves[3] = PermissionLeaf({
            target: vault,
            selector: SEL_WITHDRAW,
            conditions: Cond.t3(Cond.pass(), Cond.equalToAvatar(), Cond.equalToAvatar()),
            options: ExecutionOptions.None
        });
    }

    /// @inheritdoc IPositionModule
    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting({
            adapter: ADAPTER, isMeta: true, coordinate: instance, assetFilter: address(0), legFilter: LegFilter.Both
        });
    }

    /// @inheritdoc IPositionModule
    /// @dev The vault's own ERC20 balance is the ground truth for the credit leg, and a failing read reverts
    ///      rather than reading as empty.
    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        return IERC20BalanceMin(_vault(instance)).balanceOf(account) != 0;
    }

    /// @inheritdoc IPositionModule
    function assets(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = IERC4626Min(_vault(instance)).asset();
    }

    /// @inheritdoc IPositionModule
    function receipts(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = _vault(instance);
    }
    function leanKind() external pure returns (uint8) {
        return 3;
    }

    /// @notice Same namespace as `ERC4626VaultModule`: the exposure is the vault share, whichever module reads it.
    function canonicalNamespace() external pure returns (bytes32) {
        return keccak256("erc4626-vault-shares");
    }

    /// @dev Decodes the instance, requires it to be a contract answering `asset()`, and requires one of the
    ///      canonical factories to claim it. Guarded staticcalls: a factory that reverts simply does not claim.
    function _vault(bytes32 instance) internal view returns (address vault) {
        if (uint256(instance) >> 160 != 0) revert InvalidInstance(instance);
        vault = address(uint160(uint256(instance)));
        if (!_claimed(vault)) revert InvalidInstance(instance);
        IERC4626Min(vault).asset();
    }

    function _claimed(address vault) internal view returns (bool) {
        if (META_MORPHO_FACTORY != address(0)) {
            (bool ok, bytes memory ret) =
                META_MORPHO_FACTORY.staticcall(abi.encodeWithSelector(IMetaMorphoFactory.isMetaMorpho.selector, vault));
            if (ok && ret.length >= 32 && abi.decode(ret, (bool))) return true;
        }
        if (VAULT_V2_FACTORY != address(0)) {
            (bool ok, bytes memory ret) =
                VAULT_V2_FACTORY.staticcall(abi.encodeWithSelector(IVaultV2Factory.isVaultV2.selector, vault));
            if (ok && ret.length >= 32 && abi.decode(ret, (bool))) return true;
        }
        return false;
    }
}
