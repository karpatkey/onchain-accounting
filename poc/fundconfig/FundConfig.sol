// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions, IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {PermissionMerge} from "poc/fundconfig/PermissionMerge.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";

interface IERC20Min {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Per-fund configuration from which Zodiac Roles v2 permissions and fund NAV are both derived.
/// @dev The fund's Safe (`AVATAR`) enables the Roles clone this contract deploys and owns it. The curator declares
///      positions by `(moduleId, instance)`; each declaration recomputes the Roles permission set for every
///      `(target, selector)` it touches, from the full set of declared positions. The manager is an EOA holding
///      `ROLE_KEY` and calls the Roles clone directly. FundConfig exposes no passthrough to the Safe.
contract FundConfig {
    error NotCurator();
    error UnknownPosition(bytes32 moduleId, bytes32 instance);
    error PositionExists(bytes32 moduleId, bytes32 instance);
    error PositionNotEmpty(bytes32 moduleId, bytes32 instance);
    error WalletAssetNotEmpty(bytes32 moduleId, bytes32 instance, address asset);
    error OptionsMismatch(address target, bytes4 selector);
    error ReceiptOverlap(address token);

    /// @notice A declared position: its registered module id and its coordinate. The module is resolved through
    ///         `REGISTRY`, which never replaces an id, so the lookup cannot drift from the declaration.
    struct Declared {
        bytes32 moduleId;
        bytes32 instance;
    }

    event PositionAdded(bytes32 indexed moduleId, bytes32 instance);
    event PositionRemoved(bytes32 indexed moduleId, bytes32 instance);
    event ManagerAssigned(address indexed manager);
    event ManagerRevoked(address indexed manager);

    /// @dev Native ETH pseudo-address used by the repo's NAV and adapters.
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @notice Module registry consulted when declaring positions.
    ModuleRegistry public immutable REGISTRY;

    /// @notice NAV calculator used to price adapter positions and wallet balances.
    INAVCalculator public immutable NAV_CALCULATOR;

    /// @notice Zodiac Roles v2 clone that this contract owns and that the Safe enables.
    IRolesV2 public immutable ROLES;

    /// @notice The fund Safe: Roles avatar, adapter `account`, and wallet balance holder.
    address public immutable AVATAR;

    /// @notice Address allowed to declare and remove positions.
    address public immutable CURATOR;

    /// @notice Roles v2 role key that managers are assigned to.
    bytes32 public immutable ROLE_KEY;

    Declared[] private _positions;

    /// @dev `keccak256(moduleId, instance)` -> index + 1 into `_positions` (0 = absent).
    mapping(bytes32 => uint256) private _indexPlusOne;

    /// @dev `keccak256(moduleId, instance)` -> the permission leaves installed at `addPosition`.
    ///      Removal merges and revokes from THIS set, not from a fresh `module.permissions(instance)`: the
    ///      modules derive leaves from live protocol state, and if that state drifts after the declaration
    ///      (a vault's reported asset, an Aave provider's pool), re-deriving at removal would rewrite the new
    ///      keys and leave the old Roles permissions active after the position is gone.
    mapping(bytes32 => PermissionLeaf[]) private _leaves;

    modifier onlyCurator() {
        if (msg.sender != CURATOR) revert NotCurator();
        _;
    }

    /// @param registry_ Module registry.
    /// @param nav_ NAV calculator.
    /// @param factory_ Zodiac ModuleProxyFactory.
    /// @param rolesMastercopy_ Zodiac Roles v2 mastercopy.
    /// @param avatar_ The fund Safe. Must `enableModule` the Roles clone after construction.
    /// @param curator_ Address allowed to declare positions.
    /// @param roleKey_ Roles v2 role key for managers.
    /// @param saltNonce_ CREATE2 salt nonce for the Roles clone.
    constructor(
        ModuleRegistry registry_,
        INAVCalculator nav_,
        IModuleProxyFactory factory_,
        address rolesMastercopy_,
        address avatar_,
        address curator_,
        bytes32 roleKey_,
        uint256 saltNonce_
    ) {
        REGISTRY = registry_;
        NAV_CALCULATOR = nav_;
        AVATAR = avatar_;
        CURATOR = curator_;
        ROLE_KEY = roleKey_;

        ROLES = IRolesV2(
            factory_.deployModule(
                rolesMastercopy_,
                abi.encodeCall(IRolesV2.setUp, (abi.encode(address(this), avatar_, avatar_))),
                saltNonce_
            )
        );
    }

    /// @notice Declares a position and grants its Roles permissions.
    /// @param moduleId Registered module id.
    /// @param instance Module-specific coordinate.
    function addPosition(bytes32 moduleId, bytes32 instance) external onlyCurator {
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        module.validate(instance);

        bytes32 id = keccak256(abi.encode(moduleId, instance));
        if (_indexPlusOne[id] != 0) revert PositionExists(moduleId, instance);
        _requireNoReceiptOverlap(module, instance);

        PermissionLeaf[] memory added = module.permissions(instance);
        PermissionLeaf[] memory declared = _allLeaves();

        _positions.push(Declared({moduleId: moduleId, instance: instance}));
        _indexPlusOne[id] = _positions.length;
        for (uint256 i; i < added.length; ++i) {
            _leaves[id].push(added[i]);
        }
        emit PositionAdded(moduleId, instance);

        for (uint256 i; i < added.length; ++i) {
            if (_firstOnTarget(added, i) && !_hasTarget(declared, added[i].target)) {
                ROLES.scopeTarget(ROLE_KEY, added[i].target);
            }
        }
        PermissionLeaf[] memory afterAdd = _concat(declared, added);
        for (uint256 i; i < added.length; ++i) {
            if (_firstOnKey(added, i)) _writeKey(added[i].target, added[i].selector, afterAdd);
        }
    }

    /// @notice Removes a declared position and revokes permissions it alone required.
    /// @dev Reverts while the position has any non-zero adapter balance, so a position with value cannot be dropped.
    /// @param moduleId Registered module id.
    /// @param instance Module-specific coordinate.
    function removePosition(bytes32 moduleId, bytes32 instance) external onlyCurator {
        bytes32 id = keccak256(abi.encode(moduleId, instance));
        uint256 idx = _indexPlusOne[id];
        if (idx == 0) revert UnknownPosition(moduleId, instance);

        IPositionModule module = REGISTRY.moduleOf(moduleId);
        // Strict emptiness, leg-specific, via the module's protocol-native read — NOT the accounting route.
        // The meta adapters catch an instance-read revert and return empty
        // (`src/balances/MetaBalanceAdapter._positionsForInstances`), and `AaveV3InstancesMetaBalanceAdapter`
        // deliberately returns empty when the market holds unreportable debt, so an empty adapter result is
        // not proof of emptiness; `hasHolding` reverts on any read it cannot complete. Unlike `_balances`
        // (fail-open valuation, matching production NAV semantics), a removal is a safety decision and must
        // fail closed.
        if (module.hasHolding(instance, AVATAR)) revert PositionNotEmpty(moduleId, instance);
        _requireWalletAssetsCleared(module, instance);

        PermissionLeaf[] memory removed = _leaves[id];

        uint256 last = _positions.length - 1;
        if (idx - 1 != last) {
            Declared memory moved = _positions[last];
            _positions[idx - 1] = moved;
            _indexPlusOne[keccak256(abi.encode(moved.moduleId, moved.instance))] = idx;
        }
        _positions.pop();
        delete _indexPlusOne[id];
        delete _leaves[id];
        emit PositionRemoved(moduleId, instance);

        PermissionLeaf[] memory remaining = _allLeaves();
        for (uint256 i; i < removed.length; ++i) {
            if (_firstOnKey(removed, i)) _writeKey(removed[i].target, removed[i].selector, remaining);
        }
        for (uint256 i; i < removed.length; ++i) {
            if (_firstOnTarget(removed, i) && !_hasTarget(remaining, removed[i].target)) {
                ROLES.revokeTarget(ROLE_KEY, removed[i].target);
            }
        }
    }

    /// @notice Grants (`member` true) or revokes (`member` false) `manager`'s fund role on the Roles clone.
    function assignManager(address manager, bool member) external onlyCurator {
        _setManager(manager, member);
        if (member) emit ManagerAssigned(manager);
        else emit ManagerRevoked(manager);
    }

    /// @notice Declared positions in storage order.
    function positions() external view returns (Declared[] memory out) {
        out = _positions;
    }

    /// @notice Every Roles permission leaf declared by the current positions, before merging.
    function permissionSet() external view returns (PermissionLeaf[] memory out) {
        out = _allLeaves();
    }

    /// @notice Fund NAV in `quoteAsset`: signed sum of declared positions plus the Safe's wallet balances of their assets.
    /// @dev Adapter positions are priced via `NAV_CALCULATOR.calculateValue` and signed by `isDebt`. Wallet balances are
    ///      counted for the deduplicated union of `assets()` across declared positions minus every declared position's
    ///      `receipts()` tokens (see `_walletTokens`). Tokens the Safe holds that are not declared by any position are
    ///      excluded. A listed-but-unpriced asset is skipped and flags `stale` — at a zero wallet balance too, and
    ///      even when it is a receipt excluded from the wallet sum, because unclaimed rewards in it are dropped by the
    ///      adapter before this read sees them: the NAV is incomplete rather than reverted.
    /// @return value Signed NAV in `quoteAsset` units.
    /// @return stale True if any price used is stale.
    function fundNav(address quoteAsset) external view returns (int256 value, bool stale) {
        (address[] memory tokens, bool[] memory isReceipt) = _walletTokens();
        for (uint256 t; t < tokens.length; ++t) {
            if (!_isRegistered(tokens[t])) {
                // A module can list a token nobody registered a feed for; pricing it reverts and would take the
                // whole NAV down for every reader. Skip its value and flag the NAV incomplete instead. The flag
                // fires before the balance check on purpose: unclaimed rewards the position holds in the token
                // never reach this loop (the adapter drops the leg of an unregistered asset), so a zero wallet
                // balance is not evidence that the position contributes nothing.
                stale = true;
                continue;
            }
            // Completeness is checked above for every declared asset, receipts included (a gauge can list a declared
            // vault's share as an unclaimed reward the share's own adapter never sees); only the wallet sum skips
            // receipts, whose held balance is already valued through their position.
            if (isReceipt[t]) continue;
            uint256 bal = tokens[t] == NATIVE_ETH ? AVATAR.balance : IERC20Min(tokens[t]).balanceOf(AVATAR);
            if (bal == 0) continue;
            (int256 v, bool s) = _price(tokens[t], bal, quoteAsset);
            value += v;
            stale = stale || s;
        }

        for (uint256 i; i < _positions.length; ++i) {
            INAVCalculator.PositionBalance[] memory balances = _balances(_moduleAt(i), _positions[i].instance);
            for (uint256 j; j < balances.length; ++j) {
                if (balances[j].amount == 0) continue;
                if (!_isRegistered(balances[j].balanceAsset.asset)) {
                    stale = true;
                    continue;
                }
                (int256 v, bool s) = _price(balances[j].balanceAsset.asset, balances[j].amount, quoteAsset);
                value += balances[j].isDebt ? -v : v;
                stale = stale || s;
            }
        }
    }

    /// @dev Setting a manager's membership on the Roles clone.
    function _setManager(address manager, bool member) internal {
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = ROLE_KEY;
        bool[] memory memberOf = new bool[](1);
        memberOf[0] = member;
        ROLES.assignRoles(manager, keys, memberOf);
    }

    /// @dev Recomputes the Roles permission for `(target, selector)` from `leaves`: every declared leaf after the change.
    ///      Unconditional leaf -> `allowFunction`; conditional leaves -> `scopeFunction` with their OR; none -> revoke.
    ///      All contributing leaves must share one `ExecutionOptions` value, so no option is granted by accident.
    function _writeKey(address target, bytes4 selector, PermissionLeaf[] memory leaves) internal {
        ConditionFlat[][] memory conditional = new ConditionFlat[][](leaves.length);
        uint256 conditionalCount;
        bool unconditional;
        bool hasOptions;
        ExecutionOptions opts;
        for (uint256 j; j < leaves.length; ++j) {
            PermissionLeaf memory leaf = leaves[j];
            if (leaf.target != target || leaf.selector != selector) continue;

            if (!hasOptions) {
                opts = leaf.options;
                hasOptions = true;
            } else if (leaf.options != opts) {
                revert OptionsMismatch(target, selector);
            }

            if (leaf.conditions.length == 0) {
                unconditional = true;
            } else {
                conditional[conditionalCount++] = leaf.conditions;
            }
        }

        if (!hasOptions) {
            ROLES.revokeFunction(ROLE_KEY, target, selector);
            return;
        }
        if (unconditional) {
            ROLES.allowFunction(ROLE_KEY, target, selector, opts);
            return;
        }

        ConditionFlat[][] memory trees = new ConditionFlat[][](conditionalCount);
        for (uint256 t; t < conditionalCount; ++t) {
            trees[t] = conditional[t];
        }
        ConditionFlat[] memory merged = conditionalCount == 1 ? trees[0] : PermissionMerge.orOf(trees);
        ROLES.scopeFunction(ROLE_KEY, target, selector, merged, opts);
    }

    /// @dev Module of the declared position at `i`, resolved through the write-once registry.
    function _moduleAt(uint256 i) internal view returns (IPositionModule) {
        return REGISTRY.moduleOf(_positions[i].moduleId);
    }

    /// @dev Every declared position's INSTALLED leaves, flattened in storage order. Read from the persisted
    ///      per-declaration set, not re-derived from the modules: the set that merges and unmerges must be the
    ///      set that was written, even if a module's current-state answer has drifted since the declaration.
    function _allLeaves() internal view returns (PermissionLeaf[] memory out) {
        PermissionLeaf[][] memory perPosition = new PermissionLeaf[][](_positions.length);
        uint256 total;
        for (uint256 i; i < _positions.length; ++i) {
            perPosition[i] = _leaves[keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance))];
            total += perPosition[i].length;
        }

        out = new PermissionLeaf[](total);
        uint256 k;
        for (uint256 i; i < perPosition.length; ++i) {
            for (uint256 j; j < perPosition[i].length; ++j) {
                out[k++] = perPosition[i][j];
            }
        }
    }

    function _concat(PermissionLeaf[] memory a, PermissionLeaf[] memory b)
        internal
        pure
        returns (PermissionLeaf[] memory out)
    {
        out = new PermissionLeaf[](a.length + b.length);
        uint256 k;
        for (uint256 i; i < a.length; ++i) {
            out[k++] = a[i];
        }
        for (uint256 i; i < b.length; ++i) {
            out[k++] = b[i];
        }
    }

    function _hasTarget(PermissionLeaf[] memory leaves, address target) internal pure returns (bool) {
        for (uint256 i; i < leaves.length; ++i) {
            if (leaves[i].target == target) return true;
        }
        return false;
    }

    /// @dev True if no earlier leaf in `leaves` shares `leaves[i]`'s `(target, selector)`.
    function _firstOnKey(PermissionLeaf[] memory leaves, uint256 i) internal pure returns (bool) {
        for (uint256 j; j < i; ++j) {
            if (leaves[j].target == leaves[i].target && leaves[j].selector == leaves[i].selector) return false;
        }
        return true;
    }

    /// @dev True if no earlier leaf in `leaves` shares `leaves[i]`'s target.
    function _firstOnTarget(PermissionLeaf[] memory leaves, uint256 i) internal pure returns (bool) {
        for (uint256 j; j < i; ++j) {
            if (leaves[j].target == leaves[i].target) return false;
        }
        return true;
    }

    /// @dev Adapter positions for one declared position, valued through its accounting route and reduced to
    ///      the legs the declaration owns. Two modules may share one route (Aave supply and borrow on the same
    ///      reserve resolve identically), so `fundNav` counts each leg only for the declaration that owns it.
    ///      This read stays at the adapter level — fail-open like production NAV — because `fundNav` is a
    ///      valuation read, not a safety decision; the removal guard's strict path is `hasHolding`.
    function _balances(IPositionModule module, bytes32 instance)
        internal
        view
        returns (INAVCalculator.PositionBalance[] memory)
    {
        Accounting memory a = module.accounting(instance);
        INAVCalculator.PositionBalance[] memory raw;
        if (a.isMeta) {
            bytes32[] memory instances = new bytes32[](1);
            instances[0] = a.coordinate;
            raw = IMetaBalanceAdapter(a.adapter).getAdapterPositionsForInstances(AVATAR, instances, a.assetFilter);
        } else {
            raw = IBalanceAdapter(a.adapter).getAdapterPositions(AVATAR, a.assetFilter);
        }
        if (a.legFilter == LegFilter.Both) return raw;

        uint256 n;
        for (uint256 i; i < raw.length; ++i) {
            bool debt = raw[i].isDebt;
            if (a.legFilter == LegFilter.CreditOnly ? debt : !debt) continue;
            ++n;
        }
        INAVCalculator.PositionBalance[] memory kept = new INAVCalculator.PositionBalance[](n);
        uint256 k;
        for (uint256 i; i < raw.length; ++i) {
            bool debt = raw[i].isDebt;
            if (a.legFilter == LegFilter.CreditOnly ? debt : !debt) continue;
            kept[k++] = raw[i];
        }
        return kept;
    }

    /// @dev Wallet coverage on removal: dropping the last declaration that lists an asset must not silently
    ///      drop the Safe's held balance of that asset from NAV (e.g. a swap's output token still held). Every
    ///      asset losing its last declaration here must have a zero Safe balance — native ETH included.
    function _requireWalletAssetsCleared(IPositionModule module, bytes32 instance) internal view {
        address[] memory removedAssets = module.assets(instance);
        if (removedAssets.length == 0) return;

        bytes32 removedModuleId = module.moduleId();
        uint256 cap;
        address[][] memory perRemaining = new address[][](_positions.length - 1);
        for (uint256 i; i < _positions.length; ++i) {
            if (_positions[i].moduleId == removedModuleId && _positions[i].instance == instance) continue;
            perRemaining[cap] = _moduleAt(i).assets(_positions[i].instance);
            ++cap;
        }

        for (uint256 r; r < removedAssets.length; ++r) {
            address token = removedAssets[r];
            bool stillDeclared;
            for (uint256 i; i < cap; ++i) {
                address[] memory assets = perRemaining[i];
                for (uint256 j; j < assets.length; ++j) {
                    if (assets[j] == token) {
                        stillDeclared = true;
                        break;
                    }
                }
                if (stillDeclared) break;
            }
            if (stillDeclared) continue;
            uint256 bal = token == NATIVE_ETH ? AVATAR.balance : IERC20Min(token).balanceOf(AVATAR);
            if (bal != 0) revert WalletAssetNotEmpty(module.moduleId(), instance, token);
        }
    }

    /// @dev Reverts if this position's assets and receipts cross with any declared position's. A receipt (vault
    ///      share, aToken, LP NFT) the Safe holds is a position leg; listing it as another declaration's wallet asset
    ///      would value the same balance twice in `fundNav`. Receipt against receipt is not checked, because distinct
    ///      positions can share a receipt contract (every Uniswap V3 LP position shares the position manager).
    function _requireNoReceiptOverlap(IPositionModule module, bytes32 instance) internal view {
        address[] memory newAssets = module.assets(instance);
        address[] memory newReceipts = module.receipts(instance);
        for (uint256 i; i < _positions.length; ++i) {
            IPositionModule other = _moduleAt(i);
            address[] memory otherAssets = other.assets(_positions[i].instance);
            address[] memory otherReceipts = other.receipts(_positions[i].instance);
            _requireDisjoint(newAssets, otherReceipts);
            _requireDisjoint(newReceipts, otherAssets);
        }
    }

    /// @dev Reverts with `ReceiptOverlap` on the first token present in both lists.
    function _requireDisjoint(address[] memory a, address[] memory b) internal pure {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) revert ReceiptOverlap(a[i]);
            }
        }
    }

    /// @dev Deduplicated union of `assets()` across declared positions, each flagged if it is any declared position's
    ///      `receipts()` token. The add-time overlap check only validated the sets as of each declaration; a module's
    ///      live `assets()` can drift onto another position's receipt afterwards (e.g. a Curve gauge whose
    ///      `reward_tokens` starts listing a vault share the fund holds). That receipt's held balance is already valued
    ///      through its own position's adapter, so `fundNav` skips flagged tokens in the wallet sum while still checking
    ///      their price registration.
    function _walletTokens() internal view returns (address[] memory tokens, bool[] memory isReceipt) {
        uint256 cap;
        address[][] memory perPosition = new address[][](_positions.length);
        for (uint256 i; i < _positions.length; ++i) {
            perPosition[i] = _moduleAt(i).assets(_positions[i].instance);
            cap += perPosition[i].length;
        }
        address[][] memory receiptLists = new address[][](_positions.length);
        for (uint256 i; i < _positions.length; ++i) {
            receiptLists[i] = _moduleAt(i).receipts(_positions[i].instance);
        }

        address[] memory buf = new address[](cap);
        uint256 n;
        for (uint256 i; i < perPosition.length; ++i) {
            for (uint256 j; j < perPosition[i].length; ++j) {
                address token = perPosition[i][j];
                bool seen;
                for (uint256 k; k < n; ++k) {
                    if (buf[k] == token) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) buf[n++] = token;
            }
        }

        tokens = new address[](n);
        isReceipt = new bool[](n);
        for (uint256 k; k < n; ++k) {
            tokens[k] = buf[k];
            isReceipt[k] = _isAnyReceipt(receiptLists, buf[k]);
        }
    }

    /// @dev True if `token` appears in any of the per-position receipt lists.
    function _isAnyReceipt(address[][] memory receiptLists, address token) internal pure returns (bool) {
        for (uint256 i; i < receiptLists.length; ++i) {
            for (uint256 j; j < receiptLists[i].length; ++j) {
                if (receiptLists[i][j] == token) return true;
            }
        }
        return false;
    }

    /// @dev Prices `amount` of `asset` in `quoteAsset`, surfacing staleness for BOTH sides.
    ///      `calculateValue` reports only the quote asset's stale flag and silently drops the priced asset's
    ///      own (`src/prices/PriceFeedLib.calculateValue`): with a fresh quote, a stale debt feed contributed
    ///      zero yet read as healthy. `latestPrice` runs the same feed selection, so its stale flag is exactly
    ///      the one `calculateValue` discards.
    function _price(address asset, uint256 amount, address quoteAsset) internal view returns (int256, bool) {
        address[] memory assets = new address[](1);
        assets[0] = asset;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        (int256 value, bool quoteStale) = NAV_CALCULATOR.calculateValue(assets, amounts, quoteAsset);
        (,, bool assetStale,) = IPrices(address(NAV_CALCULATOR)).latestPrice(asset);
        return (value, quoteStale || assetStale);
    }

    /// @dev True if the NAV prices `asset` at all: `calculateValue`/`latestPrice` revert on an unregistered
    ///      asset. The wallet route can legitimately hit one (a module's `assets()` has no registry of its
    ///      own); the adapter-leg route keeps the same guard rather than assume every adapter pre-filters.
    function _isRegistered(address asset) internal view returns (bool) {
        return IPrices(address(NAV_CALCULATOR)).getPriceFeedCount(asset) != 0;
    }
}
