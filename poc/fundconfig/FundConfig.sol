// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions, IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, IModuleLeanRead, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {PermissionMerge} from "poc/fundconfig/PermissionMerge.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ICoordinatePositionModule is IPositionModule {
    function coordinateValue(bytes32 instance, address account) external view returns (uint256);
    function coordinateIsDead(bytes32 instance, address account) external view returns (bool);
    function validateCoordinate(bytes32 instance, address account) external view;
}
interface ICanonicalPositionModule {
    function canonicalNamespace() external view returns (bytes32);
}
interface INavBoundFeed {
    function NAV() external view returns (address);
}

interface IERC20Min {
    function balanceOf(address account) external view returns (uint256);
}
interface IERC4626Lean {
    function convertToAssets(uint256 shares) external view returns (uint256);
}

interface IERC20MetadataLean {
    function decimals() external view returns (uint8);
}
interface ICustomLeanFeed {
    function getLatestPrice() external view returns (uint256 price, bool stale);
}
interface INavSourcedLeanFeed {
    function BASE_ASSET() external view returns (address);
}

interface INavLeanPrices is IPrices {
    function checkL2SequencerUptime() external view returns (bool stale);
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
    error DuplicateReceipt(address token);
    error InvalidPositionShape(bytes32 moduleId);
    error NotSubmitter();
    error CoordinateCapExceeded();
    error CoordinateStillLive(bytes32 moduleId, bytes32 instance);
    error InvalidCoordinateModule(bytes32 moduleId);
    error CoordinateModuleNotOptedIn(bytes32 moduleId);
    error DeprecatedModule(bytes32 moduleId);
    error QuoteDecimalsMismatch(address asset, uint8 live, uint8 stored);
    error FundNotSettlementEligible();
    error UnsupportedLeanFeed(address asset);
    error DuplicateCanonicalPosition(bytes32 key);
    error WalletAssetNotDeclared(address asset);
    error QuoteNotDeclared(address asset);
    error ReplacementDropsLeg(address token);
    error WalletDeclarationRequired(address asset);

    uint256 public constant MAX_COORDINATES = 256;
    uint256 public constant OWNER_COORDINATE_RESERVE = 32;
    /// @notice Lean kind of runtime-coordinate modules (5 is a wallet-only declaration; 4, the attested kind, is refused).
    uint8 public constant COORDINATE_KIND = 6;

    /// @notice A declared position: its registered module id and its coordinate. The module is resolved through
    ///         `REGISTRY`, which never replaces an id, so the lookup cannot drift from the declaration.
    struct Declared {
        bytes32 moduleId;
        bytes32 instance;
    }

    event PositionAdded(bytes32 indexed moduleId, bytes32 instance);
    event PositionRemoved(bytes32 indexed moduleId, bytes32 instance);
    event PositionReplaced(bytes32 indexed oldModuleId, bytes32 oldInstance, bytes32 indexed newModuleId, bytes32 newInstance);
    event CoordinateSubmitterSet(address indexed submitter, bool authorized);

    event ManagerAssigned(address indexed manager);
    event ManagerRevoked(address indexed manager);
    event AssetFeedsSynced(address indexed asset);
    event AssetFeedsSet(address indexed asset, address indexed primaryFeed, uint32 divergenceToleranceBps, uint32 pegToleranceBps);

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

    mapping(address => bool) public coordinateSubmitter;
    mapping(bytes32 => bool) public coordinateModuleOptedIn;
    uint256 public coordinateCount;

    modifier onlyAvatar() {
        require(msg.sender == AVATAR, "not avatar");
        _;
    }

    modifier onlySubmitter() {
        if (!coordinateSubmitter[msg.sender]) revert NotSubmitter();
        _;
    }
    Declared[] private _positions;

    /// @dev `keccak256(moduleId, instance)` -> index + 1 into `_positions` (0 = absent).
    mapping(bytes32 => uint256) private _indexPlusOne;

    /// @dev `keccak256(moduleId, instance)` -> the permission leaves installed at `addPosition`.
    ///      Removal merges and revokes from THIS set, not from a fresh `module.permissions(instance)`: the
    ///      modules derive leaves from live protocol state, and if that state drifts after the declaration
    ///      (a vault's reported asset, an Aave provider's pool), re-deriving at removal would rewrite the new
    ///      keys and leave the old Roles permissions active after the position is gone.
    mapping(bytes32 => PermissionLeaf[]) private _leaves;
    struct LeanLeg {
        address token;
        uint32 assetIndex;
        uint8 kind;
    }

    address[] private _leanAssets;
    uint32[] private _leanWalletAssetIndices;
    mapping(address => uint256) private _leanAssetIndexPlusOne;
    mapping(address => uint256) private _leanUnderlyingCount;
    mapping(address => uint256) private _leanReceiptCount;
    mapping(address => uint256) private _leanWalletIndexPlusOne;
    mapping(bytes32 => bool) private _isCoordinate;
    mapping(bytes32 => PermissionLeaf[]) private _coordinateLeaves;
    bytes32[] private _coordinateModuleIds;
    mapping(bytes32 => bool) private _knownCoordinateModule;
    mapping(bytes32 => LeanLeg[]) private _lean;
    struct LeanFeedConfig {
        address feed;
        uint8 decimals;
        IPrices.PriceType priceType;
        uint256 heartbeat;
    }

    struct LeanAssetPriceConfig {
        LeanFeedConfig primary;
        uint32 divergenceToleranceBps;
        uint32 pegToleranceBps;
        /// A Custom primary that scales a protocol rate by `navBase`'s price read back out of the NAV registry
        /// (`INavSourcedPriceFeed.BASE_ASSET`, immutable on the feed); zero when the primary has no NAV dependency.
        address navBase;
    }

    mapping(address => LeanAssetPriceConfig) private _leanPriceConfigs;
    mapping(address => LeanFeedConfig[]) private _leanMonitorConfigs;

    error FeedConfigOutOfSync(address asset);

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
        if (REGISTRY.isDeprecated(moduleId)) revert DeprecatedModule(moduleId);
        _addPosition(moduleId, instance);
    }

    /// @notice Atomically records a coordinate produced by an action delegatecalled by the fund Safe.
    function recordCoordinate(bytes32 moduleId, bytes32 instance) external onlyAvatar {
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        if (module.leanKind() != COORDINATE_KIND) revert InvalidCoordinateModule(moduleId);
        if (!coordinateModuleOptedIn[moduleId]) revert CoordinateModuleNotOptedIn(moduleId);
        if (coordinateCount >= MAX_COORDINATES) revert CoordinateCapExceeded();
        _addPosition(moduleId, instance, false);
    }

    /// @notice Keeper admission for positions opened outside the FundConfig action path.
    function submitFor(bytes32 moduleId, bytes32 instance) external onlySubmitter {
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        if (module.leanKind() != COORDINATE_KIND) revert InvalidCoordinateModule(moduleId);
        if (!coordinateModuleOptedIn[moduleId]) revert CoordinateModuleNotOptedIn(moduleId);
        if (coordinateCount >= MAX_COORDINATES - OWNER_COORDINATE_RESERVE) revert CoordinateCapExceeded();
        address[] memory assets_ = module.assets(instance);
        if (assets_.length != 1 || !_hasAdoptedFeed(assets_[0])) revert FeedConfigOutOfSync(assets_[0]);
        _addPosition(moduleId, instance, true);
    }

    function setCoordinateSubmitter(address submitter, bool authorized) external onlyCurator {
        coordinateSubmitter[submitter] = authorized;
        emit CoordinateSubmitterSet(submitter, authorized);
    }

    function setCoordinateModule(bytes32 moduleId, bool optedIn) external onlyCurator {
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        if (module.leanKind() != COORDINATE_KIND) revert InvalidCoordinateModule(moduleId);
        if (coordinateModuleOptedIn[moduleId] == optedIn) return;
        if (optedIn) {
            address[] memory declaredAssets = module.assets(bytes32(0));
            if (declaredAssets.length != 1) revert InvalidPositionShape(moduleId);
            if (!_hasWalletDeclaration(declaredAssets[0])) revert WalletAssetNotDeclared(declaredAssets[0]);
            for (uint256 i; i < declaredAssets.length; ++i) {
                if (!_hasAdoptedFeed(declaredAssets[i])) _syncLeanPriceConfig(declaredAssets[i]);
                if (!_hasAdoptedFeed(declaredAssets[i])) revert FeedConfigOutOfSync(declaredAssets[i]);
            }
        }
        coordinateModuleOptedIn[moduleId] = optedIn;
        if (optedIn && !_knownCoordinateModule[moduleId]) {
            _knownCoordinateModule[moduleId] = true;
            _coordinateModuleIds.push(moduleId);
        }
        PermissionLeaf[] memory changed = module.permissions(bytes32(0));
        if (optedIn) {
            // Leaves kept by an opt-out while tickets were live are still installed; re-adding would duplicate them.
            if (_coordinateLeaves[moduleId].length != 0) return;
            PermissionLeaf[] memory beforeLeaves = _allLeaves();
            for (uint256 i; i < changed.length; ++i) _coordinateLeaves[moduleId].push(changed[i]);
            for (uint256 i; i < changed.length; ++i) {
                if (_firstOnTarget(changed, i) && !_hasTarget(beforeLeaves, changed[i].target)) ROLES.scopeTarget(ROLE_KEY, changed[i].target);
            }
            PermissionLeaf[] memory afterLeaves = _concat(beforeLeaves, changed);
            for (uint256 i; i < changed.length; ++i) if (_firstOnKey(changed, i)) _writeKey(changed[i].target, changed[i].selector, afterLeaves);
        } else if (!_hasLiveCoordinates(moduleId)) {
            _uninstallCoordinateLeaves(moduleId);
        }
    }

    /// @dev A claim turns a ticket into wallet balance of the module's asset; without a wallet-only (kind 5)
    ///      declaration for that asset, pruning the last ticket would fail wallet coverage and roll back the claim.
    function _hasWalletDeclaration(address asset) internal view returns (bool) {
        for (uint256 i; i < _positions.length; ++i) {
            bytes32 id = keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance));
            LeanLeg[] storage legs = _lean[id];
            if (legs.length == 1 && legs[0].kind == 5 && _leanAssets[legs[0].assetIndex] == asset) return true;
        }
        return false;
    }

    function _hasLiveCoordinates(bytes32 moduleId) internal view returns (bool) {
        for (uint256 i; i < _positions.length; ++i) if (_positions[i].moduleId == moduleId) return true;
        return false;
    }
    /// @dev Kind-5 removal must not strand a coordinate module's claim proceeds (see `_hasWalletDeclaration`).
    function _requireWalletNotNeededByCoordinates(address asset) internal view {
        for (uint256 i; i < _coordinateModuleIds.length; ++i) {
            bytes32 moduleId = _coordinateModuleIds[i];
            if (!coordinateModuleOptedIn[moduleId] && !_hasLiveCoordinates(moduleId)) continue;
            if (REGISTRY.moduleOf(moduleId).assets(bytes32(0))[0] == asset) revert WalletDeclarationRequired(asset);
        }
    }
    /// @notice Anyone may remove a coordinate only after its module proves it is dead.
    function removeDeadCoordinate(bytes32 moduleId, bytes32 instance) external {
        IPositionModule raw = REGISTRY.moduleOf(moduleId);
        if (raw.leanKind() != COORDINATE_KIND) revert InvalidCoordinateModule(moduleId);
        if (!ICoordinatePositionModule(address(raw)).coordinateIsDead(instance, AVATAR)) {
            revert CoordinateStillLive(moduleId, instance);
        }
        _requireWalletAssetsCleared(raw, instance);
        _removePosition(moduleId, instance, false);
    }

    function _hasAdoptedFeed(address asset) internal view returns (bool) {
        return _leanPriceConfigs[asset].primary.feed != address(0);
    }

    function _addPosition(bytes32 moduleId, bytes32 instance) internal {
        _addPosition(moduleId, instance, false);
    }

    function _addPosition(bytes32 moduleId, bytes32 instance, bool keeperAdmission) internal {
        if (REGISTRY.isDeprecated(moduleId)) revert DeprecatedModule(moduleId);
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        module.validate(instance);
        uint8 kind = module.leanKind();
        // Kind 4 (attested caches) is not settlement-grade: third parties can clear entries and every epoch change
        // makes them stale until a keeper re-attests (spec §3.1, §3.7).
        if (kind > 7 || kind == 4) revert InvalidPositionShape(moduleId);
        if (kind == COORDINATE_KIND) {
            if (!coordinateModuleOptedIn[moduleId]) revert CoordinateModuleNotOptedIn(moduleId);
            ICoordinatePositionModule(address(module)).validateCoordinate(instance, AVATAR);
        }
        if (kind == COORDINATE_KIND && coordinateCount >= MAX_COORDINATES) revert CoordinateCapExceeded();
        bytes32 id = keccak256(abi.encode(moduleId, instance));
        if (_indexPlusOne[id] != 0) revert PositionExists(moduleId, instance);
        address[] memory r = module.receipts(instance);
        address[] memory a = module.assets(instance);
        // Kind 0 is never lean-read: its receipts (an LP token, an NFT manager) need not map one-to-one onto assets.
        if (a.length == 0 || (kind != 0 && r.length != 0 && r.length != a.length)) revert InvalidPositionShape(moduleId);
        if ((kind == COORDINATE_KIND || kind == 7) && a.length != 1) revert InvalidPositionShape(moduleId);
        if (kind == 5 && r.length != 0) revert InvalidPositionShape(moduleId);
        if (kind >= 1 && kind <= 3) {
            if (r.length != a.length) revert InvalidPositionShape(moduleId);
            for (uint256 i; i < r.length; ++i) if (r[i] == address(0)) revert InvalidPositionShape(moduleId);
        }
        _requireNoReceiptOverlap(module, instance);
        // Kind 0 records no receipt legs (pools share one LP manager), so it cannot double-count a receipt.
        if (kind != 0) _requireNoDuplicateReceipts(a, r);
        bytes32 key = _canonicalPositionKey(module, instance, kind);
        for (uint256 i; i < _positions.length; ++i) {
            IPositionModule other = _moduleAt(i);
            if (key == _canonicalPositionKey(other, _positions[i].instance, other.leanKind())) {
                revert DuplicateCanonicalPosition(key);
            }
        }
        if (kind == COORDINATE_KIND) {
            for (uint256 i; i < a.length; ++i) if (!_hasAdoptedFeed(a[i])) revert FeedConfigOutOfSync(a[i]);
        }
        if (keeperAdmission && kind == COORDINATE_KIND && !_hasAdoptedFeed(a[0])) revert FeedConfigOutOfSync(a[0]);
        for (uint256 i; i < a.length; ++i) {
            address receipt = (kind == 0 || r.length == 0) ? address(0) : r[i];
            uint32 assetIndex = _recordLeanAssets(a[i], receipt, kind != 0);
            _lean[id].push(LeanLeg(receipt == address(0) ? a[i] : receipt, assetIndex, kind));
        }
        if (kind == COORDINATE_KIND) {
            ++coordinateCount;
            _isCoordinate[id] = true;
        }
        PermissionLeaf[] memory added = kind == COORDINATE_KIND ? new PermissionLeaf[](0) : module.permissions(instance);
        if (added.length == 0) {
            _positions.push(Declared({moduleId: moduleId, instance: instance}));
            _indexPlusOne[id] = _positions.length;
            emit PositionAdded(moduleId, instance);
            return;
        }
        PermissionLeaf[] memory declared = _allLeaves();
        _positions.push(Declared({moduleId: moduleId, instance: instance}));
        _indexPlusOne[id] = _positions.length;
        for (uint256 i; i < added.length; ++i) _leaves[id].push(added[i]);
        emit PositionAdded(moduleId, instance);
        for (uint256 i; i < added.length; ++i) {
            if (_firstOnTarget(added, i) && !_hasTarget(declared, added[i].target)) ROLES.scopeTarget(ROLE_KEY, added[i].target);
        }
        PermissionLeaf[] memory afterAdd = _concat(declared, added);
        for (uint256 i; i < added.length; ++i) if (_firstOnKey(added, i)) _writeKey(added[i].target, added[i].selector, afterAdd);
    }

    /// @dev Identity of the economic exposure, independent of module version: a module may publish a protocol
    ///      namespace (collection, market) so v1 and v2 of the same protocol map to the same key.
    function _canonicalPositionKey(IPositionModule module, bytes32 instance, uint8 kind) internal view returns (bytes32) {
        bytes32 namespace = module.moduleId();
        try ICanonicalPositionModule(address(module)).canonicalNamespace() returns (bytes32 canonical) {
            if (canonical != bytes32(0)) namespace = canonical;
        } catch {}
        return keccak256(abi.encode(kind == COORDINATE_KIND ? "coordinate" : "position", namespace, instance));
    }

    /// @notice Removes a declared position and revokes permissions it alone required.
    /// @dev Reverts while the position has any non-zero adapter balance, so a position with value cannot be dropped.
    /// @param moduleId Registered module id.
    /// @param instance Module-specific coordinate.
    function removePosition(bytes32 moduleId, bytes32 instance) external onlyCurator {
        LeanLeg[] storage legs = _lean[keccak256(abi.encode(moduleId, instance))];
        if (legs.length == 1 && legs[0].kind == 5) {
            address asset = _leanAssets[legs[0].assetIndex];
            uint256 walletDeclarations;
            for (uint256 i; i < _positions.length; ++i) {
                LeanLeg[] storage other = _lean[keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance))];
                if (other.length == 1 && other[0].kind == 5 && _leanAssets[other[0].assetIndex] == asset) ++walletDeclarations;
            }
            if (walletDeclarations == 1) _requireWalletNotNeededByCoordinates(asset);
        }
        _removePosition(moduleId, instance, true);
    }

    /// @notice Replaces a position without an emptiness check, for a fixed-code bug response.
    function replacePosition(bytes32 oldModuleId, bytes32 oldInstance, bytes32 newModuleId, bytes32 newInstance)
        external
        onlyCurator
    {
        if (REGISTRY.isDeprecated(newModuleId)) revert DeprecatedModule(newModuleId);
        IPositionModule oldModule = REGISTRY.moduleOf(oldModuleId);
        IPositionModule newModule = REGISTRY.moduleOf(newModuleId);
        bytes32 oldKey = _canonicalPositionKey(oldModule, oldInstance, oldModule.leanKind());
        bytes32 newKey = _canonicalPositionKey(newModule, newInstance, newModule.leanKind());
        if (oldKey != newKey) revert DuplicateCanonicalPosition(newKey);
        _requireLegsCovered(keccak256(abi.encode(oldModuleId, oldInstance)), newModule, newInstance);
        _requireWalletAssetsClearedExcept(oldModuleId, oldInstance, newModuleId, newInstance);
        _removePosition(oldModuleId, oldInstance, false);
        _addPosition(newModuleId, newInstance);
        emit PositionReplaced(oldModuleId, oldInstance, newModuleId, newInstance);
    }

    /// @dev Replacement skips the emptiness check, so the new declaration must read every leg the old one read: same
    ///      token, same underlying, same kind. A v2 with fewer legs or another kind would otherwise drop a live leg.
    function _requireLegsCovered(bytes32 oldId, IPositionModule newModule, bytes32 newInstance) internal view {
        LeanLeg[] storage oldLegs = _lean[oldId];
        uint8 newKind = newModule.leanKind();
        address[] memory r = newModule.receipts(newInstance);
        address[] memory a = newModule.assets(newInstance);
        for (uint256 i; i < oldLegs.length; ++i) {
            LeanLeg memory leg = oldLegs[i];
            address underlying = _leanAssets[leg.assetIndex];
            bool covered;
            for (uint256 j; j < a.length && !covered; ++j) {
                if (a[j] != underlying) continue;
                // Kind-0 legs are never lean-read: a kind-0 position may move to a lean reader of another kind, but
                // every asset it held must still be read (an LP's pool-side assets are invisible to wallet coverage).
                if (leg.kind == 0) covered = true;
                else covered = newKind == leg.kind && ((newKind == 0 || r.length == 0) ? a[j] : r[j]) == leg.token;
            }
            if (!covered) revert ReplacementDropsLeg(leg.token);
        }
    }

    function _removePosition(bytes32 moduleId, bytes32 instance, bool checkHolding) internal {
        bytes32 id = keccak256(abi.encode(moduleId, instance));
        uint256 idx = _indexPlusOne[id];
        if (idx == 0) revert UnknownPosition(moduleId, instance);
        IPositionModule module = REGISTRY.moduleOf(moduleId);
        if (checkHolding && module.hasHolding(instance, AVATAR)) revert PositionNotEmpty(moduleId, instance);
        if (checkHolding) _requireWalletAssetsCleared(module, instance);

        PermissionLeaf[] memory removed = _leaves[id];
        uint256 last = _positions.length - 1;
        if (idx - 1 != last) {
            Declared memory moved = _positions[last];
            _positions[idx - 1] = moved;
            _indexPlusOne[keccak256(abi.encode(moved.moduleId, moved.instance))] = idx;
        }
        _positions.pop();
        LeanLeg[] storage legs = _lean[id];
        address[] memory freedAssets = new address[](legs.length);
        for (uint256 i; i < legs.length; ++i) {
            LeanLeg memory leg = legs[i];
            address underlying = _leanAssets[leg.assetIndex];
            freedAssets[i] = underlying;
            --_leanUnderlyingCount[underlying];
            if (leg.token != underlying) --_leanReceiptCount[leg.token];
            _refreshLeanWalletAsset(underlying, leg.assetIndex);
        }
        for (uint256 i; i < freedAssets.length; ++i) {
            address underlying = freedAssets[i];
            uint256 indexPlusOne = _leanAssetIndexPlusOne[underlying];
            if (_leanUnderlyingCount[underlying] == 0 && indexPlusOne != 0) {
                _compactLeanAsset(underlying, uint32(indexPlusOne - 1));
            }
        }
        bool wasCoordinate = _isCoordinate[id];
        if (wasCoordinate) --coordinateCount;
        delete _indexPlusOne[id];
        delete _isCoordinate[id];
        delete _leaves[id];
        delete _lean[id];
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
        // An opted-out module kept its leaves only so live tickets stayed claimable; the last one is gone.
        if (wasCoordinate && !coordinateModuleOptedIn[moduleId] && !_hasLiveCoordinates(moduleId)) {
            _uninstallCoordinateLeaves(moduleId);
        }
    }

    function _uninstallCoordinateLeaves(bytes32 moduleId) internal {
        PermissionLeaf[] memory changed = _coordinateLeaves[moduleId];
        delete _coordinateLeaves[moduleId];
        PermissionLeaf[] memory remaining = _allLeaves();
        for (uint256 i; i < changed.length; ++i) if (_firstOnKey(changed, i)) _writeKey(changed[i].target, changed[i].selector, remaining);
        for (uint256 i; i < changed.length; ++i) {
            if (_firstOnTarget(changed, i) && !_hasTarget(remaining, changed[i].target)) ROLES.revokeTarget(ROLE_KEY, changed[i].target);
        }
    }

    function _compactLeanAsset(address asset, uint32 removedIndex) internal {
        uint32 lastIndex = uint32(_leanAssets.length - 1);
        if (removedIndex != lastIndex) {
            address movedAsset = _leanAssets[lastIndex];
            _leanAssets[removedIndex] = movedAsset;
            _leanAssetIndexPlusOne[movedAsset] = uint256(removedIndex) + 1;
            for (uint256 i; i < _positions.length; ++i) {
                bytes32 id = keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance));
                LeanLeg[] storage legs = _lean[id];
                for (uint256 j; j < legs.length; ++j) {
                    if (legs[j].assetIndex == lastIndex) legs[j].assetIndex = removedIndex;
                }
            }
            for (uint256 i; i < _leanWalletAssetIndices.length; ++i) {
                if (_leanWalletAssetIndices[i] == lastIndex) _leanWalletAssetIndices[i] = removedIndex;
            }
        }
        _leanAssets.pop();
        delete _leanAssetIndexPlusOne[asset];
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


    /// @notice Returns this contract's price/stale/irregular read for parity checks against NAV.
    function leanPriceData(address asset)
        external
        view
        returns (int256 price, uint8 decimals_, bool stale, bool irregular)
    {
        return _leanPriceData(asset);
    }

    /// @notice Strict low-cost NAV using protocol receipt balances and cached asset prices.
    function fundNavLean(address quoteAsset, uint8 quoteDecimals) external view returns (int256 value) {
        uint256 assetCount = _leanAssets.length;
        uint256 quoteIndexPlusOne = _leanAssetIndexPlusOne[quoteAsset];
        if (quoteIndexPlusOne == 0) revert QuoteNotDeclared(quoteAsset);
        uint256 quoteIndex = quoteIndexPlusOne - 1;
        if (quoteAsset == NATIVE_ETH) {
            if (quoteDecimals != 18) revert QuoteDecimalsMismatch(quoteAsset, 18, quoteDecimals);
        } else {
            uint8 liveDecimals = IERC20MetadataLean(quoteAsset).decimals();
            if (liveDecimals != quoteDecimals) revert QuoteDecimalsMismatch(quoteAsset, liveDecimals, quoteDecimals);
        }
        bool[] memory needed = new bool[](assetCount);
        uint256[][] memory positionAmounts = new uint256[][](_positions.length);
        uint256[] memory walletAmounts = new uint256[](_leanWalletAssetIndices.length);

        for (uint256 i; i < _positions.length; ++i) {
            bytes32 id = keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance));
            LeanLeg[] storage legs = _lean[id];
            if (legs.length == 0 || legs[0].kind == 0) revert FundNotSettlementEligible();
            positionAmounts[i] = new uint256[](legs.length);
            IPositionModule module = _moduleAt(i);
            for (uint256 j; j < legs.length; ++j) {
                LeanLeg memory leg = legs[j];
                uint8 kind = leg.kind;
                uint256 amount;
                if (kind == 5) {
                    // Wallet-only: the asset's Safe balance is read once in the wallet pass below.
                } else if (kind == COORDINATE_KIND) {
                    amount = ICoordinatePositionModule(address(module)).coordinateValue(_positions[i].instance, AVATAR);
                } else if (kind == 7) {
                    amount = IModuleLeanRead(address(module)).leanAmount(_positions[i].instance, AVATAR);
                } else if (kind >= 1 && kind <= 3) {
                    amount = IERC20Min(leg.token).balanceOf(AVATAR);
                    // An empty vault is not asked to convert: its conversion may revert while it holds nothing of ours.
                    if (kind == 3 && amount != 0) amount = IERC4626Lean(leg.token).convertToAssets(amount);
                } else {
                    revert("unsupported lean position");
                }
                positionAmounts[i][j] = amount;
                if (amount != 0) needed[leg.assetIndex] = true;
            }
        }

        for (uint256 i; i < _leanWalletAssetIndices.length; ++i) {
            uint32 assetIndex = _leanWalletAssetIndices[i];
            address asset = _leanAssets[assetIndex];
            uint256 amount = asset == NATIVE_ETH ? AVATAR.balance : IERC20Min(asset).balanceOf(AVATAR);
            walletAmounts[i] = amount;
            if (amount != 0) needed[assetIndex] = true;
        }
        needed[quoteIndex] = true;

        uint256[] memory prices = new uint256[](assetCount);
        uint8[] memory decimals_ = new uint8[](assetCount);
        for (uint256 i; i < assetCount; ++i) {
            if (needed[i]) (prices[i], decimals_[i]) = _readLeanPrice(_leanAssets[i]);
        }
        decimals_[quoteIndex] = quoteDecimals;

        int256 usd;
        for (uint256 i; i < _positions.length; ++i) {
            bytes32 id = keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance));
            LeanLeg[] storage legs = _lean[id];
            for (uint256 j; j < legs.length; ++j) {
                uint256 amount = positionAmounts[i][j];
                if (amount == 0) continue;
                LeanLeg memory leg = legs[j];
                uint256 v = amount * prices[leg.assetIndex] / (10 ** decimals_[leg.assetIndex]);
                usd += leg.kind == 2 ? -int256(v) : int256(v);
            }
        }

        for (uint256 i; i < _leanWalletAssetIndices.length; ++i) {
            uint256 amount = walletAmounts[i];
            if (amount == 0) continue;
            uint256 assetIndex = _leanWalletAssetIndices[i];
            usd += int256(amount * prices[assetIndex] / (10 ** decimals_[assetIndex]));
        }
        return usd * int256(10 ** decimals_[quoteIndex]) / int256(prices[quoteIndex]);
    }

    function _recordLeanAssets(address underlying, address receipt, bool adoptFeed) internal returns (uint32 assetIndex) {
        uint256 indexPlusOne = _leanAssetIndexPlusOne[underlying];
        if (indexPlusOne == 0) {
            assetIndex = uint32(_leanAssets.length);
            _leanAssets.push(underlying);
            _leanAssetIndexPlusOne[underlying] = uint256(assetIndex) + 1;
        } else {
            assetIndex = uint32(indexPlusOne - 1);
        }
        // Not only on first insertion: a kind-0 declaration may have listed the asset without adopting a feed.
        if (adoptFeed && !_hasAdoptedFeed(underlying)) _syncLeanPriceConfig(underlying);
        ++_leanUnderlyingCount[underlying];
        if (receipt != address(0)) ++_leanReceiptCount[receipt];
        _refreshLeanWalletAsset(underlying, assetIndex);
    }

    function _refreshLeanWalletAsset(address asset, uint32 assetIndex) internal {
        bool shouldBeListed = asset != address(0) && _leanUnderlyingCount[asset] != 0 && _leanReceiptCount[asset] == 0;
        uint256 indexPlusOne = _leanWalletIndexPlusOne[asset];
        if (shouldBeListed && indexPlusOne == 0) {
            _leanWalletAssetIndices.push(assetIndex);
            _leanWalletIndexPlusOne[asset] = _leanWalletAssetIndices.length;
        } else if (!shouldBeListed && indexPlusOne != 0) {
            uint256 index = indexPlusOne - 1;
            uint256 last = _leanWalletAssetIndices.length - 1;
            if (index != last) {
                uint32 moved = _leanWalletAssetIndices[last];
                _leanWalletAssetIndices[index] = moved;
                _leanWalletIndexPlusOne[_leanAssets[moved]] = index + 1;
            }
            _leanWalletAssetIndices.pop();
            delete _leanWalletIndexPlusOne[asset];
        }
    }

    function _readLeanPrice(address asset) internal view returns (uint256 price, uint8 decimals_) {
        (int256 rawPrice, uint8 feedDecimals, bool stale, bool irregular) = _leanPriceData(asset);
        require(!stale && !irregular && rawPrice > 0, "unusable price");
        price = uint256(rawPrice) * 10 ** (18 - feedDecimals);
        decimals_ = asset == NATIVE_ETH ? 18 : IERC20MetadataLean(asset).decimals();
    }

    /// @dev Every feed is read at the address, type, decimals and heartbeat adopted into this contract; the registry's
    ///      current feed set is never consulted. A NAV-sourced Custom primary prices `rate x registry base price`; the
    ///      read divides that registry base price back out and multiplies by this contract's own adopted base price,
    ///      so the registry can make such an asset unreadable (stale, reverting) but cannot move its price.
    function _leanPriceData(address asset)
        internal
        view
        returns (int256 price, uint8 decimals_, bool stale, bool irregular)
    {
        LeanAssetPriceConfig storage cached = _leanPriceConfigs[asset];
        require(cached.primary.feed != address(0), "feed config not adopted");
        decimals_ = 8;
        (uint256 primary8, bool healthy) = _readStoredFeed(cached.primary);
        // Sequencer status is operational, not mandate configuration; it is deliberately read live from NAV.
        stale = !healthy || INavLeanPrices(address(NAV_CALCULATOR)).checkL2SequencerUptime();
        if (stale) return (0, decimals_, true, false);
        if (cached.navBase != address(0)) {
            (uint256 own8, uint256 registry8) = _navBasePrices(cached.navBase);
            if (own8 == 0 || registry8 == 0) return (0, decimals_, true, false);
            primary8 = Math.mulDiv(primary8, own8, registry8);
        }
        price = int256(primary8);

        if (cached.pegToleranceBps != 0) {
            uint256 diff = primary8 > 1e8 ? primary8 - 1e8 : 1e8 - primary8;
            irregular = Math.mulDiv(diff, 10_000, 1e8) > cached.pegToleranceBps;
        }
        uint256 healthyMonitors;
        for (uint256 i; i < _leanMonitorConfigs[asset].length; ++i) {
            (uint256 monitor8, bool monitorHealthy) = _readStoredFeed(_leanMonitorConfigs[asset][i]);
            if (!monitorHealthy) continue;
            ++healthyMonitors;
            uint256 diff = primary8 > monitor8 ? primary8 - monitor8 : monitor8 - primary8;
            if (
                cached.divergenceToleranceBps != 0
                    && Math.mulDiv(diff, 10_000, primary8) > cached.divergenceToleranceBps
            ) irregular = true;
        }
        if (_leanMonitorConfigs[asset].length != 0) require(healthyMonitors != 0, "no healthy monitor");
    }

    /// @dev Mirrors the registry's per-type read (`PriceFeedLib.selectFeed`): Custom feeds report their own staleness
    ///      and may have no push timestamp (rate-only, accepted as fresh); API3 dAPIs answer in 18 decimals and are
    ///      scaled to 8 before the adopted decimals apply.
    function _readStoredFeed(LeanFeedConfig storage cfg) internal view returns (uint256 price8, bool healthy) {
        uint256 raw;
        uint256 updatedAt;
        if (cfg.priceType == IPrices.PriceType.Custom) {
            try ICustomLeanFeed(cfg.feed).getLatestPrice() returns (uint256 p, bool s) {
                if (s || p == 0) return (0, false);
                raw = p;
            } catch {
                return (0, false);
            }
            try AggregatorV3Interface(cfg.feed).latestRoundData() returns (uint80, int256, uint256, uint256 u, uint80) {
                updatedAt = u;
            } catch {}
            if (updatedAt == 0) return (_scaleTo8(raw, cfg.decimals), true);
        } else {
            try AggregatorV3Interface(cfg.feed).latestRoundData() returns (uint80, int256 a, uint256, uint256 u, uint80) {
                if (a <= 0) return (0, false);
                raw = uint256(a);
                updatedAt = u;
            } catch {
                return (0, false);
            }
            if (cfg.priceType == IPrices.PriceType.API3) {
                raw /= 1e10;
                if (raw == 0) return (0, false);
            }
        }
        uint256 effectiveTime = updatedAt > block.timestamp ? block.timestamp : updatedAt;
        if (block.timestamp - effectiveTime >= cfg.heartbeat) return (0, false);
        return (_scaleTo8(raw, cfg.decimals), true);
    }

    /// @dev `registry8` is the base price the Custom feed just used (`NavBaseUsdLib.baseUsd` reads the same call and
    ///      floors to 8 decimals the same way); `own8` is this contract's adopted price for the base. Either is zero
    ///      when unusable. The base must itself be priced without a NAV dependency, or the rescale would be circular.
    function _navBasePrices(address base) internal view returns (uint256 own8, uint256 registry8) {
        LeanAssetPriceConfig storage baseConfig = _leanPriceConfigs[base];
        if (baseConfig.primary.feed == address(0) || baseConfig.navBase != address(0)) revert UnsupportedLeanFeed(base);
        (int256 own, , bool ownStale, bool ownIrregular) = _leanPriceData(base);
        if (!ownStale && !ownIrregular) own8 = uint256(own);
        INAVCalculator.PriceFeedData memory pd = NAV_CALCULATOR.getPriceDataNoDivergence(base);
        if ((pd.stale && !pd.sequencerDown) || pd.price <= 0) return (own8, 0);
        registry8 = _scaleTo8(uint256(pd.price), pd.decimals);
    }

    function _scaleTo8(uint256 price, uint8 decimals_) internal pure returns (uint256) {
        if (decimals_ > 8) return price / (10 ** (decimals_ - 8));
        if (decimals_ < 8) return price * (10 ** (8 - decimals_));
        return price;
    }

    function syncFeedsFromNav(address asset) external onlyCurator {
        _syncLeanPriceConfig(asset);
        emit AssetFeedsSynced(asset);
    }

    function setAssetFeeds(
        address asset,
        IPrices.PriceFeedConfig calldata primary,
        IPrices.PriceFeedConfig[] calldata monitors,
        uint32 divergenceToleranceBps,
        uint32 pegToleranceBps
    ) external onlyCurator {
        IPrices.PriceFeedConfig[] memory registered = INavLeanPrices(address(NAV_CALCULATOR)).getPriceFeeds(asset);
        IPrices.PriceFeedConfig[] memory registeredMonitors =
            INavLeanPrices(address(NAV_CALCULATOR)).getMonitorFeeds(asset);
        require(_registeredConfig(registered, primary), "unregistered primary");
        IPrices.AssetPricing memory livePricing =
            INavLeanPrices(address(NAV_CALCULATOR)).getAssetPricing(asset);
        require(monitors.length != 0, "monitors required");
        require(divergenceToleranceBps != 0 && divergenceToleranceBps <= livePricing.divergenceToleranceBps, "invalid divergence tolerance");
        require(
            livePricing.pegToleranceBps == 0
                ? pegToleranceBps == 0
                : pegToleranceBps != 0 && pegToleranceBps <= livePricing.pegToleranceBps,
            "invalid peg tolerance"
        );
        for (uint256 i; i < monitors.length; ++i) {
            require(
                _registeredConfig(registered, monitors[i]) || _registeredConfig(registeredMonitors, monitors[i]),
                "unregistered monitor"
            );
            require(monitors[i].priceFeed != primary.priceFeed, "primary is monitor");
            for (uint256 j; j < i; ++j) {
                require(monitors[i].priceFeed != monitors[j].priceFeed, "duplicate monitor");
            }
        }
        _validateFeedSet(primary, monitors, divergenceToleranceBps);
        _storeLeanPriceConfig(asset, primary, monitors, divergenceToleranceBps, pegToleranceBps);
        emit AssetFeedsSet(asset, primary.priceFeed, divergenceToleranceBps, pegToleranceBps);
    }

    function _registeredConfig(IPrices.PriceFeedConfig[] memory configs, IPrices.PriceFeedConfig calldata candidate)
        internal
        pure
        returns (bool)
    {
        for (uint256 i; i < configs.length; ++i) {
            IPrices.PriceFeedConfig memory config = configs[i];
            if (
                config.priceFeed == candidate.priceFeed && config.decimals == candidate.decimals
                    && config.priceType == candidate.priceType && config.chainlinkHeartbeat == candidate.chainlinkHeartbeat
            ) return true;
        }
        return false;
    }

    function feedDrift(address asset) external view returns (bool differs) {
        INavLeanPrices nav = INavLeanPrices(address(NAV_CALCULATOR));
        IPrices.PriceFeedConfig[] memory feeds = nav.getPriceFeeds(asset);
        if (feeds.length == 0) return true;
        LeanAssetPriceConfig storage cached = _leanPriceConfigs[asset];
        if (
            feeds[0].priceFeed != cached.primary.feed || feeds[0].decimals != cached.primary.decimals
                || feeds[0].priceType != cached.primary.priceType
                || feeds[0].chainlinkHeartbeat != cached.primary.heartbeat
        ) return true;
        IPrices.AssetPricing memory pricing = nav.getAssetPricing(asset);
        if (
            pricing.divergenceToleranceBps != cached.divergenceToleranceBps
                || pricing.pegToleranceBps != cached.pegToleranceBps
        ) return true;
        IPrices.PriceFeedConfig[] memory monitors = nav.getMonitorFeeds(asset);
        if (monitors.length != _leanMonitorConfigs[asset].length) return true;
        for (uint256 i; i < monitors.length; ++i) {
            IPrices.PriceFeedConfig memory live = monitors[i];
            LeanFeedConfig storage old = _leanMonitorConfigs[asset][i];
            if (
                live.priceFeed != old.feed || live.decimals != old.decimals || live.priceType != old.priceType
                    || live.chainlinkHeartbeat != old.heartbeat
            ) return true;
        }
    }

    function _syncLeanPriceConfig(address asset) internal {
        INavLeanPrices nav = INavLeanPrices(address(NAV_CALCULATOR));
        IPrices.PriceFeedConfig[] memory feeds = nav.getPriceFeeds(asset);
        IPrices.PriceFeedConfig[] memory monitors = nav.getMonitorFeeds(asset);
        require(feeds.length != 0, "no registered primary");
        IPrices.AssetPricing memory pricing = nav.getAssetPricing(asset);
        IPrices.PriceFeedConfig memory primary = feeds[0];
        _validateFeedSet(primary, monitors, pricing.divergenceToleranceBps);
        _storeLeanPriceConfig(asset, primary, monitors, pricing.divergenceToleranceBps, pricing.pegToleranceBps);
    }

    function _validateFeedSet(
        IPrices.PriceFeedConfig memory primary,
        IPrices.PriceFeedConfig[] memory monitors,
        uint32 divergenceToleranceBps
    ) internal pure {
        require(primary.priceFeed != address(0) && primary.chainlinkHeartbeat != 0, "invalid primary");
        require(monitors.length != 0 && divergenceToleranceBps != 0, "invalid monitors");
        for (uint256 i; i < monitors.length; ++i) {
            require(monitors[i].priceFeed != address(0) && monitors[i].chainlinkHeartbeat != 0, "invalid monitor");
            require(monitors[i].priceFeed != primary.priceFeed, "primary is monitor");
            for (uint256 j; j < i; ++j) require(monitors[i].priceFeed != monitors[j].priceFeed, "duplicate monitor");
        }
    }

    function _storeLeanPriceConfig(
        address asset,
        IPrices.PriceFeedConfig memory primary,
        IPrices.PriceFeedConfig[] memory monitors,
        uint32 divergenceToleranceBps,
        uint32 pegToleranceBps
    ) internal {
        delete _leanMonitorConfigs[asset];
        LeanAssetPriceConfig storage cached = _leanPriceConfigs[asset];
        cached.primary = LeanFeedConfig(primary.priceFeed, primary.decimals, primary.priceType, primary.chainlinkHeartbeat);
        cached.divergenceToleranceBps = divergenceToleranceBps;
        cached.pegToleranceBps = pegToleranceBps;
        cached.navBase = address(0);
        if (primary.priceType == IPrices.PriceType.Custom) {
            // Registry admission requires every Custom feed to answer BASE_ASSET; a feed that cannot is refused here too.
            address base = INavSourcedLeanFeed(primary.priceFeed).BASE_ASSET();
            if (base != address(0)) {
                // The rescale divides out this contract's NAV calculator's base price; a feed bound to another NAV
                // would have used a different one.
                if (INavBoundFeed(primary.priceFeed).NAV() != address(NAV_CALCULATOR)) revert UnsupportedLeanFeed(asset);
                cached.navBase = base;
                if (!_hasAdoptedFeed(base)) _syncLeanPriceConfig(base);
            }
        }
        for (uint256 i; i < monitors.length; ++i) {
            IPrices.PriceFeedConfig memory monitor = monitors[i];
            _leanMonitorConfigs[asset].push(
                LeanFeedConfig(monitor.priceFeed, monitor.decimals, monitor.priceType, monitor.chainlinkHeartbeat)
            );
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
        PermissionLeaf[][] memory perPosition = new PermissionLeaf[][](_positions.length + _coordinateModuleIds.length);
        uint256 total;
        uint256 n;
        for (uint256 i; i < _positions.length; ++i) {
            perPosition[n] = _leaves[keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance))];
            total += perPosition[n++].length;
        }
        for (uint256 i; i < _coordinateModuleIds.length; ++i) {
            bytes32 moduleId = _coordinateModuleIds[i];
            if (!coordinateModuleOptedIn[moduleId] && !_hasLiveCoordinates(moduleId)) continue;
            perPosition[n] = _coordinateLeaves[moduleId];
            total += perPosition[n++].length;
        }
        out = new PermissionLeaf[](total);
        uint256 k;
        for (uint256 i; i < n; ++i) {
            for (uint256 j; j < perPosition[i].length; ++j) out[k++] = perPosition[i][j];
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
        if (a.legFilter == LegFilter.WalletOnly) return new INAVCalculator.PositionBalance[](0);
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
    function _cachedAssets(bytes32 moduleId, bytes32 instance) internal view returns (address[] memory assets_) {
        LeanLeg[] storage legs = _lean[keccak256(abi.encode(moduleId, instance))];
        assets_ = new address[](legs.length);
        for (uint256 i; i < legs.length; ++i) assets_[i] = _leanAssets[legs[i].assetIndex];
    }

    function _requireWalletAssetsCleared(IPositionModule module, bytes32 instance) internal view {
        _requireWalletAssetsClearedExcept(module.moduleId(), instance, bytes32(0), bytes32(0));
    }

    function _requireWalletAssetsClearedExcept(
        bytes32 removedModuleId, bytes32 removedInstance, bytes32 replacementModuleId, bytes32 replacementInstance
    ) internal view {
        address[] memory removedAssets = _cachedAssets(removedModuleId, removedInstance);
        for (uint256 r; r < removedAssets.length; ++r) {
            address token = removedAssets[r];
            bool stillDeclared;
            for (uint256 i; i < _positions.length && !stillDeclared; ++i) {
                if (_positions[i].moduleId == removedModuleId && _positions[i].instance == removedInstance) continue;
                address[] memory assets_ = _cachedAssets(_positions[i].moduleId, _positions[i].instance);
                for (uint256 j; j < assets_.length; ++j) if (assets_[j] == token) stillDeclared = true;
            }
            if (replacementModuleId != bytes32(0)) {
                address[] memory replacements = REGISTRY.moduleOf(replacementModuleId).assets(replacementInstance);
                for (uint256 j; j < replacements.length; ++j) if (replacements[j] == token) stillDeclared = true;
            }
            if (!stillDeclared) {
                uint256 bal = token == NATIVE_ETH ? AVATAR.balance : IERC20Min(token).balanceOf(AVATAR);
                if (bal != 0) revert WalletAssetNotEmpty(removedModuleId, removedInstance, token);
            }
        }
    }

    /// @dev Reverts if this position's assets and receipts cross with any declared position's. A receipt (vault
    ///      share, aToken, LP NFT) the Safe holds is a position leg; listing it as another declaration's wallet asset
    ///      would value the same balance twice in `fundNav`. Receipt against receipt is not checked, because distinct
    ///      positions can share a receipt contract (every Uniswap V3 LP position shares the position manager).
    function _requireNoReceiptOverlap(IPositionModule module, bytes32 instance) internal view {
        address[] memory newAssets = module.assets(instance);
        address[] memory newReceipts = module.receipts(instance);
        // The native sentinel cannot be an ERC-20 or NFT receipt, so this common coordinate leg needs no cross-scan.
        if (newReceipts.length == 0 && newAssets.length == 1 && newAssets[0] == NATIVE_ETH) return;
        for (uint256 i; i < _positions.length; ++i) {
            IPositionModule other = _moduleAt(i);
            address[] memory otherAssets = other.assets(_positions[i].instance);
            address[] memory otherReceipts = other.receipts(_positions[i].instance);
            _requireDisjoint(newAssets, otherReceipts);
            _requireDisjoint(newReceipts, otherAssets);
        }
    }

    /// @dev Compares the new (receipt, asset) legs with each other and with the receipt legs already recorded, from
    ///      the cached legs, so a module whose receipt and asset lists are not aligned (kind 0) cannot mis-pair them.
    function _requireNoDuplicateReceipts(address[] memory newAssets, address[] memory newReceipts) internal view {
        for (uint256 j; j < newReceipts.length; ++j) {
            for (uint256 k; k < j; ++k) {
                if (newReceipts[j] == newReceipts[k] && newAssets[j] == newAssets[k]) revert DuplicateReceipt(newReceipts[j]);
            }
        }
        for (uint256 i; i < _positions.length; ++i) {
            LeanLeg[] storage legs = _lean[keccak256(abi.encode(_positions[i].moduleId, _positions[i].instance))];
            for (uint256 k; k < legs.length; ++k) {
                address underlying = _leanAssets[legs[k].assetIndex];
                if (legs[k].token == underlying) continue;
                for (uint256 j; j < newReceipts.length; ++j) {
                    if (newReceipts[j] == legs[k].token && newAssets[j] == underlying) revert DuplicateReceipt(newReceipts[j]);
                }
            }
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
