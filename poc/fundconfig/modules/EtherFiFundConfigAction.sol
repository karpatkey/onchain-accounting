// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IFundCoordinateRecorder {
    function recordCoordinate(bytes32 moduleId, bytes32 instance) external;
    function removeDeadCoordinate(bytes32 moduleId, bytes32 instance) external;
}
interface IEtherFiRequestPool { function requestWithdraw(address recipient, uint256 amount) external returns (uint256 requestId); }
interface IEtherFiRequestClaim { function claimWithdraw(uint256 requestId) external; }

/// @notice Delegatecall-only fund Safe wrapper: request/claim and register/remove ether.fi tickets atomically.
contract EtherFiFundConfigAction {
    using SafeERC20 for IERC20;
    error NotDelegateCall();
    error InvalidArguments();
    address private immutable SELF = address(this);
    address public immutable LIQUIDITY_POOL;
    address public immutable EETH;
    address public immutable REQUEST_NFT;
    IFundCoordinateRecorder public immutable FUND_CONFIG;
    bytes32 public immutable MODULE_ID;

    constructor(address pool_, address eeth_, address requestNft_, address fundConfig_, bytes32 moduleId_) {
        if (pool_ == address(0) || eeth_ == address(0) || requestNft_ == address(0) || fundConfig_ == address(0)) {
            revert InvalidArguments();
        }
        LIQUIDITY_POOL = pool_;
        EETH = eeth_;
        REQUEST_NFT = requestNft_;
        FUND_CONFIG = IFundCoordinateRecorder(fundConfig_);
        MODULE_ID = moduleId_;
    }
    modifier onlyDelegateCall() { if (address(this) == SELF) revert NotDelegateCall(); _; }
    function requestWithdraw(uint256 amount) external onlyDelegateCall returns (uint256 requestId) {
        IERC20(EETH).forceApprove(LIQUIDITY_POOL, amount);
        requestId = IEtherFiRequestPool(LIQUIDITY_POOL).requestWithdraw(address(this), amount);
        FUND_CONFIG.recordCoordinate(MODULE_ID, bytes32(requestId));
    }
    function claimAndCleanup(uint256 requestId) external onlyDelegateCall {
        IEtherFiRequestClaim(REQUEST_NFT).claimWithdraw(requestId);
        FUND_CONFIG.removeDeadCoordinate(MODULE_ID, bytes32(requestId));
    }
}
