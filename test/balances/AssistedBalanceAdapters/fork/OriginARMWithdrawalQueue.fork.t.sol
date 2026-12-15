// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {OriginARMsMetaBalanceAdapter} from "src/balances/MetaBalanceAdapters/OriginARMsMetaBalanceAdapter.sol";
import {
    OriginARMWithdrawalQueueAssistedBalanceAdapter
} from "src/balances/AssistedBalanceAdapters/OriginARMWithdrawalQueueAssistedBalanceAdapter.sol";
import {
    OriginARMWithdrawalQueueAssistant
} from "src/balances/AssistedBalanceAdapters/assistants/OriginARMWithdrawalQueueAssistant.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {DeploySalts} from "script/deploy/DeploySalts.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

interface IOriginARMFull {
    function asset() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function deposit(uint256 assets) external returns (uint256 shares);
    function requestRedeem(uint256 shares) external returns (uint256 requestId, uint256 assets);
    function claimRedeem(uint256 requestId) external returns (uint256 assets);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function claimDelay() external view returns (uint256);
    function withdrawalRequests(uint256 id) external view returns (address, bool, uint40, uint128, uint128);
}

interface INavGovArm {
    function addMetaBalanceAdapter(address adapter, bytes32[] calldata instances) external;
    function addBalanceAdapters(address[] calldata adapters) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @dev Stands in for the fund's Portfolio Safe: DELEGATECALLs the assistant, as the Safe's roles would.
contract ArmForkSafe {
    function exec(address target, bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.call(data);
        _bubble(ok, ret);
    }

    function execDelegate(address target, bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.delegatecall(data);
        _bubble(ok, ret);
    }

    function _bubble(bool ok, bytes memory ret) private pure {
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

/// @notice Mainnet fork: real WETH into the real ARM-WETH, `requestRedeem` through the assistant, claim after the
///         delay. Asserts the WETH value of held shares + the open request across every step, that the claim pays
///         exactly the request leg, and, with the adapters registered on the live NAV the way the TimelockController
///         would, that the holder's NAV in WETH does not move across deposit, request and claim (no double count).
contract OriginARMWithdrawalQueueForkTest is BalanceAdapterTestBase {
    /// @dev After the ARM's latest implementation upgrade (block 26,628,820).
    uint256 internal constant FORK_BLOCK = 26_631_500;

    address internal constant ARM = 0x68025A4615407993A680102b08a23A61D11C657C;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2; // MANAGER on the NAV
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant FUND_SAFE = 0xE21A7cb34d32a5d3493ddf61eF4Ba4Ee7643bB5c; // ETH Alpha Fund V2 Portfolio
    bytes32 internal constant MANAGER = keccak256("MANAGER");

    uint256 internal constant DEPOSIT = 100 ether;
    /// @dev 1 wei per operation of integer rounding, on 100 WETH.
    uint256 internal constant ROUNDING = 10;

    IOriginARMFull internal arm = IOriginARMFull(ARM);
    OriginARMsMetaBalanceAdapter internal meta;
    OriginARMWithdrawalQueueAssistedBalanceAdapter internal queue;
    OriginARMWithdrawalQueueAssistant internal assistant;
    ArmForkSafe internal safe;

    function _setupFork() internal override {
        fork = createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
    }

    function setUp() public override {
        super.setUp();
        assertTrue(INavGovArm(NAV).hasRole(MANAGER, TIMELOCK), "MANAGER holder rotated - update TIMELOCK");
        meta = OriginARMsMetaBalanceAdapter(
            _create2(type(OriginARMsMetaBalanceAdapter).creationCode, "OriginARMsMetaBalanceAdapter")
        );
        queue = new OriginARMWithdrawalQueueAssistedBalanceAdapter(ARM, WETH, NAV, address(this));
        assistant = new OriginARMWithdrawalQueueAssistant(address(queue));
        safe = new ArmForkSafe();
    }

    function _create2(bytes memory code, string memory name) internal returns (address addr) {
        bytes32 salt = keccak256(abi.encodePacked(name, DeploySalts.ORIGIN_ARMS_META));
        bytes memory init = abi.encodePacked(code, abi.encode(NAV));
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok, "CREATE2 deploy failed");
        addr = vm.computeCreate2Address(salt, keccak256(init), CREATE2_DEPLOYER);
        assertGt(addr.code.length, 0, "CREATE2 address mismatch");
    }

    function _instance() internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(ARM)));
    }

    function _register() internal {
        vm.startPrank(TIMELOCK);
        INavGovArm(NAV).addMetaBalanceAdapter(address(meta), _instance());
        address[] memory a = new address[](1);
        a[0] = address(queue);
        INavGovArm(NAV).addBalanceAdapters(a);
        vm.stopPrank();
    }

    function _held(address who) internal view returns (uint256 v) {
        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositionsForInstances(who, _instance(), address(0));
        for (uint256 i; i < p.length; ++i) {
            v += p[i].amount;
        }
    }

    function _requested(address who) internal view returns (uint256 v) {
        INAVCalculator.PositionBalance[] memory p = queue.getAdapterPositions(who, address(0));
        for (uint256 i; i < p.length; ++i) {
            v += p[i].amount;
        }
    }

    /// @dev `getAccountNav(account, WETH).value`, i.e. the account's NAV quoted in WETH.
    function _navWeth(address account) internal view returns (int256 v) {
        (bool ok, bytes memory ret) =
            NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, WETH));
        require(ok, "getAccountNav reverted");
        assembly {
            v := mload(add(ret, 0x40))
        }
    }

    function _navRaw(address account) internal view returns (bytes memory ret) {
        bool ok;
        (ok, ret) = NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, address(0)));
        require(ok, "getAccountNav reverted");
    }

    function _deposit(uint256 amount) internal returns (uint256 shares) {
        deal(WETH, address(safe), IERC20(WETH).balanceOf(address(safe)) + amount);
        safe.exec(WETH, abi.encodeCall(IERC20.approve, (ARM, amount)));
        bytes memory ret = safe.exec(ARM, abi.encodeWithSignature("deposit(uint256)", amount));
        shares = abi.decode(ret, (uint256));
    }

    function _requestViaAssistant(uint256 shares) internal returns (uint256 id) {
        bytes memory ret = safe.execDelegate(address(assistant), abi.encodeCall(assistant.requestRedeem, (shares)));
        (id,) = abi.decode(ret, (uint256, uint256));
    }

    function _claimViaAssistant(uint256 id) internal returns (uint256 paid) {
        bytes memory ret = safe.execDelegate(address(assistant), abi.encodeCall(assistant.claimRedeem, (id)));
        paid = abi.decode(ret, (uint256));
    }

    // ---- held shares ----

    function test_fork_heldLeg_equalsPreviewRedeem_andDeposit() public {
        uint256 shares = _deposit(DEPOSIT);
        assertEq(arm.asset(), WETH);
        INAVCalculator.PositionBalance[] memory p =
            meta.getAdapterPositionsForInstances(address(safe), _instance(), address(0));
        assertEq(p.length, 1);
        assertEq(p[0].amount, arm.previewRedeem(shares));
        assertApproxEqAbs(p[0].amount, DEPOSIT, ROUNDING, "held leg = deposited WETH less rounding");
        assertLe(p[0].amount, DEPOSIT, "never above what went in");
        assertEq(p[0].balanceAsset.asset, WETH);
        assertEq(p[0].protocolSubId, ProtocolIds.ORIGIN_ARMS);
        assertEq(p[0].positionId, abi.encode(ARM));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertFalse(p[0].isLocked);
    }

    // ---- full cycle: deposit -> requestRedeem -> claim ----

    function test_fork_requestAndClaim_valueContinuous_noDoubleCount() public {
        uint256 shares = _deposit(DEPOSIT);
        uint256 total0 = _held(address(safe)) + _requested(address(safe));
        assertApproxEqAbs(total0, DEPOSIT, ROUNDING);

        // Request 60% through the assistant: shares move into the ARM, the request is cached for the Safe.
        uint256 reqShares = shares * 6 / 10;
        uint256 id = _requestViaAssistant(reqShares);
        uint256[] memory ids = queue.requestIdsOf(address(safe));
        assertEq(ids.length, 1);
        assertEq(ids[0], id);
        assertEq(arm.balanceOf(address(safe)), shares - reqShares, "requested shares left the Safe");

        uint256 held1 = _held(address(safe));
        uint256 req1 = _requested(address(safe));
        assertEq(held1, arm.previewRedeem(shares - reqShares), "held leg excludes escrowed shares");
        assertApproxEqAbs(req1, arm.previewRedeem(reqShares), ROUNDING);
        assertApproxEqAbs(held1 + req1, total0, ROUNDING, "request moves value between legs, never doubles it");

        INAVCalculator.PositionBalance[] memory r = queue.getAdapterPositions(address(safe), address(0));
        assertEq(r.length, 1);
        assertTrue(r[0].isLocked, "claim delay not met yet");
        assertEq(r[0].positionInstanceId, bytes32(id));
        assertEq(r[0].positionId, abi.encode(ARM));
        assertEq(r[0].protocolSubId, ProtocolIds.ORIGIN_ARM_WITHDRAWAL);
        assertEq(r[0].balanceAsset.asset, WETH);

        vm.warp(block.timestamp + arm.claimDelay());
        assertFalse(queue.getAdapterPositions(address(safe), address(0))[0].isLocked, "claimable after delay");
        uint256 legBeforeClaim = _requested(address(safe));
        // The ARM accrues over the delay, so the held leg is re-read at the claim's own timestamp.
        uint256 heldAtClaim = _held(address(safe));
        uint256 escrowValueAtClaim = arm.convertToAssets(reqShares);

        uint256 wethBefore = IERC20(WETH).balanceOf(address(safe));
        uint256 paid = _claimViaAssistant(id);
        assertEq(IERC20(WETH).balanceOf(address(safe)) - wethBefore, paid);
        assertEq(paid, legBeforeClaim, "request leg == exact claim payout");
        assertEq(_requested(address(safe)), 0, "claimed request reports nothing");
        assertEq(queue.requestIdsOf(address(safe)).length, 0, "assistant untracked the claimed id");
        // A capped claim leaves `escrowValueAtClaim - paid` in the ARM for the remaining holders; the held leg may
        // gain at most that, never the claimed amount again.
        uint256 heldAfter = _held(address(safe));
        assertGe(heldAfter + ROUNDING, heldAtClaim, "claim never lowers the held leg");
        assertLe(
            heldAfter, heldAtClaim + (escrowValueAtClaim - paid) + ROUNDING, "held leg gains at most the cap surplus"
        );
    }

    /// @notice With both adapters on the live NAV, the holder's NAV in WETH is flat across deposit, request and claim.
    function test_fork_liveNav_flatAcrossCycle() public {
        _register();
        deal(WETH, address(safe), DEPOSIT);
        int256 n0 = _navWeth(address(safe));
        assertGt(n0, 0);

        safe.exec(WETH, abi.encodeCall(IERC20.approve, (ARM, DEPOSIT)));
        uint256 shares = abi.decode(safe.exec(ARM, abi.encodeWithSignature("deposit(uint256)", DEPOSIT)), (uint256));
        int256 n1 = _navWeth(address(safe));
        assertApproxEqRel(n1, n0, 1e10, "deposit: NAV flat (1e-8)");
        assertLe(n1, n0, "deposit never raises NAV");

        uint256 id = _requestViaAssistant(shares / 2);
        int256 n2 = _navWeth(address(safe));
        assertApproxEqRel(n2, n1, 1e10, "requestRedeem: NAV flat, escrowed shares not double counted");

        vm.warp(block.timestamp + arm.claimDelay());
        // Re-read at the claim's timestamp: the ARM accrues over the delay, which is yield, not the claim.
        int256 n2AtClaim = _navWeth(address(safe));
        assertApproxEqRel(n2AtClaim, n2, 1e12, "delay: ARM accrual only (1e-6)");
        _claimViaAssistant(id);
        int256 n3 = _navWeth(address(safe));
        assertApproxEqRel(n3, n2AtClaim, 1e10, "claim: NAV flat, claimed request not double counted");
    }

    /// @notice DECLARED PIN: without the adapters the same deposit is invisible to the NAV, so they carry its value.
    function test_fork_liveNav_unregistered_dropsOnDeposit() public {
        deal(WETH, address(safe), DEPOSIT);
        int256 n0 = _navWeth(address(safe));
        safe.exec(WETH, abi.encodeCall(IERC20.approve, (ARM, DEPOSIT)));
        safe.exec(ARM, abi.encodeWithSignature("deposit(uint256)", DEPOSIT));
        assertLt(_navWeth(address(safe)), n0 / 1000, "ARM shares are not a registered NAV asset");
    }

    /// @notice DECLARED PIN: registering the adapters leaves the fund Safe's NAV byte-identical (it holds none yet).
    function test_fork_register_fundSafeNavUnchanged() public {
        bytes memory before = _navRaw(FUND_SAFE);
        _register();
        assertEq(keccak256(_navRaw(FUND_SAFE)), keccak256(before));
    }

    // ---- keeper path and empty holders ----

    /// @notice A request opened directly (not through the assistant) is invisible until a keeper files it.
    function test_fork_directRequest_keeperSubmitFor() public {
        uint256 shares = _deposit(10 ether);
        bytes memory ret = safe.exec(ARM, abi.encodeCall(IOriginARMFull.requestRedeem, (shares)));
        (uint256 id,) = abi.decode(ret, (uint256, uint256));
        assertEq(_requested(address(safe)), 0, "untracked until filed");

        address keeper = makeAddr("keeper");
        queue.grantRole(queue.SUBMITTER_ROLE(), keeper);
        vm.prank(keeper);
        queue.submitFor(address(safe), abi.encode(id));
        assertApproxEqAbs(_requested(address(safe)), 10 ether, ROUNDING);

        // A keeper cannot file someone else's open request for the Safe.
        address stranger = makeAddr("stranger");
        deal(WETH, stranger, 1 ether);
        vm.startPrank(stranger);
        IERC20(WETH).approve(ARM, 1 ether);
        (uint256 otherId,) = arm.requestRedeem(arm.deposit(1 ether));
        vm.stopPrank();
        (address w, bool claimed,,,) = arm.withdrawalRequests(otherId);
        assertEq(w, stranger);
        assertFalse(claimed);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(CoordinateNotOwned.selector, address(safe), otherId));
        queue.submitFor(address(safe), abi.encode(otherId));
    }

    // ---- gas ----

    /// @notice A non-holder's held leg is a `balanceOf` read, not a `previewRedeem` walk of `totalAssets` (~0.4M).
    function test_fork_heldValue_nonHolder_isCheap() public {
        address nobody = makeAddr("nobody");
        uint256 g = gasleft();
        uint256 v = meta.heldValue(ARM, nobody);
        uint256 used = g - gasleft();
        assertEq(v, 0);
        assertLt(used, 50_000, "non-holder read must skip previewRedeem");
    }

    /// @notice A full cache of matured requests (the keeper's 32 plus the owner's reserve) is valued in one read under
    ///         30M gas on the real ARM. Matured is the worst case: each request also reads `claimable()`.
    function test_fork_readAtCap_staysWithinGas() public {
        uint256 cap = queue.MAX_REQUEST_IDS();
        uint256 keeperLimit = cap - queue.OWNER_RESERVE();
        address keeper = makeAddr("keeper");
        queue.grantRole(queue.SUBMITTER_ROLE(), keeper);
        uint256 shares = _deposit(cap * 1 ether);
        for (uint256 i; i < cap; ++i) {
            bytes memory ret = safe.exec(ARM, abi.encodeCall(IOriginARMFull.requestRedeem, (shares / cap)));
            (uint256 id,) = abi.decode(ret, (uint256, uint256));
            if (i < keeperLimit) {
                vm.prank(keeper);
                queue.submitFor(address(safe), abi.encode(id));
            } else {
                safe.exec(address(queue), abi.encodeCall(queue.submit, (id)));
            }
        }
        vm.warp(block.timestamp + arm.claimDelay());

        uint256 g = gasleft();
        INAVCalculator.PositionBalance[] memory legs = queue.getAdapterPositions(address(safe), address(0));
        uint256 used = g - gasleft();
        emit log_named_uint("full-cap read gas", used);
        assertEq(legs.length, cap);
        assertLt(used, 30_000_000, "full-cap read fits a block");
    }

    /// @notice A reverting `claimable()` on the real ARM keeps a matured request's value, reported locked.
    function test_fork_claimableReverts_valueKept_locked() public {
        uint256 shares = _deposit(10 ether);
        _requestViaAssistant(shares);
        vm.warp(block.timestamp + arm.claimDelay());
        uint256 before = _requested(address(safe));
        assertApproxEqAbs(before, 10 ether, ROUNDING);
        vm.mockCallRevert(ARM, abi.encodeWithSignature("claimable()"), "");
        INAVCalculator.PositionBalance[] memory r = queue.getAdapterPositions(address(safe), address(0));
        assertEq(r.length, 1);
        assertEq(r[0].amount, before);
        assertTrue(r[0].isLocked);
    }

    function test_fork_emptyHolder_zero() public {
        address nobody = makeAddr("nobody");
        assertEq(meta.getAdapterPositionsForInstances(nobody, _instance(), address(0)).length, 0);
        assertEq(queue.getAdapterPositions(nobody, address(0)).length, 0);
        assertEq(meta.getAdapterPositionsForInstances(FUND_SAFE, _instance(), address(0)).length, 0);
        assertEq(queue.getAdapterPositions(FUND_SAFE, address(0)).length, 0);
    }
}
