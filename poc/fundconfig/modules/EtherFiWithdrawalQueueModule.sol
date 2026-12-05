// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
interface ICoordinatePositionModule is IPositionModule {
    function coordinateValue(bytes32 instance, address account) external view returns (uint256);
    function coordinateIsDead(bytes32 instance, address account) external view returns (bool);
    function validateCoordinate(bytes32 instance, address account) external view;
}

interface IEtherFiRequestNFT {
    struct WithdrawRequest { uint96 amountOfEEth; uint96 shareOfEEth; bool isValid; uint32 feeGwei; }
    function ownerOf(uint256 id) external view returns (address);
    function getRequest(uint256 id) external view returns (WithdrawRequest memory);
    function getClaimableAmount(uint256 id) external view returns (uint256);
    function isFinalized(uint256 id) external view returns (bool);
    function isValid(uint256 id) external view returns (bool);
}
interface IEtherFiPoolRead { function amountForShare(uint256 share) external view returns (uint256); }

/// @notice Immutable per-request ether.fi NAV module. `instance` is a WithdrawRequestNFT token id.
contract EtherFiWithdrawalQueueModule is ICoordinatePositionModule {
    error CoordinateNotOwned(uint256 requestId, address account);
    error InvalidRequest(bytes32 instance);
    error InvalidOwnedRequest(uint256 requestId);
    error RequestReadFailed(uint256 requestId);
    bytes32 public constant MODULE_ID = keccak256("etherfi-withdrawal-coordinate");
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes4 private constant SEL_REQUEST = bytes4(keccak256("requestWithdraw(uint256)"));
    bytes4 private constant SEL_CLAIM_AND_CLEANUP = bytes4(keccak256("claimAndCleanup(uint256)"));
    address public immutable REQUEST_NFT;
    address public immutable LIQUIDITY_POOL;
    address public immutable ACTION_WRAPPER;
    address public immutable EETH;

    constructor(address nft_, address pool_, address actionWrapper_, address eeth_) {
        REQUEST_NFT = nft_;
        LIQUIDITY_POOL = pool_;
        ACTION_WRAPPER = actionWrapper_;
        EETH = eeth_;
    }
    function moduleId() external pure returns (bytes32) { return MODULE_ID; }
    function validate(bytes32 instance) external view {
        uint256 id = uint256(instance);
        if (id == 0 || IEtherFiRequestNFT(REQUEST_NFT).ownerOf(id) == address(0)) revert InvalidRequest(instance);
    }
    function validateCoordinate(bytes32 instance, address account) external view {
        uint256 id = uint256(instance);
        address owner = IEtherFiRequestNFT(REQUEST_NFT).ownerOf(id);
        if (owner != account) revert CoordinateNotOwned(id, account);
    }

    function permissions(bytes32) external view returns (PermissionLeaf[] memory out) {
        out = new PermissionLeaf[](2);
        out[0] = PermissionLeaf({
            target: ACTION_WRAPPER,
            selector: SEL_REQUEST,
            conditions: new ConditionFlat[](0),
            options: ExecutionOptions.DelegateCall
        });
        out[1] = PermissionLeaf({
            target: ACTION_WRAPPER,
            selector: SEL_CLAIM_AND_CLEANUP,
            conditions: new ConditionFlat[](0),
            options: ExecutionOptions.DelegateCall
        });
    }
    function accounting(bytes32) external pure returns (Accounting memory) {
        return Accounting({adapter: address(0), isMeta: false, coordinate: bytes32(0), assetFilter: address(0), legFilter: LegFilter.Both});
    }
    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        try IEtherFiRequestNFT(REQUEST_NFT).ownerOf(uint256(instance)) returns (address owner) { return owner == account; }
        catch { revert RequestReadFailed(uint256(instance)); }
    }
    function assets(bytes32) external pure returns (address[] memory out) {
        out = new address[](1); out[0] = NATIVE_ETH;
    }
    function receipts(bytes32) external pure returns (address[] memory out) { return new address[](0); }
    function leanKind() external pure returns (uint8) { return 6; }
    function canonicalNamespace() external view returns (bytes32) {
        return keccak256(abi.encode("etherfi-withdraw-request-nft", REQUEST_NFT));
    }
    function coordinateValue(bytes32 instance, address account) external view returns (uint256) {
        uint256 id = uint256(instance);
        address owner;
        try IEtherFiRequestNFT(REQUEST_NFT).ownerOf(id) returns (address currentOwner) {
            owner = currentOwner;
        } catch {
            if (this.coordinateIsDead(instance, account)) return 0;
            revert RequestReadFailed(id);
        }
        if (owner != account) return 0;
        if (!IEtherFiRequestNFT(REQUEST_NFT).isValid(id)) revert InvalidOwnedRequest(id);
        if (IEtherFiRequestNFT(REQUEST_NFT).isFinalized(id)) return IEtherFiRequestNFT(REQUEST_NFT).getClaimableAmount(id);
        IEtherFiRequestNFT.WithdrawRequest memory req = IEtherFiRequestNFT(REQUEST_NFT).getRequest(id);
        uint256 byShare = IEtherFiPoolRead(LIQUIDITY_POOL).amountForShare(req.shareOfEEth);
        uint256 gross = req.amountOfEEth < byShare ? req.amountOfEEth : byShare;
        uint256 fee = uint256(req.feeGwei) * 1 gwei;
        return gross > fee ? gross - fee : 0;
    }
    function coordinateIsDead(bytes32 instance, address account) external view returns (bool) {
        uint256 id = uint256(instance);
        try IEtherFiRequestNFT(REQUEST_NFT).ownerOf(id) returns (address owner) { return owner != account; }
        catch {}
        try IEtherFiRequestNFT(REQUEST_NFT).getRequest(id) returns (IEtherFiRequestNFT.WithdrawRequest memory req) {
            return req.amountOfEEth == 0 && req.shareOfEEth == 0;
        } catch { return false; }
    }
}
