// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {AaveLeanReadForkTest, PriceDataLike, IAaveDataProviderLike, INavPrices, INavRegistryLike, IAaveSupplyLike, IAaveBorrowLike, IVaultDepositLike} from "./LeanRead.fork.t.sol";
import {IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {IPositionModule} from "poc/fundconfig/IPositionModule.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {AaveV3Module} from "poc/fundconfig/modules/AaveV3Module.sol";
import {AaveV3BorrowModule} from "poc/fundconfig/modules/AaveV3BorrowModule.sol";
import {MorphoVaultModule} from "poc/fundconfig/modules/MorphoVaultModule.sol";
import {WalletTokenModule} from "poc/fundconfig/modules/WalletTokenModule.sol";

import {INAVCalculator} from "src/nav/INAVCalculator.sol";
interface ISafeCostCurve {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function enableModule(address module) external;
}

interface ISafeProxyFactoryCostCurve {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface IERC20CostCurve {
    function decimals() external view returns (uint8);
}

contract FundConfigLeanCostCurveForkTest is AaveLeanReadForkTest {
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant SAFE_PROXY_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant SAFE_SINGLETON = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant FALLBACK_HANDLER = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;
    address internal constant AAVE_DP = 0x7B4EB56E7CD4b454BA8ff71E4518426369a138a3;
    address internal constant META_MORPHO_FACTORY = 0x1897A8997241C1cD4bD0698647e4EB7213535c24;
    address internal constant VAULT_V2_FACTORY = 0xA1D94F746dEfa1928926b84fB2596c06926C0405;
    bytes32 internal constant ROLE_KEY = keccak256("manager");
    uint8 internal constant CALL = 0;
    uint256 internal constant RAW_TX_GAS_CAP = 16_777_216;

    uint256 internal constant MAX_BORROW_POSITIONS = 32;
    ModuleRegistry internal registry;
    AaveV3Module internal supplyModule;
    AaveV3BorrowModule internal borrowModule;
    MorphoVaultModule internal vaultModule;
    WalletTokenModule internal walletModule;
    address internal curator;
    address internal manager;
    address internal safeOwner;

    struct CurveFund {
        address safe;
        FundConfig config;
        IRolesV2 roles;
        address[] pricedAssets;
        uint256 pricedCount;
        uint256 positions;
        uint256 supplyPositions;
        uint256 vaultPositions;
        uint256 borrowPositions;
        uint256 lastGas;
        uint256 supplyMarginal;
        uint256 supplyLastGas;
        uint256 vaultMarginal;
        uint256 vaultLastGas;
        uint256 borrowMarginal;
        uint256 borrowLastGas;
    }

    function setUp() public override {
        super.setUp();
        curator = makeAddr("curve-curator");
        manager = makeAddr("curve-manager");
        safeOwner = makeAddr("curve-safe-owner");
        registry = new ModuleRegistry(address(this));
        supplyModule = new AaveV3Module(keccak256("aave-v3-core-supply"), AAVE_DP, AAVE_ADAPTER);
        borrowModule = new AaveV3BorrowModule(keccak256("aave-v3-core-borrow"), AAVE_DP, AAVE_ADAPTER);
        vaultModule = new MorphoVaultModule(MORPHO_ADAPTER, META_MORPHO_FACTORY, VAULT_V2_FACTORY);
        registry.register(supplyModule);
        registry.register(borrowModule);
        registry.register(vaultModule);
        walletModule = new WalletTokenModule(keccak256("wallet-token"));
        registry.register(walletModule);
    }

    function addAs(FundConfig fc, bytes32 moduleId, bytes32 instance) external {
        vm.prank(curator);
        fc.addPosition(moduleId, instance);
    }

    function removeAs(FundConfig fc, bytes32 moduleId, bytes32 instance) external {
        vm.prank(curator);
        fc.removePosition(moduleId, instance);
    }

    function execAs(IRolesV2 roles, address target, bytes calldata data) external {
        vm.prank(manager);
        roles.execTransactionWithRole(target, 0, data, CALL, ROLE_KEY, true);
    }
    function dealAs(address token, address account, uint256 amount) external {
        deal(token, account, amount);
    }

    function test_fundNavLeanCostCurve() public {
        CurveFund memory f = _newFund();
        IAaveDataProviderLike.TokenData[] memory reserves = IAaveDataProviderLike(AAVE_DP).getAllReservesTokens();
        f.pricedAssets = new address[](reserves.length + INavRegistryLike(NAV).getMetaInstances(MORPHO_ADAPTER).length);
        f.lastGas = _measure(f);
        console2.log("LEAN-CURVE baseline positions/gas", 0, f.lastGas);

        _supplyCurve(f, reserves);
        _vaultCurve(f);
        _borrowCurve(f, reserves);
        for (uint256 i; i < f.pricedCount; ++i) _assertPriceParity(f.config, f.pricedAssets[i]);
        _assertPriceParity(f.config, USDC);
        uint256 mixedGas = _measure(f);
        console2.log("LEAN-CURVE largest measured mixed fund positions/gas", f.positions, mixedGas);
        console2.log("LEAN-CURVE mixed positions supply/vault/borrow", f.supplyPositions, f.vaultPositions, f.borrowPositions);
        console2.log("LEAN-CURVE raw cap", RAW_TX_GAS_CAP);
        if (mixedGas < RAW_TX_GAS_CAP) {
            console2.log("LEAN-CURVE raw cap not reached; largest measured mixed point/gas", mixedGas);
        } else {
            console2.log("LEAN-CURVE raw cap reached at largest measured mixed point/gas", mixedGas);
        }
        console2.log("LEAN-CURVE extrapolation allowance", "none for processRequests or Roles/Safe call path (unmeasured)");
        _logExtrapolatedCapacity("Aave supply", f.supplyPositions, f.supplyLastGas, f.supplyMarginal);
        _logExtrapolatedCapacity("Morpho vault", f.vaultPositions, f.vaultLastGas, f.vaultMarginal);
        _logExtrapolatedCapacity("Aave borrow", f.borrowPositions, f.borrowLastGas, f.borrowMarginal);
        assertGt(f.supplyPositions, 0, "at least one priced Aave supply position measured");
        assertGt(f.vaultPositions, 0, "at least one accepted funded vault measured");
        assertGt(f.borrowPositions, 0, "at least one Aave borrow position measured");
    }

    function _logExtrapolatedCapacity(string memory kind, uint256 count, uint256 gasUsed, uint256 marginal)
        internal
        view
    {
        uint256 capacity = gasUsed < RAW_TX_GAS_CAP && marginal != 0
            ? count + (RAW_TX_GAS_CAP - gasUsed) / marginal
            : count;
        console2.log(string.concat("LEAN-CURVE extrapolated only-", kind, " positions at raw cap; NO call-path allowance"), capacity);
    }

    function _newFund() internal returns (CurveFund memory f) {
        address[] memory owners = new address[](1);
        owners[0] = safeOwner;
        bytes memory init = abi.encodeCall(
            ISafeCostCurve.setup, (owners, 1, address(0), "", FALLBACK_HANDLER, address(0), 0, payable(address(0)))
        );
        f.safe = ISafeProxyFactoryCostCurve(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_SINGLETON, init, 991);
        f.config = new FundConfig(
            registry,
            INAVCalculator(NAV),
            IModuleProxyFactory(MODULE_FACTORY),
            ROLES_MASTERCOPY,
            f.safe,
            curator,
            ROLE_KEY,
            991
        );
        // The settlement read requires its quote to be declared (kpkShares forwards it to the Safe); this also adopts
        // USDC's feed.
        bytes32 walletId = walletModule.moduleId();
        vm.prank(curator);
        f.config.addPosition(walletId, bytes32(uint256(uint160(USDC))));
        f.roles = f.config.ROLES();
        vm.prank(f.safe);
        ISafeCostCurve(f.safe).enableModule(address(f.roles));
        vm.prank(curator);
        f.config.assignManager(manager, true);
    }

    function _supplyCurve(CurveFund memory f, IAaveDataProviderLike.TokenData[] memory reserves) internal {
        uint256 previousGas = f.lastGas;
        uint256 skippedUnusable;
        uint256 skippedAdd;
        uint256 skippedDeal;
        uint256 skippedApproval;
        uint256 skippedSupply;
        for (uint256 i; i < reserves.length; ++i) {
            address asset = reserves[i].tokenAddress;
            if (!_usable(asset)) {
                ++skippedUnusable;
                continue;
            }
            bytes32 instance = bytes32(uint256(uint160(asset)));
            try this.addAs(f.config, supplyModule.moduleId(), instance) {} catch Error(string memory reason) {
                ++skippedAdd;
                _logSkip("Aave supply addPosition", asset, reason);
                continue;
            } catch (bytes memory reason) {
                ++skippedAdd;
                _logRawSkip("Aave supply addPosition", asset, reason);
                continue;
            }
            uint256 amount = 10 ** IERC20CostCurve(asset).decimals();
            try this.dealAs(asset, f.safe, amount) {} catch Error(string memory reason) {
                ++skippedDeal;
                _logSkip("Aave supply deal", asset, reason);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            } catch (bytes memory reason) {
                ++skippedDeal;
                _logRawSkip("Aave supply deal", asset, reason);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            }
            address pool = _aavePool();
            try this.execAs(
                f.roles, asset, abi.encodeWithSelector(bytes4(keccak256("approve(address,uint256)")), pool, amount)
            ) {} catch Error(string memory reason) {
                ++skippedApproval;
                _logSkip("Aave supply approval", asset, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            } catch (bytes memory reason) {
                ++skippedApproval;
                _logRawSkip("Aave supply approval", asset, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            }
            try this.execAs(f.roles, pool, abi.encodeCall(IAaveSupplyLike.supply, (asset, amount, f.safe, 0))) {} catch Error(
                string memory reason
            ) {
                ++skippedSupply;
                _logSkip("Aave supply action", asset, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            } catch (bytes memory reason) {
                ++skippedSupply;
                _logRawSkip("Aave supply action", asset, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, supplyModule.moduleId(), instance);
                continue;
            }
            f.supplyPositions++;
            f.positions++;
            _remember(f, asset);
            uint256 gasUsed = _measure(f);
            int256 marginal = int256(gasUsed) - int256(previousGas);
            console2.log("LEAN-CURVE Aave supply positions/gas", f.supplyPositions, gasUsed);
            console2.log("LEAN-CURVE Aave supply marginal gas/new-position");
            console2.logInt(marginal);
            f.supplyMarginal = marginal > 0 ? uint256(marginal) : 0;
            f.supplyLastGas = gasUsed;
            f.lastGas = gasUsed;
            previousGas = gasUsed;
        }
        console2.log("LEAN-CURVE Aave supply skips: unusable/add/deal/approval/supply", skippedUnusable, skippedAdd);
        console2.log("LEAN-CURVE Aave supply skip counts: deal/approval/supply", skippedDeal, skippedApproval);
        console2.log("LEAN-CURVE Aave supply skip count: supply action", skippedSupply);
        assertEq(
            reserves.length,
            f.supplyPositions + skippedUnusable + skippedAdd + skippedDeal + skippedApproval + skippedSupply,
            "every Aave supply reserve is measured or skipped under a known category"
        );
    }

    function _vaultCurve(CurveFund memory f) internal {
        uint256 previousGas = f.lastGas;
        uint256 skippedAssetLookup;
        uint256 skippedUnusable;
        uint256 skippedAdd;
        uint256 skippedDeal;
        uint256 skippedApproval;
        uint256 skippedDeposit;
        bytes32[] memory instances = INavRegistryLike(NAV).getMetaInstances(MORPHO_ADAPTER);
        for (uint256 i; i < instances.length; ++i) {
            address vault = address(uint160(uint256(instances[i])));
            address asset;
            try IVaultAssetLike(vault).asset() returns (address a) {
                asset = a;
            } catch Error(string memory reason) {
                ++skippedAssetLookup;
                _logSkip("Morpho vault asset()", vault, reason);
                continue;
            } catch (bytes memory reason) {
                ++skippedAssetLookup;
                _logRawSkip("Morpho vault asset()", vault, reason);
                continue;
            }
            if (!_usable(asset)) {
                ++skippedUnusable;
                continue;
            }
            try this.addAs(f.config, vaultModule.moduleId(), instances[i]) {} catch Error(string memory reason) {
                ++skippedAdd;
                _logSkip("Morpho vault addPosition", vault, reason);
                continue;
            } catch (bytes memory reason) {
                ++skippedAdd;
                _logRawSkip("Morpho vault addPosition", vault, reason);
                continue;
            }
            uint256 amount = 10 ** IERC20CostCurve(asset).decimals();
            try this.dealAs(asset, f.safe, amount) {} catch Error(string memory reason) {
                ++skippedDeal;
                _logSkip("Morpho vault deal", vault, reason);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            } catch (bytes memory reason) {
                ++skippedDeal;
                _logRawSkip("Morpho vault deal", vault, reason);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            }
            try this.execAs(
                f.roles, asset, abi.encodeWithSelector(bytes4(keccak256("approve(address,uint256)")), vault, amount)
            ) {} catch Error(string memory reason) {
                ++skippedApproval;
                _logSkip("Morpho vault approval", vault, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            } catch (bytes memory reason) {
                ++skippedApproval;
                _logRawSkip("Morpho vault approval", vault, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            }
            try this.execAs(f.roles, vault, abi.encodeCall(IVaultDepositLike.deposit, (amount, f.safe))) {} catch Error(
                string memory reason
            ) {
                ++skippedDeposit;
                _logSkip("Morpho vault deposit", vault, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            } catch (bytes memory reason) {
                ++skippedDeposit;
                _logRawSkip("Morpho vault deposit", vault, reason);
                deal(asset, f.safe, 0);
                this.removeAs(f.config, vaultModule.moduleId(), instances[i]);
                continue;
            }
            bool alreadyPriced = _wasRemembered(f, asset);
            f.vaultPositions++;
            f.positions++;
            _remember(f, asset);
            uint256 gasUsed = _measure(f);
            int256 marginal = int256(gasUsed) - int256(previousGas);
            console2.log("LEAN-CURVE Morpho vault positions/gas", f.vaultPositions, gasUsed);
            console2.log("LEAN-CURVE Morpho vault marginal asset-already-priced", alreadyPriced);
            console2.logInt(marginal);
            f.vaultMarginal = marginal > 0 ? uint256(marginal) : 0;
            f.vaultLastGas = gasUsed;
            f.lastGas = gasUsed;
            previousGas = gasUsed;
        }
        console2.log("LEAN-CURVE Morpho vault skip counts: asset()/unusable", skippedAssetLookup, skippedUnusable);
        console2.log("LEAN-CURVE Morpho vault skip counts: add/deal", skippedAdd, skippedDeal);
        console2.log("LEAN-CURVE Morpho vault skip counts: approval/deposit", skippedApproval, skippedDeposit);
        assertEq(
            instances.length,
            f.vaultPositions + skippedAssetLookup + skippedUnusable + skippedAdd + skippedDeal + skippedApproval + skippedDeposit,
            "every Morpho vault is measured or skipped under a known category"
        );
    }

    function _borrowCurve(CurveFund memory f, IAaveDataProviderLike.TokenData[] memory reserves) internal {
        uint256 previousGas = f.lastGas;
        uint256 count;
        uint256 skippedUnusable;
        uint256 skippedAdd;
        uint256 skippedBorrow;
        bool exhausted;
        uint256 i;
        for (; i < reserves.length && count < MAX_BORROW_POSITIONS; ++i) {
            address asset = reserves[i].tokenAddress;
            if (!_usable(asset)) {
                ++skippedUnusable;
                continue;
            }
            bytes32 instance = bytes32(uint256(uint160(asset)));
            try this.addAs(f.config, borrowModule.moduleId(), instance) {} catch Error(string memory reason) {
                ++skippedAdd;
                _logSkip("Aave borrow addPosition", asset, reason);
                continue;
            } catch (bytes memory reason) {
                ++skippedAdd;
                _logRawSkip("Aave borrow addPosition", asset, reason);
                continue;
            }
            uint256 amount = 10 ** IERC20CostCurve(asset).decimals();
            address pool = _aavePool();
            try this.execAs(
                f.roles,
                pool,
                abi.encodeCall(IAaveBorrowLike.borrow, (asset, amount, 2, 0, f.safe))
            ) {} catch Error(string memory reason) {
                ++skippedBorrow;
                _logSkip("Aave borrow action", asset, reason);
                this.removeAs(f.config, borrowModule.moduleId(), instance);
                exhausted = true;
                continue;
            } catch (bytes memory reason) {
                ++skippedBorrow;
                _logRawSkip("Aave borrow action", asset, reason);
                this.removeAs(f.config, borrowModule.moduleId(), instance);
                exhausted = true;
                continue;
            }
            bool alreadyPriced = _wasRemembered(f, asset);
            f.borrowPositions++;
            f.positions++;
            _remember(f, asset);
            uint256 gasUsed = _measure(f);
            int256 marginal = int256(gasUsed) - int256(previousGas);
            console2.log("LEAN-CURVE Aave borrow positions/gas", f.borrowPositions, gasUsed);
            console2.log("LEAN-CURVE Aave borrow marginal asset-already-priced", alreadyPriced);
            console2.logInt(marginal);
            f.borrowMarginal = marginal > 0 ? uint256(marginal) : 0;
            f.borrowLastGas = gasUsed;
            f.lastGas = gasUsed;
            previousGas = gasUsed;
            count++;
        }
        bool hitLimit = count == MAX_BORROW_POSITIONS;
        bool reserveListExhausted = i == reserves.length;
        console2.log("LEAN-CURVE Aave borrow skip counts: unusable/add", skippedUnusable, skippedAdd);
        console2.log("LEAN-CURVE Aave borrow skip count: borrow action", skippedBorrow);
        console2.log("LEAN-CURVE Aave borrow exhaustion observed", exhausted);
        console2.log("LEAN-CURVE Aave reserve list exhausted", reserveListExhausted);
        console2.log("LEAN-CURVE Aave borrow position limit reached", MAX_BORROW_POSITIONS, hitLimit);
        // Every visited reserve is either measured or skipped under a known category: no unclassified outcome.
        assertEq(
            i,
            count + skippedUnusable + skippedAdd + skippedBorrow,
            "every visited Aave borrow reserve is measured or skipped under a known category"
        );
        // The loop may only end at an accepted reason: the position limit or the end of the reserve list.
        assertTrue(hitLimit || reserveListExhausted, "Aave borrow loop ended at the position limit or reserve-list end");
        assertGt(count, 0, "Aave borrow curve measured at least one borrow position");
    }

    function _logSkip(string memory category, address subject, string memory reason) internal pure {
        console2.log(string.concat("LEAN-CURVE skip ", category), subject);
        console2.log("  revert reason", reason);
    }

    function _logRawSkip(string memory category, address subject, bytes memory reason) internal pure {
        console2.log(string.concat("LEAN-CURVE skip ", category), subject);
        console2.log("  raw revert data");
        console2.logBytes(reason);
    }


    function _usable(address asset) internal view returns (bool) {
        try INavPrices(NAV).getPriceData(asset) returns (PriceDataLike memory p) {
            bool usable = p.price > 0 && !p.stale && !p.irregular;
            if (!usable) _logSkip("price eligibility (zero/stale/irregular)", asset, "not borrow/supply eligible");
            return usable;
        } catch Error(string memory reason) {
            _logSkip("price lookup", asset, reason);
            return false;
        } catch (bytes memory reason) {
            _logRawSkip("price lookup", asset, reason);
            return false;
        }
    }

    function _remember(CurveFund memory f, address asset) internal pure {
        if (_wasRemembered(f, asset)) return;
        f.pricedAssets[f.pricedCount++] = asset;
    }

    function _wasRemembered(CurveFund memory f, address asset) internal pure returns (bool) {
        for (uint256 i; i < f.pricedCount; ++i) if (f.pricedAssets[i] == asset) return true;
        return false;
    }

    function _measure(CurveFund memory f) internal returns (uint256 gasUsed) {
        uint8 quoteDecimals = IERC20CostCurve(USDC).decimals();
        vm.cool(address(f.config));
        vm.cool(f.safe);
        for (uint256 i; i < f.config.positions().length; ++i) {
            FundConfig.Declared memory d = f.config.positions()[i];
            IPositionModule module = registry.moduleOf(d.moduleId);
            address[] memory receipts = module.receipts(d.instance);
            address[] memory assets = module.assets(d.instance);
            for (uint256 j; j < receipts.length; ++j) vm.cool(receipts[j]);
            for (uint256 j; j < assets.length; ++j) vm.cool(assets[j]);
            if (assets.length != 0) {
                try INavPrices(NAV).getPriceData(assets[0]) returns (PriceDataLike memory p) {
                    vm.cool(p.priceFeed);
                } catch {}
            }
        }
        try INavPrices(NAV).getPriceData(USDC) returns (PriceDataLike memory p) {
            vm.cool(p.priceFeed);
        } catch {}
        vm.cool(USDC);
        vm.cool(address(NAV));
        vm.cool(address(f.config));
        vm.cool(f.safe);
        f.config.fundNavLean(USDC, quoteDecimals);
        gasUsed = vm.lastCallGas().gasTotalUsed;
    }
    function _assertPriceParity(FundConfig config, address asset) internal view {
        (int256 price, uint8 decimals_, bool stale, bool irregular) = config.leanPriceData(asset);
        PriceDataLike memory nav = INavPrices(NAV).getPriceData(asset);
        assertEq(price, nav.price, "direct price equals NAV");
        assertEq(decimals_, nav.decimals, "direct decimals equal NAV");
        assertEq(stale, nav.stale, "direct stale equals NAV");
        assertEq(irregular, nav.irregular, "direct irregular equals NAV");
    }

    function _aavePool() internal view returns (address) {
        return IAavePoolAddressesProviderNavGas(IAaveDataProviderNavGas(AAVE_DP).ADDRESSES_PROVIDER()).getPool();
    }
}

interface IVaultAssetLike {
    function asset() external view returns (address);
}

interface IAaveDataProviderNavGas {
    function ADDRESSES_PROVIDER() external view returns (address);
}

interface IAavePoolAddressesProviderNavGas {
    function getPool() external view returns (address);
}
