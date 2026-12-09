// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {BaseDeployScript} from "../utils/BaseDeployScript.sol";
import {ConfigReader} from "../utils/ConfigReader.sol";
import {DeploySalts} from "./DeploySalts.sol";
import {console2} from "forge-std/console2.sol";

// Import balance adapters
import {
    AaveV3InstancesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/AaveV3InstancesMetaBalanceAdapter.sol";
import {
    AaveV4SpokesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/AaveV4SpokesMetaBalanceAdapter.sol";
import {
    CompoundV3CometsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/CompoundV3CometsMetaBalanceAdapter.sol";
import {SparkLendBalanceAdapter} from "../../src/balances/BalanceAdapters/SparkLendBalanceAdapter.sol";
import {
    MorphoVaultsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/MorphoVaultsMetaBalanceAdapter.sol";
import {
    MorphoMarketsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/MorphoMarketsMetaBalanceAdapter.sol";
import {
    GearboxV3MarketsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/GearboxV3MarketsMetaBalanceAdapter.sol";
import {EulerVaultsMetaBalanceAdapter} from "../../src/balances/MetaBalanceAdapters/EulerVaultsMetaBalanceAdapter.sol";
import {
    SymbioticVaultsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/SymbioticVaultsMetaBalanceAdapter.sol";
import {YoVaultsMetaBalanceAdapter} from "../../src/balances/MetaBalanceAdapters/YoVaultsMetaBalanceAdapter.sol";
import {
    AaveSavingsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/AaveSavingsWalletMetaBalanceAdapter.sol";
import {
    AnkrStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/AnkrStakedEthWalletMetaBalanceAdapter.sol";
import {
    CoinbaseStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/CoinbaseStakedEthWalletMetaBalanceAdapter.sol";
import {
    EthenaSavingsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/EthenaSavingsWalletMetaBalanceAdapter.sol";
import {
    EtherFiStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/EtherFiStakedEthWalletMetaBalanceAdapter.sol";
import {
    KelpRestakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/KelpRestakedEthWalletMetaBalanceAdapter.sol";
import {
    LidoStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/LidoStakedEthWalletMetaBalanceAdapter.sol";
import {
    LiquidCollectiveStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/LiquidCollectiveStakedEthWalletMetaBalanceAdapter.sol";
import {
    MapleSavingsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/MapleSavingsWalletMetaBalanceAdapter.sol";
import {
    NexusMutualVaultsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/NexusMutualVaultsWalletMetaBalanceAdapter.sol";
import {
    RenzoRestakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/RenzoRestakedEthWalletMetaBalanceAdapter.sol";
import {
    ReserveBasketsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/ReserveBasketsWalletMetaBalanceAdapter.sol";
import {
    RocketPoolStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/RocketPoolStakedEthWalletMetaBalanceAdapter.sol";
import {
    SkySavingsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/SkySavingsWalletMetaBalanceAdapter.sol";
import {
    SparkSavingsWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/SparkSavingsWalletMetaBalanceAdapter.sol";
import {
    StaderStakedEthWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/StaderStakedEthWalletMetaBalanceAdapter.sol";
import {
    StakeWiseV3OsTokenWalletMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/walletYield/StakeWiseV3OsTokenWalletMetaBalanceAdapter.sol";
import {CapStablecoinBalanceAdapter} from "../../src/balances/BalanceAdapters/cap/CapStablecoinBalanceAdapter.sol";
import {CapSavingsBalanceAdapter} from "../../src/balances/BalanceAdapters/cap/CapSavingsBalanceAdapter.sol";
import {
    CurvePoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/curve/CurvePoolsMetaBalanceAdapter.sol";
import {
    CurveGaugesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/curve/CurveGaugesMetaBalanceAdapter.sol";
import {
    ConvexCurveLPStakingMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/ConvexCurveLPStakingMetaBalanceAdapter.sol";
import {
    AaveV3SafetyModuleBalanceAdapter
} from "../../src/balances/BalanceAdapters/AaveV3SafetyModuleBalanceAdapter.sol";
import {AaveUmbrellaBalanceAdapter} from "../../src/balances/BalanceAdapters/AaveUmbrellaBalanceAdapter.sol";
import {
    BalancerV3PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/balancer/BalancerV3PoolsMetaBalanceAdapter.sol";
import {
    BalancerV3GaugesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/balancer/BalancerV3GaugesMetaBalanceAdapter.sol";
import {
    BalancerV2PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/balancer/BalancerV2PoolsMetaBalanceAdapter.sol";
import {
    BalancerV2GaugesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/balancer/BalancerV2GaugesMetaBalanceAdapter.sol";
import {
    StakeWiseV3VaultsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/StakeWiseV3VaultsMetaBalanceAdapter.sol";
import {
    PolygonStakingMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/PolygonStakingMetaBalanceAdapter.sol";
import {
    FluidFTokensMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/FluidFTokensMetaBalanceAdapter.sol";
import {FluidVaultsMetaBalanceAdapter} from "../../src/balances/MetaBalanceAdapters/FluidVaultsMetaBalanceAdapter.sol";
import {
    StaderWithdrawalQueueBalanceAdapter
} from "../../src/balances/BalanceAdapters/StaderWithdrawalQueueBalanceAdapter.sol";
import {
    MerklRewardsAttestedBalanceAdapter
} from "../../src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";
import {
    KelpWithdrawalQueueBalanceAdapter
} from "../../src/balances/BalanceAdapters/KelpWithdrawalQueueBalanceAdapter.sol";
import {
    LidoWithdrawalQueueBalanceAdapter
} from "../../src/balances/BalanceAdapters/LidoWithdrawalQueueBalanceAdapter.sol";
import {EthenaCooldownBalanceAdapter} from "../../src/balances/BalanceAdapters/EthenaCooldownBalanceAdapter.sol";
import {
    EtherFiWithdrawalQueueAssistedBalanceAdapter
} from "../../src/balances/AssistedBalanceAdapters/EtherFiWithdrawalQueueAssistedBalanceAdapter.sol";
import {
    NexusMutualStakingPoolsAssistedBalanceAdapter
} from "../../src/balances/AssistedBalanceAdapters/NexusMutualStakingPoolsAssistedBalanceAdapter.sol";
import {
    StakeWiseV3ExitQueueAssistedBalanceAdapter
} from "../../src/balances/AssistedBalanceAdapters/StakeWiseV3ExitQueueAssistedBalanceAdapter.sol";
import {
    EtherFiWithdrawalQueueAssistant
} from "../../src/balances/AssistedBalanceAdapters/assistants/EtherFiWithdrawalQueueAssistant.sol";
import {
    NexusMutualStakingPoolsAssistant
} from "../../src/balances/AssistedBalanceAdapters/assistants/NexusMutualStakingPoolsAssistant.sol";
import {
    StakeWiseV3ExitQueueAssistant
} from "../../src/balances/AssistedBalanceAdapters/assistants/StakeWiseV3ExitQueueAssistant.sol";
import {
    UniswapV3PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/uniswap/UniswapV3PoolsMetaBalanceAdapter.sol";
import {
    UniswapV3SicklePoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/vfat/UniswapV3SicklePoolsMetaBalanceAdapter.sol";
import {
    UniswapV4SicklePoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/vfat/UniswapV4SicklePoolsMetaBalanceAdapter.sol";
import {
    FablesSickleRangesMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/vfat/FablesSickleRangesMetaBalanceAdapter.sol";
import {V3PositionIndex} from "../../src/balances/MetaBalanceAdapters/uniswap/V3PositionIndex.sol";
import {V4PositionIndex} from "../../src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {FablesRangeIndex} from "../../src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {SickleWalletBalanceAdapter} from "../../src/balances/BalanceAdapters/SickleWalletBalanceAdapter.sol";
import {
    UniswapV2PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/uniswap/UniswapV2PoolsMetaBalanceAdapter.sol";
import {
    PancakeSwapV2PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/pancakeswap/PancakeSwapV2PoolsMetaBalanceAdapter.sol";
import {
    PancakeSwapV3PoolsMetaBalanceAdapter
} from "../../src/balances/MetaBalanceAdapters/pancakeswap/PancakeSwapV3PoolsMetaBalanceAdapter.sol";

/// @dev The surface 04 reads to accept a recorded discovery index (ADR 0027): every v2 index answers
///      `INDEX_VERSION()` and `SICKLE_FACTORY()`; the two NFT indexes also answer `POSITION_MANAGER()`.
interface IDiscoveryIndexV2 {
    function INDEX_VERSION() external view returns (uint256);
    function SICKLE_FACTORY() external view returns (address);
    function POSITION_MANAGER() external view returns (address);
}

/// @title DeployBalanceAdapters
/// @notice Deploys balance adapters based on per-chain configuration
/// @dev Reads enabled adapters from script/config/contracts-deployment-config/{balance-adapters,meta-balance-adapters}/{chainId}.json and deploys them
contract DeployBalanceAdapters is BaseDeployScript {
    /// @notice `DEPLOYER_EOA` resolved to the zero address when deploying the Merkl attested adapter.
    /// @dev Fail loud rather than deploy an adapter with no admin: `SUBMITTER_ROLE` could then never be granted,
    ///      and because the address is deterministic, the salt would be permanently burned on that chain.
    error MerklAdminUnset();
    /// @notice Thrown when `chainConfig.securityCouncil` is unset while deploying an assisted adapter, which would
    ///         leave nobody able to grant the keeper's `SUBMITTER_ROLE`.
    error AssistedAdminUnset();

    function run() public override {
        setUp();

        console2.log("\n=== Deploying Balance Adapters ===");
        console2.log("Chain:", chainConfig.name);
        console2.log("Reading config from: script/config/chains/", vm.toString(currentChainId), ".json\n");

        vm.startBroadcast();

        // Names below are the union of balance-adapter instances used by the ETH Alpha Fund
        // and USD Alpha Fund across all 7 chains. Each _deployIfEnabled call only fires when the
        // current chain's config has `balanceAdapters.{name}.enabled = true`, so the list can
        // include cross-chain entries safely.

        // --- Aave V3 (meta-adapter: all instances on every chain; ADR 0010) ---
        // The legacy per-market adapters (AaveV3_Core/_Prime/_Arbitrum/_Base/_Optimism/_Gnosis) are
        // superseded by AaveV3InstancesMeta and removed from chain config — they have no deploy path here.
        _deployIfEnabled("AaveV3InstancesMeta"); // DataProvider set configured on NAV via addMetaInstances/removeMetaInstances

        // --- Aave V4 (one instance per Spoke; a v4 health factor is Spoke-scoped) ---
        _deployIfEnabled("AaveV4SpokesMeta"); // Meta-adapter: all Aave V4 Spokes; Spoke set on NAV (ADR 0010)

        // --- Compound V3 (one instance per Comet) ---
        _deployIfEnabled("CompoundV3CometsMeta"); // Meta-adapter: all Compound V3 comets; comet set on NAV (ADR 0010)

        // --- Spark Lend (Mainnet only) ---
        _deployIfEnabled("SparkLend");

        // --- Aave V3 Safety Module (Mainnet only; single multi-token adapter, see ADR 0002) ---
        _deployIfEnabled("AaveV3SafetyModule");

        // --- Aave Umbrella (Mainnet only; multi-token adapter mirroring the SM design, see ADR 0007) ---
        _deployIfEnabled("AaveUmbrella");

        // --- Cap Finance (Mainnet only; ONE ADAPTER PER LEG so each label segment is per-adapter constant) ---
        _deployIfEnabled("CapStablecoin");
        _deployIfEnabled("CapSavings");

        // --- Morpho Vaults meta-adapter (one adapter for all vaults; instance set on NAV, ADR 0010) ---
        _deployIfEnabled("MorphoVaultsMeta"); // Meta-adapter: all Morpho vaults; instance set configured on NAV (ADR 0010)
        _deployIfEnabled("MorphoMarketsMeta"); // Meta-adapter: all Morpho markets; marketId set configured on NAV (ADR 0010)
        _deployIfEnabled("EulerVaultsMeta"); // Meta-adapter: all Euler V2 vaults (EulerEarn + core eVaults); supply/collateral + borrow legs; instance set on NAV (ADR 0010)
        _deployIfEnabled("SymbioticVaultsMeta"); // Meta-adapter: Symbiotic ERC-4626 vaults (NOT core vaults); single Supplied leg; instance set on NAV (ADR 0010)
        _deployIfEnabled("YoVaultsMeta"); // Meta-adapter: YO vaults (YoVault); held + pending-redeem legs; instance set on NAV (ADR 0010)

        // --- Wallet-held yield tokens (ADR 0010 meta family; one adapter per protocol) ---
        // Each reports the RAW `balanceOf` of a token that is itself a registered, priced NAV asset, so the
        // amount is bit-identical to what `ERC20DefaultBalanceAdapter` reported — only the identity changes.
        // Enabling one is therefore value-neutral BUT NOT free: the token must stop being reported by the
        // default adapter, or both report it. Claiming a coordinate now disarms the default adapter on-chain
        // (`NAVRegistryLib._claim`), so the ordering hazard that made this a runbook step is closed.
        //
        // Inert until a config entry enables one: `_deployIfEnabled` reads
        // `contracts-deployment-config/meta-balance-adapters/<chainId>.json` and returns immediately when the
        // adapter is absent or disabled. Wiring the dispatch WITHOUT the config is deliberate — without a
        // branch here, adding the config entry later would log a successful run and deploy nothing.
        _deployIfEnabled("AaveSavingsWalletMeta");
        _deployIfEnabled("AnkrStakedEthWalletMeta");
        _deployIfEnabled("CoinbaseStakedEthWalletMeta");
        _deployIfEnabled("EthenaSavingsWalletMeta");
        _deployIfEnabled("EtherFiStakedEthWalletMeta");
        _deployIfEnabled("KelpRestakedEthWalletMeta");
        _deployIfEnabled("LidoStakedEthWalletMeta");
        _deployIfEnabled("LiquidCollectiveStakedEthWalletMeta");
        _deployIfEnabled("MapleSavingsWalletMeta");
        _deployIfEnabled("NexusMutualVaultsWalletMeta");
        _deployIfEnabled("RenzoRestakedEthWalletMeta");
        _deployIfEnabled("ReserveBasketsWalletMeta");
        _deployIfEnabled("RocketPoolStakedEthWalletMeta");
        _deployIfEnabled("SkySavingsWalletMeta");
        _deployIfEnabled("SparkSavingsWalletMeta");
        _deployIfEnabled("StaderStakedEthWalletMeta");
        _deployIfEnabled("StakeWiseV3OsTokenWalletMeta");

        // --- Gearbox Markets (Mainnet — ETH Alpha) ---
        _deployIfEnabled("GearboxV3MarketsMeta"); // Meta-adapter: all Gearbox markets; market set on NAV (ADR 0010)

        // --- Balancer V3 (meta-adapters: pools = unstaked LP, gauges = staked LP + rewards; sets on NAV, ADR 0010) ---
        _deployIfEnabled("BalancerV3PoolsMeta"); // Meta-adapter: all Balancer V3 pools (wallet LP); pool set on NAV
        _deployIfEnabled("BalancerV3GaugesMeta"); // Meta-adapter: all Balancer V3 gauges (staked LP + rewards); gauge set on NAV
        _deployIfEnabled("BalancerV2PoolsMeta"); // Meta-adapter: all Balancer V2 pools (wallet LP); poolId set on NAV
        _deployIfEnabled("BalancerV2GaugesMeta"); // Meta-adapter: all Balancer V2 gauges (staked LP + rewards); gauge set on NAV

        // --- Curve meta-adapters (ADR 0010: pools = wallet LP, gauges = staked LP + CRV + rewards) ---
        _deployIfEnabled("CurvePoolsMeta"); // Meta-adapter: all Curve pools (wallet LP); pool set on NAV
        _deployIfEnabled("CurveGaugesMeta"); // Meta-adapter: all Curve gauges (staked LP + CRV + rewards); gauge set on NAV

        // --- Convex meta-adapter (ADR 0010: all Convex pools; rewarder set on NAV) ---
        _deployIfEnabled("ConvexCurveLPStakingMeta"); // Meta-adapter: all Convex rewarders; instance set on NAV

        // --- Fluid Lending (meta-adapter: all fTokens; fToken set on NAV, ADR 0010) ---
        _deployIfEnabled("FluidFTokensMeta");

        // --- Fluid Vaults (meta-adapter: all T1 vaults; vault set on NAV, ADR 0010) ---
        _deployIfEnabled("FluidVaultsMeta");

        // --- Stader (Mainnet only) — withdrawal-queue balance adapter ---
        _deployIfEnabled("StaderWithdrawalQueue");

        // --- Kelp DAO (Mainnet only) — rsETH exit-queue balance adapter ---
        _deployIfEnabled("KelpWithdrawalQueue");

        // --- Lido (Mainnet only) — stETH withdrawal-queue balance adapter ---
        _deployIfEnabled("LidoWithdrawalQueue");

        // --- Ethena (Mainnet only) — sUSDe unstaking-cooldown balance adapter ---
        _deployIfEnabled("EthenaCooldown");

        // --- StakeWise V3 (Mainnet) — Genesis Vault deposit (osETH itself is now a Custom-priced ERC20, not a balance adapter) ---
        _deployIfEnabled("StakeWiseV3VaultsMeta"); // Meta-adapter: all StakeWise V3 vaults; vault set on NAV (ADR 0010)
        _deployIfEnabled("PolygonStakingMeta"); // Meta-adapter: all Polygon PoS ValidatorShares; validator set on NAV (ADR 0010)

        // --- ether.fi withdrawal-queue cache adapter (assisted; assistant-fed + keeper, ADR 0018/0030) ---
        _deployIfEnabled("EtherFiWithdrawalQueueAssisted");

        // --- Nexus Mutual staked NXM (assisted cache adapter; StakingNFT tokenIds, ADR 0015/0018/0030
        //     assistant-fed + keeper; values via StakingViewer, re-verifies ownership per read) ---
        _deployIfEnabled("NexusMutualStakingPoolsAssisted");

        // --- StakeWise V3 exit-queue cache adapter (assisted; assistant-fed + keeper, ADR 0018/0030) ---
        _deployIfEnabled("StakeWiseV3ExitQueueAssisted");

        // Attested family (ADR 0022): SUBMITTER_ROLE-gated, proof-verified cache — NO assistant contract.
        _deployIfEnabled("MerklRewards");

        // --- Uniswap V2 (meta-adapter: all pairs; pair set on NAV, ADR 0010) ---
        _deployIfEnabled("UniswapV2PoolsMeta"); // Meta-adapter: all Uniswap V2 pairs (shares the PancakeSwap V2 dispatch)

        // --- Uniswap V3 (meta-adapter: on-chain NFT enumeration; ADR 0010) ---
        _deployIfEnabled("UniswapV3PoolsMeta"); // Meta-adapter: all configured Uniswap V3 pools; NFTs enumerated on-chain

        // --- vfat Sickle-held venues (ADR 0026) + their discovery indexes (ADR 0027) ---
        // Chain 4663 (Robinhood) today. Each reports the account's own positions AND its vfat Sickle's; the V3
        // one supersedes `UniswapV3PoolsMeta` on a chain that uses vfat, it does not sit beside it. Each pooled
        // venue resolves its consented v2 index from the deployment record, or deploys a fresh one, before itself.
        _deployIfEnabled("UniswapV3SicklePoolsMeta"); // resolves/deploys V3PositionIndex first
        _deployIfEnabled("UniswapV4SicklePoolsMeta"); // resolves/deploys V4PositionIndex first
        _deployIfEnabled("FablesSickleRangesMeta"); // resolves/deploys FablesRangeIndex first
        _deployIfEnabled("SickleWallet"); // plain adapter: the admitted Sickle's idle balances of NAV assets

        // --- PancakeSwap V2 (meta-adapter) ---
        _deployIfEnabled("PancakeSwapV2PoolsMeta"); // BSC — meta-adapter: all PancakeSwap V2 pairs

        // --- PancakeSwap V3 (meta-adapter; disabled in config — never deployed, kept for parity) ---
        _deployIfEnabled("PancakeSwapV3PoolsMeta"); // meta-adapter: PancakeSwap V3 pools (on-chain NFT enumeration)

        // --- Assistants for the assisted adapters (ADR 0018) ---
        // Delegatecall helpers the owner Safe uses to enter/stake while keeping the adapter cache current. Deployed
        // alongside their adapters (not NAV-registered); recorded in the deployment state so the ops team can whitelist
        // them on the Roles modifier. Stader is a plain adapter and has no assistant.
        _deployAssistantsIfEnabled();

        // ERC20Default is deployed in NAVCalculator.initialize() when the NAV proxy is set up (02_DeployProxies); it is not deployed here.
        // StakeWiseV3* adapters are wired above so accounts holding osETH or Genesis-Vault
        // deposits get full coverage in the integration report.

        vm.stopBroadcast();

        console2.log("\n=== Deployment Complete ===");
        console2.log("Deployed adapters have been saved to chain config.");
        console2.log("\nNext Steps:");
        console2.log("1. Verify deployed adapters on Etherscan");
        console2.log("2. Use ManageAdapters script to add them to NAVCalculator");
        console2.log("==========================");
    }

    function _deployIfEnabled(string memory adapterName) internal {
        if (!ConfigReader.isAdapterEnabled(vm, currentChainId, "balanceAdapters", adapterName)) {
            return;
        }

        console2.log("Deploying:", adapterName);

        // Check if already deployed
        address deployed = _readAdapterDeployed("balanceAdapters", adapterName);
        if (deployed != address(0)) {
            console2.log("  Already deployed at:", deployed);
            return;
        }

        // Deploy based on adapter name
        address adapter = _deployAdapter(adapterName);

        if (adapter != address(0)) {
            // Save to config
            ConfigReader.writeAdapterAddress(vm, currentChainId, "balanceAdapters", adapterName, adapter);
            console2.log("  Deployed at:", adapter);
        }
    }

    /// @notice Deploys the delegatecall assistants paired with the assisted adapters (ADR 0018), when
    ///         their adapters are deployed. Assistants are NOT NAV-registered (they are not balance adapters); they are
    ///         recorded in the deployment state for the ops team to whitelist on the Roles modifier. Idempotent — skips
    ///         an assistant already recorded. Constructor args beyond the adapter address are read from the paired
    ///         adapter's config (`tokenController` for Nexus, `eeth` for ether.fi; StakeWise needs only the adapter).
    function _deployAssistantsIfEnabled() internal {
        // ether.fi
        address etherfiAdapter = _readAdapterDeployed("balanceAdapters", "EtherFiWithdrawalQueueAssisted");
        if (etherfiAdapter != address(0) && readDeployedAddress("EtherFiWithdrawalQueueAssistant") == address(0)) {
            address liquidityPool = vm.parseAddress(
                ConfigReader.readAdapterParam(
                    vm, currentChainId, "balanceAdapters", "EtherFiWithdrawalQueueAssisted", "liquidityPool"
                )
            );
            address withdrawRequestNft = vm.parseAddress(
                ConfigReader.readAdapterParam(
                    vm, currentChainId, "balanceAdapters", "EtherFiWithdrawalQueueAssisted", "withdrawRequestNft"
                )
            );
            address eeth = vm.parseAddress(
                ConfigReader.readAdapterParam(
                    vm, currentChainId, "balanceAdapters", "EtherFiWithdrawalQueueAssisted", "eeth"
                )
            );
            address assistant =
                address(new EtherFiWithdrawalQueueAssistant(etherfiAdapter, liquidityPool, withdrawRequestNft, eeth));
            saveDeployedAddress("EtherFiWithdrawalQueueAssistant", assistant);
            console2.log("Deployed EtherFiWithdrawalQueueAssistant:", assistant);
        }

        // Nexus Mutual (underlyingToken on the adapter config is NXM, reused as the assistant's NXM arg)
        address nexusAdapter = _readAdapterDeployed("balanceAdapters", "NexusMutualStakingPoolsAssisted");
        if (nexusAdapter != address(0) && readDeployedAddress("NexusMutualStakingPoolsAssistant") == address(0)) {
            address nxm = vm.parseAddress(
                ConfigReader.readAdapterParam(
                    vm, currentChainId, "balanceAdapters", "NexusMutualStakingPoolsAssisted", "underlyingToken"
                )
            );
            address tokenController = vm.parseAddress(
                ConfigReader.readAdapterParam(
                    vm, currentChainId, "balanceAdapters", "NexusMutualStakingPoolsAssisted", "tokenController"
                )
            );
            address assistant = address(new NexusMutualStakingPoolsAssistant(nexusAdapter, nxm, tokenController));
            saveDeployedAddress("NexusMutualStakingPoolsAssistant", assistant);
            console2.log("Deployed NexusMutualStakingPoolsAssistant:", assistant);
        }

        // StakeWise V3 (assistant needs only the adapter)
        address stakewiseAdapter = _readAdapterDeployed("balanceAdapters", "StakeWiseV3ExitQueueAssisted");
        if (stakewiseAdapter != address(0) && readDeployedAddress("StakeWiseV3ExitQueueAssistant") == address(0)) {
            address assistant = address(new StakeWiseV3ExitQueueAssistant(stakewiseAdapter));
            saveDeployedAddress("StakeWiseV3ExitQueueAssistant", assistant);
            console2.log("Deployed StakeWiseV3ExitQueueAssistant:", assistant);
        }
    }

    function _deployAdapter(string memory adapterName) internal returns (address) {
        // Get NAVCalculator address (required for most adapters)
        // Try reading from config first, fallback to deployed address
        string memory navCalculatorStr =
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "navCalculator");
        address navCalculator;
        if (bytes(navCalculatorStr).length > 0 && vm.parseAddress(navCalculatorStr) != address(0)) {
            navCalculator = vm.parseAddress(navCalculatorStr);
        } else {
            navCalculator = readDeployedAddress("NAVCalculatorProxy");
        }

        if (navCalculator == address(0)) {
            console2.log("ERROR: NAVCalculator not configured or deployed, cannot deploy adapter");
            return address(0);
        }

        // AaveV3 adapters
        // Aave V3 instances meta-adapter (one adapter for all instances; DataProvider set lives on NAV — ADR 0010)
        if (_equals(adapterName, "AaveV3InstancesMeta")) {
            return _deployAaveV3InstancesMeta(adapterName, navCalculator);
        }

        // Aave V4 meta-adapter (Spokes; no per-Spoke adapters exist — v4 was meta from the start)
        if (_equals(adapterName, "AaveV4SpokesMeta")) {
            return _deployAaveV4SpokesMeta(adapterName, navCalculator);
        }

        // CompoundV3 meta-adapter (per-instance adapters removed — superseded by CompoundV3CometsMeta)
        if (_equals(adapterName, "CompoundV3CometsMeta")) {
            return _deployCompoundV3CometsMeta(adapterName, navCalculator);
        }

        // SparkLend adapters (bare name for single-instance, prefix for future multi-market)
        if (_equals(adapterName, "SparkLend") || _startsWith(adapterName, "SparkLend_")) {
            return _deploySparkLend(adapterName, navCalculator);
        }

        // Morpho Markets meta-adapter (per-instance adapters removed — superseded by MorphoMarketsMeta)
        if (_equals(adapterName, "MorphoMarketsMeta")) {
            return _deployMorphoMarketsMeta(adapterName, navCalculator);
        }

        // Morpho Vaults meta-adapter (per-instance adapters removed — superseded by MorphoVaultsMeta)
        if (_equals(adapterName, "MorphoVaultsMeta")) {
            return _deployMorphoVaultsMeta(adapterName, navCalculator);
        }

        // Symbiotic Vaults meta-adapter (ERC-4626 Symbiotic vaults only, NOT core vaults; instance set on NAV, ADR 0010)
        if (_equals(adapterName, "SymbioticVaultsMeta")) {
            return _deploySymbioticVaultsMeta(adapterName, navCalculator);
        }

        // YO vaults meta-adapter (YoVault: held shares + pending escrowed redeems; instance set on NAV, ADR 0010)
        if (_equals(adapterName, "YoVaultsMeta")) {
            return _deployYoVaultsMeta(adapterName, navCalculator);
        }

        // Wallet-held yield-token family. One delegation rather than seventeen branches here; address(0) means
        // "not a member", so the chain below is unaffected.
        {
            address walletYield = _deployWalletYieldMeta(adapterName, navCalculator);
            if (walletYield != address(0)) return walletYield;
        }

        // Euler Vaults meta-adapter (one adapter for all Euler V2 eVaults; instance set on NAV, ADR 0010)
        if (_equals(adapterName, "EulerVaultsMeta")) {
            return _deployEulerVaultsMeta(adapterName, navCalculator);
        }

        // Gearbox Market meta-adapter (per-instance adapters removed — superseded by GearboxV3MarketsMeta)
        if (_equals(adapterName, "GearboxV3MarketsMeta")) {
            return _deployGearboxV3MarketsMeta(adapterName, navCalculator);
        }

        // Cap Finance adapters — one per leg (held cUSD / staked stcUSD)
        if (_equals(adapterName, "CapStablecoin")) {
            return _deployCapStablecoin(navCalculator);
        }
        if (_equals(adapterName, "CapSavings")) {
            return _deployCapSavings(navCalculator);
        }

        // Curve meta-adapters (ADR 0010)
        if (_equals(adapterName, "CurvePoolsMeta")) {
            return _deployCurvePoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "CurveGaugesMeta")) {
            return _deployCurveGaugesMeta(adapterName, navCalculator);
        }

        // Convex adapters
        if (_equals(adapterName, "ConvexCurveLPStakingMeta")) {
            return _deployConvexCurveLPStakingMeta(adapterName, navCalculator);
        }

        // AaveV3 Safety Module: a single multi-token adapter per chain (ADR 0002).
        if (_equals(adapterName, "AaveV3SafetyModule")) {
            return _deployAaveV3SafetyModule(adapterName, navCalculator);
        }

        // Aave Umbrella: a single multi-token adapter per chain (ADR 0007).
        if (_equals(adapterName, "AaveUmbrella")) {
            return _deployAaveUmbrella(adapterName, navCalculator);
        }

        // Balancer V3 meta-adapters (one adapter for all pools / all gauges; instance set lives on NAV — ADR 0010)
        if (_equals(adapterName, "BalancerV3PoolsMeta")) {
            return _deployBalancerV3PoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "BalancerV3GaugesMeta")) {
            return _deployBalancerV3GaugesMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "BalancerV2PoolsMeta")) {
            return _deployBalancerV2PoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "BalancerV2GaugesMeta")) {
            return _deployBalancerV2GaugesMeta(adapterName, navCalculator);
        }

        // StakeWise V3 meta-adapter (per-instance adapters removed — superseded by StakeWiseV3VaultsMeta)
        if (_equals(adapterName, "StakeWiseV3VaultsMeta")) {
            return _deployStakeWiseV3VaultsMeta(adapterName, navCalculator);
        }

        // Polygon PoS staking meta-adapter (ValidatorShare instances; settled on Ethereum L1)
        if (_equals(adapterName, "PolygonStakingMeta")) {
            return _deployPolygonStakingMeta(adapterName, navCalculator);
        }

        // Fluid meta-adapters (one adapter for all fTokens / all T1 vaults; instance set on NAV — ADR 0010)
        if (_equals(adapterName, "FluidFTokensMeta")) {
            return _deployFluidFTokensMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "FluidVaultsMeta")) {
            return _deployFluidVaultsMeta(adapterName, navCalculator);
        }

        // Stader withdrawal queue
        if (_equals(adapterName, "StaderWithdrawalQueue")) {
            return _deployStaderWithdrawalQueue(adapterName, navCalculator);
        }

        // Ethena sUSDe cooldown
        if (_equals(adapterName, "EthenaCooldown")) {
            return _deployEthenaCooldown(adapterName, navCalculator);
        }

        // Kelp DAO rsETH exit queue
        if (_equals(adapterName, "KelpWithdrawalQueue")) {
            return _deployKelpWithdrawalQueue(adapterName, navCalculator);
        }

        // Lido stETH withdrawal queue
        if (_equals(adapterName, "LidoWithdrawalQueue")) {
            return _deployLidoWithdrawalQueue(adapterName, navCalculator);
        }

        // ether.fi withdrawals: id-cached withdrawal-queue adapter (assisted; ADR 0018).
        if (_equals(adapterName, "EtherFiWithdrawalQueueAssisted")) {
            return _deployEtherFiWithdrawalQueueAssisted(adapterName, navCalculator);
        }

        // Nexus Mutual staked NXM (assisted cache adapter; StakingNFT tokenIds, ADR 0015/0018).
        if (_equals(adapterName, "NexusMutualStakingPoolsAssisted")) {
            return _deployNexusMutualStakingPoolsAssisted(adapterName, navCalculator);
        }

        // StakeWise V3 exit queue: ticket-cached exit-queue adapter (assisted; ADR 0018).
        if (_equals(adapterName, "StakeWiseV3ExitQueueAssisted")) {
            return _deployStakeWiseV3ExitQueueAssisted(adapterName, navCalculator);
        }

        // Uniswap/PancakeSwap V3 meta-adapters (on-chain NFT enumeration; ADR 0010)
        if (_equals(adapterName, "UniswapV3PoolsMeta")) {
            return _deployUniswapV3PoolsMeta(adapterName, navCalculator);
        }

        // vfat Sickle-held venues (ADR 0026); each resolves or deploys its consented discovery index first (ADR 0027)
        if (_equals(adapterName, "UniswapV3SicklePoolsMeta")) {
            return _deployUniswapV3SicklePoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "UniswapV4SicklePoolsMeta")) {
            return _deployUniswapV4SicklePoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "FablesSickleRangesMeta")) {
            return _deployFablesSickleRangesMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "SickleWallet")) {
            return _deploySickleWallet(adapterName, navCalculator);
        }
        if (_equals(adapterName, "PancakeSwapV3PoolsMeta")) {
            return _deployPancakeSwapV3PoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "UniswapV2PoolsMeta") || _equals(adapterName, "PancakeSwapV2PoolsMeta")) {
            return _deployUniswapV2PoolsMeta(adapterName, navCalculator);
        }
        if (_equals(adapterName, "MerklRewards")) {
            return _deployMerklRewards(adapterName, navCalculator);
        }

        // Unknown adapter type
        console2.log("Unknown adapter type:", adapterName);
        return address(0);
    }

    /// @notice Canonical CREATE2 deployer (Arachnid). Calldata is `salt || init_code`.
    address internal constant CANONICAL_CREATE2_DEPLOYER = address(0x4e59b44847b379578588920cA78FbF26c0B4956C);

    /// @notice CREATE2-deploys an adapter whose ONLY constructor argument is the NAV proxy.
    /// @dev **Why the NAV-only group gets this wrapper.** The NAV proxy is CREATE2-identical on every chain, so for
    ///      an adapter that takes nothing else the init-code hash is identical fleet-wide and one salt yields ONE
    ///      address everywhere. Adapters with chain-specific constructor arguments go through `_create2WithArgs`
    ///      (see there for which) or stay on plain CREATE; either way their init code can differ per chain.
    ///
    ///      **Idempotent by address, not by record.** If the predicted address already has code this returns it
    ///      untouched rather than deploying a second instance, so a re-run is a no-op. It deliberately does NOT
    ///      consult the deployment record: the record is a plan, not a receipt, and trusting it is what let a
    ///      simulated run pre-fill addresses that were never broadcast.
    ///
    ///      ⚠️ The address is a pure function of (creation code, NAV, salt version). Changing ANY of the three —
    ///      including a source edit that moves the creation code — moves the adapter, and because the NAV keys
    ///      its balance-adapter set and each meta-adapter's instance set by ADDRESS, that is a redeploy plus a
    ///      re-registration, never a silent swap.
    function _create2NavOnly(bytes memory creationCode, address navCalculator, string memory name, uint256 version)
        internal
        returns (address)
    {
        return _create2WithArgs(creationCode, abi.encode(navCalculator), name, version);
    }

    /// @notice CREATE2-deploys an adapter with arbitrary already-encoded constructor arguments.
    /// @dev The general form behind `_create2NavOnly`. Used directly for contracts whose constructor takes
    ///      chain-specific arguments alongside (or instead of) the NAV — `UniswapV3PoolsMeta`, `MorphoMarketsMeta`,
    ///      `FluidVaultsMeta`, `MerklRewards` (distributor + NAV + admin), the vfat Sickle adapters
    ///      (`UniswapV3SicklePoolsMeta`, `UniswapV4SicklePoolsMeta`, `FablesSickleRangesMeta`, `SickleWallet`) and
    ///      their discovery indexes (`V3PositionIndex`, `V4PositionIndex`, `FablesRangeIndex` — each takes the Sickle
    ///      factory, the NFT two also the position manager). The resulting address is identical on every chain where
    ///      ALL the encoded arguments are identical, and legitimately different where any is not. That is
    ///      deterministic and pre-computable either way — but for an argument-bearing contract it is NOT the
    ///      fleet-wide guarantee the NAV-only group has, so do not describe it as one. See `DeploySalts` for which
    ///      chains actually share an address today, and why identity must be checked by CALLING the protocol
    ///      contract rather than by comparing codehashes.
    /// @param ctorArgs The full `abi.encode(...)` of the constructor arguments, in declaration order.
    function _create2WithArgs(bytes memory creationCode, bytes memory ctorArgs, string memory name, uint256 version)
        internal
        returns (address)
    {
        bytes32 salt = generateSalt(name, version);
        bytes memory initCode = abi.encodePacked(creationCode, ctorArgs);
        address predicted = computeCreate2Address(CANONICAL_CREATE2_DEPLOYER, salt, initCode);
        if (predicted.code.length == 0) {
            (bool ok,) = CANONICAL_CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
            require(ok, "CREATE2 adapter deploy failed");
            console2.log("[OK] CREATE2 adapter deployed:", name, predicted);
        } else {
            console2.log("[SKIP] CREATE2 adapter already at:", name, predicted);
        }
        return predicted;
    }

    /// @notice Deploys the Aave V3 instances meta-adapter. Constructor takes (navCalculator); the set of
    ///         instance DataProviders to query is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployAaveV3InstancesMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(AaveV3InstancesMetaBalanceAdapter).creationCode,
            navCalculator,
            "AaveV3InstancesMetaBalanceAdapter",
            DeploySalts.AAVE_V3_INSTANCES_META
        );
        return adapter;
    }

    /// @notice Deploys the Aave V4 Spokes meta-adapter. Constructor takes only the NAV proxy; the Spoke set is
    ///         configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployAaveV4SpokesMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(AaveV4SpokesMetaBalanceAdapter).creationCode,
            navCalculator,
            "AaveV4SpokesMetaBalanceAdapter",
            DeploySalts.AAVE_V4_SPOKES_META
        );
        return adapter;
    }

    /// @notice Deploys the Compound V3 comets meta-adapter. Constructor takes (compoundRewards, rewardToken,
    ///         navCalculator) — chain-level constants; the comet set is configured on NAVCalculator
    ///         via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployCompoundV3CometsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address compoundRewards = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "compoundRewards")
        );
        address rewardToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "rewardToken")
        );

        CompoundV3CometsMetaBalanceAdapter adapter =
            new CompoundV3CometsMetaBalanceAdapter(compoundRewards, rewardToken, navCalculator);
        return address(adapter);
    }

    function _deploySparkLend(string memory adapterName, address navCalculator) internal returns (address) {
        address dataProvider = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "dataProvider")
        );

        SparkLendBalanceAdapter adapter = new SparkLendBalanceAdapter(dataProvider, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Morpho Markets meta-adapter. Constructor takes (morpho, navCalculator); the
    ///         set of markets to query is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06_Configure (ADR 0010).
    function _deployMorphoMarketsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address morpho = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "morpho")
        );

        return _create2WithArgs(
            type(MorphoMarketsMetaBalanceAdapter).creationCode,
            abi.encode(morpho, navCalculator),
            "MorphoMarketsMetaBalanceAdapter",
            DeploySalts.MORPHO_MARKETS_META
        );
    }

    /// @notice Deploys the Morpho Vaults meta-adapter. Constructor takes only (navCalculator); the set of
    ///         vaults to query is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06_Configure (ADR 0010).
    function _deployMorphoVaultsMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(MorphoVaultsMetaBalanceAdapter).creationCode,
            navCalculator,
            "MorphoVaultsMetaBalanceAdapter",
            DeploySalts.MORPHO_VAULTS_META
        );
        return adapter;
    }

    function _deployEulerVaultsMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(EulerVaultsMetaBalanceAdapter).creationCode,
            navCalculator,
            "EulerVaultsMetaBalanceAdapter",
            DeploySalts.EULER_VAULTS_META
        );
        return adapter;
    }

    /// @notice CREATE2, NAV-only constructor: one fleet-wide address, pre-computable before the deploy (pinned in
    ///         `test/nav/Create2FleetWideAddresses.t.sol`), so the governance batch registering it can be prepared
    ///         in advance.
    function _deployYoVaultsMeta(string memory, address navCalculator) internal returns (address) {
        return _create2NavOnly(
            type(YoVaultsMetaBalanceAdapter).creationCode,
            navCalculator,
            "YoVaultsMetaBalanceAdapter",
            DeploySalts.YO_VAULTS_META
        );
    }

    function _deploySymbioticVaultsMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(SymbioticVaultsMetaBalanceAdapter).creationCode,
            navCalculator,
            "SymbioticVaultsMetaBalanceAdapter",
            DeploySalts.SYMBIOTIC_VAULTS_META
        );
        return adapter;
    }

    /// @notice Deploys the Gearbox markets meta-adapter. Constructor takes (navCalculator); the market
    ///         set is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployGearboxV3MarketsMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(GearboxV3MarketsMetaBalanceAdapter).creationCode,
            navCalculator,
            "GearboxV3MarketsMetaBalanceAdapter",
            DeploySalts.GEARBOX_V3_MARKETS_META
        );
        return adapter;
    }

    /// @notice Deploys the Cap cUSD (stablecoin) leg adapter. Reads `cUsd` + `usdc` from its OWN config key —
    ///         the two Cap adapters carry separate constructor blocks so neither depends on the other's config.
    function _deployCapStablecoin(address navCalculator) internal returns (address) {
        address cUsd = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", "CapStablecoin", "cUsd")
        );
        address usdc = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", "CapStablecoin", "usdc")
        );
        return address(new CapStablecoinBalanceAdapter(cUsd, usdc, navCalculator));
    }

    /// @notice Deploys the Cap stcUSD (savings) leg adapter. Takes `cUsd` too: cUSD is the burn-quote oracle for the
    ///         second valuation hop (stcUSD shares -> cUSD -> USDC), not just the other leg's token.
    function _deployCapSavings(address navCalculator) internal returns (address) {
        address cUsd =
            vm.parseAddress(ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", "CapSavings", "cUsd"));
        address stcUsd = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", "CapSavings", "stcUsd")
        );
        address usdc =
            vm.parseAddress(ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", "CapSavings", "usdc"));
        return address(new CapSavingsBalanceAdapter(cUsd, stcUsd, usdc, navCalculator));
    }

    function _deployCurvePoolsMeta(string memory, address navCalculator) internal returns (address) {
        return _create2NavOnly(
            type(CurvePoolsMetaBalanceAdapter).creationCode,
            navCalculator,
            "CurvePoolsMetaBalanceAdapter",
            DeploySalts.CURVE_POOLS_META
        );
    }

    function _deployCurveGaugesMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address minter = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "minter")
        );
        address crvToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "crvToken")
        );
        return address(new CurveGaugesMetaBalanceAdapter(minter, crvToken, navCalculator));
    }

    function _deployConvexCurveLPStakingMeta(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        address booster = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "booster")
        );
        address cvxToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "cvxToken")
        );
        return address(new ConvexCurveLPStakingMetaBalanceAdapter(booster, cvxToken, navCalculator));
    }

    function _deployAaveV3SafetyModule(string memory, address navCalculator) internal returns (address) {
        // The set of stake tokens is hardcoded in the adapter (AaveV3SafetyModuleBalanceAdapter).
        address adapter = _create2NavOnly(
            type(AaveV3SafetyModuleBalanceAdapter).creationCode,
            navCalculator,
            "AaveV3SafetyModuleBalanceAdapter",
            DeploySalts.AAVE_V3_SAFETY_MODULE
        );
        return adapter;
    }

    function _deployAaveUmbrella(string memory adapterName, address navCalculator) internal returns (address) {
        // Schema (contracts-deployment-config/balance-adapters/<id>.json):
        //   "AaveUmbrella": {
        //     "enabled": true,
        //     "constructor": {
        //       "rewardsController": "0x4655Ce3D625a63d30bA704087E52B4C31E38188B"
        //     }
        //   }
        // No display name in config: this adapter hardcodes ProtocolNames.AAVE_V3 (Umbrella is a product of
        // Aave V3, not a protocol of its own; the product rides in positionLabels()). The `protocol` key was
        // removed from every deploy config — meta adapters derive the name from _protocolId(), and the
        // hardcoded adapters carry it in bytecode, so nothing reads it.
        // The Umbrella stake-token set is discovered at runtime from the RewardsController address
        // above via `getAllAssets()`. See ADR 0007 for the dynamic-discovery rationale.
        address rewardsController = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "rewardsController")
        );
        AaveUmbrellaBalanceAdapter adapter = new AaveUmbrellaBalanceAdapter(rewardsController, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Balancer pools meta-adapter. Constructor takes (navCalculator); the set of
    ///         pools to query is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06_Configure (ADR 0010).
    function _deployBalancerV3PoolsMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(BalancerV3PoolsMetaBalanceAdapter).creationCode,
            navCalculator,
            "BalancerV3PoolsMetaBalanceAdapter",
            DeploySalts.BALANCER_V3_POOLS_META
        );
        return adapter;
    }

    /// @notice Deploys the Balancer gauges meta-adapter. Constructor takes (balancerMinter, navCalculator);
    ///         the set of gauges to query is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06_Configure (ADR 0010).
    function _deployBalancerV3GaugesMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address balancerMinter = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "balancerMinter")
        );

        BalancerV3GaugesMetaBalanceAdapter adapter =
            new BalancerV3GaugesMetaBalanceAdapter(balancerMinter, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Balancer V2 pools meta-adapter. Constructor takes (vault, navCalculator); the
    ///         poolId set is configured on NAVCalculator via addMetaInstances/removeMetaInstances (metaInstancesRaw) in 06 (ADR 0010).
    function _deployBalancerV2PoolsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address vault =
            vm.parseAddress(ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "vault"));

        BalancerV2PoolsMetaBalanceAdapter adapter = new BalancerV2PoolsMetaBalanceAdapter(vault, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Balancer V2 gauges meta-adapter. Constructor takes (vault, balancerMinter,
    ///         navCalculator); the gauge set is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployBalancerV2GaugesMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address vault =
            vm.parseAddress(ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "vault"));
        address balancerMinter = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "balancerMinter")
        );

        BalancerV2GaugesMetaBalanceAdapter adapter =
            new BalancerV2GaugesMetaBalanceAdapter(vault, balancerMinter, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the StakeWise V3 vaults meta-adapter. Constructor takes (underlyingToken,
    ///         osTokenVaultController, navCalculator); the vault set is configured on NAVCalculator via
    ///         addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployStakeWiseV3VaultsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        address osTokenVaultController = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "osTokenVaultController")
        );

        StakeWiseV3VaultsMetaBalanceAdapter adapter =
            new StakeWiseV3VaultsMetaBalanceAdapter(underlyingToken, osTokenVaultController, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Polygon PoS staking meta-adapter. Constructor takes (underlyingToken, navCalculator);
    ///         the ValidatorShare set is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06
    ///         (ADR 0010). Plain CREATE, not CREATE2: the constructor takes a chain-specific token address, so the
    ///         init code differs per chain and a single salt could not yield one fleet-wide address anyway.
    function _deployPolygonStakingMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );

        PolygonStakingMetaBalanceAdapter adapter = new PolygonStakingMetaBalanceAdapter(underlyingToken, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Fluid fTokens meta-adapter. Constructor takes (navCalculator); the fToken
    ///         set is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployFluidFTokensMeta(string memory, address navCalculator) internal returns (address) {
        address adapter = _create2NavOnly(
            type(FluidFTokensMetaBalanceAdapter).creationCode,
            navCalculator,
            "FluidFTokensMetaBalanceAdapter",
            DeploySalts.FLUID_FTOKENS_META
        );
        return adapter;
    }

    /// @notice Deploys the Fluid vaults meta-adapter. Constructor takes (vaultResolver, navCalculator);
    ///         the vault set is configured on NAVCalculator via addMetaInstances/removeMetaInstances in 06 (ADR 0010).
    function _deployFluidVaultsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address vaultResolver = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "vaultResolver")
        );
        return _create2WithArgs(
            type(FluidVaultsMetaBalanceAdapter).creationCode,
            abi.encode(vaultResolver, navCalculator),
            "FluidVaultsMetaBalanceAdapter",
            DeploySalts.FLUID_VAULTS_META
        );
    }

    function _deployStaderWithdrawalQueue(string memory adapterName, address navCalculator) internal returns (address) {
        address userWithdrawalManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "userWithdrawalManager")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        StaderWithdrawalQueueBalanceAdapter adapter =
            new StaderWithdrawalQueueBalanceAdapter(userWithdrawalManager, underlyingToken, navCalculator);
        return address(adapter);
    }

    /// @notice `DEFAULT_ADMIN_ROLE` holder for the assisted adapters (ADR 0030): the chain's Security Council Safe,
    ///         which grants and revokes the keeper's `SUBMITTER_ROLE`. Unlike Merkl there is no address to pin (plain
    ///         CREATE), so the end-state admin goes in directly; no submitter is granted at deploy.
    function _assistedAdmin() internal view returns (address admin) {
        admin = chainConfig.securityCouncil;
        if (admin == address(0)) revert AssistedAdminUnset();
    }

    /// @notice Deploys the Merkl rewards adapter (attested family, ADR 0022) via CREATE2, so it takes the SAME
    ///         address on every chain. Constructor takes (distributor, navCalculator, admin). Proof-verified; NO
    ///         assistant contract.
    /// @dev **Why this protocol-arg adapter CAN be fleet-wide, when most cannot.** The rule elsewhere in this file
    ///      is that an adapter taking a chain-specific protocol address stays on plain CREATE, because its init
    ///      code genuinely differs per chain. Merkl is the exception: it deploys its Distributor
    ///      deterministically, so `0x3Ef3D8bA…` is the same address everywhere (verified by `eth_getCode` on all
    ///      25 chains in this repo — present on 24, absent only on opBNB). With the NAV proxy also
    ///      CREATE2-identical and the admin an EOA, all three constructor args are fleet-identical and the init
    ///      code hash is too.
    ///
    ///      **The admin is the DEPLOYER EOA, deliberately, and this is temporary.** It is NOT the security
    ///      council, which is what this function used before. Two consequences worth being explicit about:
    ///        * the EOA holds `DEFAULT_ADMIN_ROLE`, so it can grant `SUBMITTER_ROLE` to the keeper without a Safe
    ///          transaction — which is the whole point, since the keeper cannot write until that grant lands;
    ///        * it is a live admin key. Hand `DEFAULT_ADMIN_ROLE` to the security council once the keeper is
    ///          running, by `grantRole` then `renounceRole` — NOT by changing this constructor argument, which
    ///          would move the adapter's address on every chain (see {DeploySalts.MERKL_REWARDS}).
    ///
    ///      `SUBMITTER_ROLE` is still granted post-deploy and deliberately not here, so a deploy alone never
    ///      creates a live submit right.
    function _deployMerklRewards(string memory adapterName, address navCalculator) internal returns (address) {
        address distributor = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "distributor")
        );
        // Fail loud if unset: a zero admin would deploy an adapter nobody can ever grant SUBMITTER_ROLE on, at a
        // deterministic address that is then permanently burned for this salt.
        address admin = vm.envAddress("DEPLOYER_EOA");
        if (admin == address(0)) revert MerklAdminUnset();

        return _create2WithArgs(
            type(MerklRewardsAttestedBalanceAdapter).creationCode,
            abi.encode(distributor, navCalculator, admin),
            "MerklRewardsAttestedBalanceAdapter",
            DeploySalts.MERKL_REWARDS
        );
    }

    function _deployEthenaCooldown(string memory adapterName, address navCalculator) internal returns (address) {
        address stakedUSDe = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "stakedUSDe")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        EthenaCooldownBalanceAdapter adapter =
            new EthenaCooldownBalanceAdapter(stakedUSDe, underlyingToken, navCalculator);
        return address(adapter);
    }

    function _deployKelpWithdrawalQueue(string memory adapterName, address navCalculator) internal returns (address) {
        // The set of payout assets (stETH, ETHx, native ETH) is discovered at runtime from
        // `withdrawalManager.lrtConfig().getSupportedAssetList()`, so only the manager + identity
        // strings are read from config.
        address withdrawalManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "withdrawalManager")
        );
        KelpWithdrawalQueueBalanceAdapter adapter =
            new KelpWithdrawalQueueBalanceAdapter(withdrawalManager, navCalculator);
        return address(adapter);
    }

    function _deployLidoWithdrawalQueue(string memory adapterName, address navCalculator) internal returns (address) {
        address withdrawalQueue = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "withdrawalQueue")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        LidoWithdrawalQueueBalanceAdapter adapter =
            new LidoWithdrawalQueueBalanceAdapter(withdrawalQueue, underlyingToken, navCalculator);
        return address(adapter);
    }

    function _deployEtherFiWithdrawalQueueAssisted(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        // Assisted adapter (ADR 0018/0030): the owner path is msg.sender-keyed and fed on-chain by the delegatecall
        // assistant; admin = the chain's Security Council for the keeper's SUBMITTER_ROLE (none granted here).
        address withdrawRequestNft = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "withdrawRequestNft")
        );
        address liquidityPool = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "liquidityPool")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );

        EtherFiWithdrawalQueueAssistedBalanceAdapter adapter = new EtherFiWithdrawalQueueAssistedBalanceAdapter(
            withdrawRequestNft, liquidityPool, underlyingToken, navCalculator, _assistedAdmin()
        );
        return address(adapter);
    }

    function _deployNexusMutualStakingPoolsAssisted(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        // Assisted adapter (ADR 0015/0018/0030): StakingNFT tokenIds arrive via the owner's msg.sender-keyed submit or
        // the keeper's submitFor; the adapter values each via StakingViewer.getTokens and re-verifies ownership via
        // tokenInfo per read, so a feeder can only under-report (id-cache, never amounts).
        // underlyingToken = NXM.
        address stakingNft = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "stakingNft")
        );
        address stakingViewer = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "stakingViewer")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        // Assisted adapter (ADR 0018/0030): the owner path is msg.sender-keyed and fed on-chain by the delegatecall
        // assistant; admin = the chain's Security Council for the keeper's SUBMITTER_ROLE (none granted here).
        NexusMutualStakingPoolsAssistedBalanceAdapter adapter = new NexusMutualStakingPoolsAssistedBalanceAdapter(
            stakingNft, stakingViewer, underlyingToken, navCalculator, _assistedAdmin()
        );
        return address(adapter);
    }

    function _deployStakeWiseV3ExitQueueAssisted(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        // Assisted (ADR 0018/0030): owner submit/remove are msg.sender-keyed; the keeper's submitFor is role-gated. The
        // adapter values
        // from live on-chain reads and verifies each tuple belongs to the account via calculateExitedAssets(
        // receiver=account), so a feeder cannot fabricate amounts (under-report only). See
        // docs/decisions/0018-assistant-fed-assisted-balance-adapters.md.
        address vaultsRegistry = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "vaultsRegistry")
        );
        address underlyingToken = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "underlyingToken")
        );
        // StakeWise's receipt/LST token symbol for this chain ("osETH" mainnet, "osGNO" Gnosis); pins receiptSymbol so
        // the position label reads "<receiptSymbol> Exit Queue", consistent with the sibling queues.
        string memory receiptSymbol =
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "receiptSymbol");
        // StakeWise's post-checkpoint claim delay in seconds (86400 = 24h on V3 mainnet); pins EXIT_CLAIM_DELAY so the
        // exited-but-still-delayed portion is reported locked, not claimable.
        uint256 exitClaimDelay = vm.parseUint(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "exitClaimDelay")
        );
        // Owner path msg.sender-keyed (delegatecall assistant); admin = the chain's Security Council for the keeper's
        // SUBMITTER_ROLE (ADR 0030); none granted here.
        StakeWiseV3ExitQueueAssistedBalanceAdapter adapter = new StakeWiseV3ExitQueueAssistedBalanceAdapter(
            vaultsRegistry, underlyingToken, receiptSymbol, navCalculator, exitClaimDelay, _assistedAdmin()
        );
        return address(adapter);
    }

    /// @notice Deploys the Uniswap V3 pools meta-adapter (ADR 0010; on-chain NFT enumeration via the NPM's
    ///         ERC721Enumerable surface). Constructor takes (positionManager, navCalculator); the active
    ///         pool set lives on NAVCalculator (nav-config instances). Reverts the interim assisted adapter.
    function _deployUniswapV3PoolsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        address positionManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "positionManager")
        );

        return _create2WithArgs(
            type(UniswapV3PoolsMetaBalanceAdapter).creationCode,
            abi.encode(positionManager, navCalculator),
            "UniswapV3PoolsMetaBalanceAdapter",
            DeploySalts.UNISWAP_V3_POOLS_META
        );
    }

    /// @notice Deploys the vfat Sickle-held Uniswap V3 pools meta-adapter (ADR 0026), and its {V3PositionIndex} first.
    /// @dev Values only the position NFTs filed (with the holder's consent) in the index, for the account and its
    ///      admitted Sickle. Keys: `positionManager`, `sickleFactory`. The index is resolved by {_resolveIndex}. Both
    ///      this and the plain `UniswapV3PoolsMeta` may be deployed on one chain, but a given pool can be governed by
    ///      only one of them: `NAVRegistryLib._claim` reverts `MetaInstanceClaimedByAnotherAdapter` when a pool
    ///      already claimed by one meta-adapter is added to the other, so an overlapping instance set fails in `06`.
    function _deployUniswapV3SicklePoolsMeta(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        address positionManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "positionManager")
        );
        address sickleFactory = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "sickleFactory")
        );

        address positionIndex = _resolveIndex(
            "V3PositionIndex",
            type(V3PositionIndex).creationCode,
            abi.encode(positionManager, sickleFactory),
            DeploySalts.V3_POSITION_INDEX,
            positionManager,
            sickleFactory
        );

        return _create2WithArgs(
            type(UniswapV3SicklePoolsMetaBalanceAdapter).creationCode,
            abi.encode(positionManager, positionIndex, navCalculator, sickleFactory),
            "UniswapV3SicklePoolsMetaBalanceAdapter",
            DeploySalts.UNISWAP_V3_SICKLE_POOLS_META
        );
    }

    /// @notice Deploys the vfat Sickle-held Uniswap V4 pools meta-adapter, and its {V4PositionIndex} first.
    /// @dev Keys: `positionManager`, `poolManager`, `sickleFactory`. The index is resolved by {_resolveIndex}.
    function _deployUniswapV4SicklePoolsMeta(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        address positionManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "positionManager")
        );
        address poolManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "poolManager")
        );
        address sickleFactory = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "sickleFactory")
        );

        address positionIndex = _resolveIndex(
            "V4PositionIndex",
            type(V4PositionIndex).creationCode,
            abi.encode(positionManager, sickleFactory),
            DeploySalts.V4_POSITION_INDEX,
            positionManager,
            sickleFactory
        );

        return _create2WithArgs(
            type(UniswapV4SicklePoolsMetaBalanceAdapter).creationCode,
            abi.encode(positionManager, poolManager, positionIndex, navCalculator, sickleFactory),
            "UniswapV4SicklePoolsMetaBalanceAdapter",
            DeploySalts.UNISWAP_V4_SICKLE_POOLS_META
        );
    }

    /// @notice Deploys the vfat Sickle-held Fables ranges meta-adapter, and its {FablesRangeIndex} first.
    /// @dev Keys: `poolManager`, `sickleFactory`. A Fables range is an ERC-6909 balance with no on-chain count, so
    ///      the adapter discovers ranges only through the index (ADR 0027). The index has no position manager, so
    ///      {_resolveIndex} checks only its version and Sickle factory.
    function _deployFablesSickleRangesMeta(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        address poolManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "poolManager")
        );
        address sickleFactory = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "sickleFactory")
        );

        address rangeIndex = _resolveIndex(
            "FablesRangeIndex",
            type(FablesRangeIndex).creationCode,
            abi.encode(sickleFactory),
            DeploySalts.FABLES_RANGE_INDEX,
            address(0),
            sickleFactory
        );

        return _create2WithArgs(
            type(FablesSickleRangesMetaBalanceAdapter).creationCode,
            abi.encode(poolManager, rangeIndex, sickleFactory, navCalculator),
            "FablesSickleRangesMetaBalanceAdapter",
            DeploySalts.FABLES_SICKLE_RANGES_META
        );
    }

    /// @notice Deploys the plain Sickle idle-balance adapter: the account's admitted Sickle's ERC20 + native
    ///         balances of every NAV-registered asset, so tokens left in a Sickle are priced. Key: `sickleFactory`.
    /// @dev Registered with `addBalanceAdapters` in `06` like any plain adapter; it is not a meta-adapter.
    function _deploySickleWallet(string memory adapterName, address navCalculator) internal returns (address) {
        address sickleFactory = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "sickleFactory")
        );
        return _create2WithArgs(
            type(SickleWalletBalanceAdapter).creationCode,
            abi.encode(navCalculator, sickleFactory),
            "SickleWalletBalanceAdapter",
            DeploySalts.SICKLE_WALLET
        );
    }

    /// @notice Resolves a vfat venue's discovery index — the recorded `indexName` from the deployment record, else a
    ///         fresh CREATE2 deploy — checks it, and records it under `indexName` on every path.
    /// @dev The index is a constructor argument, so unlike the ADR 0018 assistants (deployed AFTER their adapter) it
    ///      must exist before the adapter's init code is assembled. Deployed addresses live ONLY in the deployment
    ///      record, so there is deliberately no config key for an index address. A recorded index is accepted only if
    ///      it is a v2 index (`INDEX_VERSION() == 2`) bound to this chain's Sickle factory and, for the NFT indexes
    ///      (`positionManager != address(0)`), to this position manager; otherwise this reverts naming the mismatch.
    ///      A pre-v2 index (open filing, one list per holder) is never reused: remove its record to deploy a fresh one.
    function _resolveIndex(
        string memory indexName,
        bytes memory creationCode,
        bytes memory ctorArgs,
        uint256 saltVersion,
        address positionManager,
        address sickleFactory
    ) internal returns (address index) {
        index = readDeployedAddress(indexName);
        if (index == address(0)) {
            index = _create2WithArgs(creationCode, ctorArgs, indexName, saltVersion);
        } else {
            require(index.code.length > 0, string.concat(indexName, ": recorded address has no code"));
            console2.log("  Using recorded index:", indexName, index);
        }
        _requireIndexBinding(indexName, index, positionManager, sickleFactory);
        saveDeployedAddress(indexName, index);
    }

    /// @dev Reverts with a message naming `indexName` unless `index` is a v2 index bound to `sickleFactory` (and to
    ///      `positionManager` when that is non-zero). Probes through try/catch so a pre-v2 index, which lacks
    ///      `INDEX_VERSION()` or `SICKLE_FACTORY()`, fails with this message rather than an opaque revert.
    function _requireIndexBinding(
        string memory indexName,
        address index,
        address positionManager,
        address sickleFactory
    ) internal view {
        IDiscoveryIndexV2 idx = IDiscoveryIndexV2(index);
        uint256 version;
        try idx.INDEX_VERSION() returns (uint256 v) {
            version = v;
        } catch {}
        require(version == 2, string.concat(indexName, ": not a v2 index (INDEX_VERSION() != 2)"));
        address factory;
        try idx.SICKLE_FACTORY() returns (address f) {
            factory = f;
        } catch {}
        require(factory == sickleFactory, string.concat(indexName, ": bound to a different sickleFactory"));
        if (positionManager != address(0)) {
            address pm;
            try idx.POSITION_MANAGER() returns (address p) {
                pm = p;
            } catch {}
            require(pm == positionManager, string.concat(indexName, ": bound to a different positionManager"));
        }
    }

    /// @notice Deploys the PancakeSwap V3 pools meta-adapter (subclass of the Uniswap V3 meta-adapter, differs only
    ///         in the protocol-identity slugs and the `_slot0` uint32-feeProtocol decode override). Same constructor
    ///         shape as the Uniswap V3 pools meta-adapter.
    function _deployPancakeSwapV3PoolsMeta(string memory adapterName, address navCalculator)
        internal
        returns (address)
    {
        address positionManager = vm.parseAddress(
            ConfigReader.readAdapterParam(vm, currentChainId, "balanceAdapters", adapterName, "positionManager")
        );

        PancakeSwapV3PoolsMetaBalanceAdapter adapter =
            new PancakeSwapV3PoolsMetaBalanceAdapter(positionManager, navCalculator);
        return address(adapter);
    }

    /// @notice Deploys the Uniswap V2 pools meta-adapter. Serves PancakeSwap V2 too (same contract via the
    ///         PancakeSwapV2PoolsMeta thin subclass when keyed "PancakeSwapV2PoolsMeta"). Constructor takes
    ///         (navCalculator); the pair set is configured on NAVCalculator (ADR 0010).
    function _deployUniswapV2PoolsMeta(string memory adapterName, address navCalculator) internal returns (address) {
        if (_equals(adapterName, "PancakeSwapV2PoolsMeta")) {
            return _create2NavOnly(
                type(PancakeSwapV2PoolsMetaBalanceAdapter).creationCode,
                navCalculator,
                "PancakeSwapV2PoolsMetaBalanceAdapter",
                DeploySalts.PANCAKESWAP_V2_POOLS_META
            );
        }
        return _create2NavOnly(
            type(UniswapV2PoolsMetaBalanceAdapter).creationCode,
            navCalculator,
            "UniswapV2PoolsMetaBalanceAdapter",
            DeploySalts.UNISWAP_V2_POOLS_META
        );
    }

    /// @notice Helper to read deployed adapter address
    function _readAdapterDeployed(string memory adapterType, string memory adapterName)
        internal
        view
        returns (address)
    {
        return ConfigReader.readDeployedAdapterAddress(vm, currentChainId, adapterType, adapterName);
    }

    // Helper functions
    function _startsWith(string memory str, string memory prefix) internal pure returns (bool) {
        bytes memory strBytes = bytes(str);
        bytes memory prefixBytes = bytes(prefix);
        if (prefixBytes.length > strBytes.length) return false;
        for (uint256 i = 0; i < prefixBytes.length; i++) {
            if (strBytes[i] != prefixBytes[i]) return false;
        }
        return true;
    }

    function _equals(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    /// @notice Deploys one member of the wallet-held yield-token family, or address(0) if `adapterName` is not one.
    /// @dev Each takes the NAV proxy as its ONLY constructor argument, so `_create2NavOnly` gives every member ONE
    ///      address fleet-wide (`DeploySalts.*_WALLET_META`, version 1 — these have never been deployed, so unlike
    ///      their neighbours there is no plain-CREATE generation to skip).
    ///
    ///      Returning address(0) for a non-member is what lets the caller keep a single delegation instead of
    ///      seventeen branches; it cannot be confused with a failed deploy, because `_create2NavOnly` reverts
    ///      rather than returning zero.
    function _deployWalletYieldMeta(string memory adapterName, address navCalculator) internal returns (address) {
        if (_equals(adapterName, "AaveSavingsWalletMeta")) {
            return _create2NavOnly(
                type(AaveSavingsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "AaveSavingsWalletMetaBalanceAdapter",
                DeploySalts.AAVE_SAVINGS_WALLET_META
            );
        }
        if (_equals(adapterName, "AnkrStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(AnkrStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "AnkrStakedEthWalletMetaBalanceAdapter",
                DeploySalts.ANKR_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "CoinbaseStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(CoinbaseStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "CoinbaseStakedEthWalletMetaBalanceAdapter",
                DeploySalts.COINBASE_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "EthenaSavingsWalletMeta")) {
            return _create2NavOnly(
                type(EthenaSavingsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "EthenaSavingsWalletMetaBalanceAdapter",
                DeploySalts.ETHENA_SAVINGS_WALLET_META
            );
        }
        if (_equals(adapterName, "EtherFiStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(EtherFiStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "EtherFiStakedEthWalletMetaBalanceAdapter",
                DeploySalts.ETHER_FI_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "KelpRestakedEthWalletMeta")) {
            return _create2NavOnly(
                type(KelpRestakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "KelpRestakedEthWalletMetaBalanceAdapter",
                DeploySalts.KELP_RESTAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "LidoStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(LidoStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "LidoStakedEthWalletMetaBalanceAdapter",
                DeploySalts.LIDO_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "LiquidCollectiveStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(LiquidCollectiveStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "LiquidCollectiveStakedEthWalletMetaBalanceAdapter",
                DeploySalts.LIQUID_COLLECTIVE_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "MapleSavingsWalletMeta")) {
            return _create2NavOnly(
                type(MapleSavingsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "MapleSavingsWalletMetaBalanceAdapter",
                DeploySalts.MAPLE_SAVINGS_WALLET_META
            );
        }
        if (_equals(adapterName, "NexusMutualVaultsWalletMeta")) {
            return _create2NavOnly(
                type(NexusMutualVaultsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "NexusMutualVaultsWalletMetaBalanceAdapter",
                DeploySalts.NEXUS_MUTUAL_VAULTS_WALLET_META
            );
        }
        if (_equals(adapterName, "RenzoRestakedEthWalletMeta")) {
            return _create2NavOnly(
                type(RenzoRestakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "RenzoRestakedEthWalletMetaBalanceAdapter",
                DeploySalts.RENZO_RESTAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "ReserveBasketsWalletMeta")) {
            return _create2NavOnly(
                type(ReserveBasketsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "ReserveBasketsWalletMetaBalanceAdapter",
                DeploySalts.RESERVE_BASKETS_WALLET_META
            );
        }
        if (_equals(adapterName, "RocketPoolStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(RocketPoolStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "RocketPoolStakedEthWalletMetaBalanceAdapter",
                DeploySalts.ROCKET_POOL_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "SkySavingsWalletMeta")) {
            return _create2NavOnly(
                type(SkySavingsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "SkySavingsWalletMetaBalanceAdapter",
                DeploySalts.SKY_SAVINGS_WALLET_META
            );
        }
        if (_equals(adapterName, "SparkSavingsWalletMeta")) {
            return _create2NavOnly(
                type(SparkSavingsWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "SparkSavingsWalletMetaBalanceAdapter",
                DeploySalts.SPARK_SAVINGS_WALLET_META
            );
        }
        if (_equals(adapterName, "StaderStakedEthWalletMeta")) {
            return _create2NavOnly(
                type(StaderStakedEthWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "StaderStakedEthWalletMetaBalanceAdapter",
                DeploySalts.STADER_STAKED_ETH_WALLET_META
            );
        }
        if (_equals(adapterName, "StakeWiseV3OsTokenWalletMeta")) {
            return _create2NavOnly(
                type(StakeWiseV3OsTokenWalletMetaBalanceAdapter).creationCode,
                navCalculator,
                "StakeWiseV3OsTokenWalletMetaBalanceAdapter",
                DeploySalts.STAKEWISE_V3_OS_TOKEN_WALLET_META
            );
        }
        return address(0);
    }
}
