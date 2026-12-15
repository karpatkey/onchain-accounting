// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

contract MockArmToken {
    string public symbol;
    uint8 public decimals;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }
}

/// @dev Mirrors Origin `AbstractARM`'s redeem queue: `requestRedeem` moves the shares to the ARM and fixes
///      `assets = convertToAssets(shares)`; `claimRedeem` pays `min(assets, convertToAssets(shares))`, burns, and marks
///      the request claimed. `totalAssets`/`totalSupply` are set directly; the share price defaults to 1:1.
contract MockOriginARM {
    struct WithdrawalRequest {
        address withdrawer;
        bool claimed;
        uint40 claimTimestamp;
        uint128 assets;
        uint128 queued;
    }

    string public symbol = "ARM-WETH";
    address public asset;
    uint256 public claimDelay = 600;
    uint256 public nextWithdrawalIndex;
    uint256 public withdrawsQueuedShares;
    uint256 public claimableShares = type(uint128).max;
    mapping(uint256 => WithdrawalRequest) internal _requests;
    mapping(address => uint256) public balanceOf;
    uint256 public totalAssets = 1e18;
    uint256 public totalSupply = 1e18;
    bool public revertPreview;
    bool public revertRequests;
    bool public revertClaimable;
    /// @dev The real ARM lets its operator claim any matured request; the assets still go to the withdrawer.
    address public operator;

    constructor(address asset_) {
        asset = asset_;
    }

    function mint(address to, uint256 shares) external {
        balanceOf[to] += shares;
    }

    function setTotals(uint256 assets_, uint256 supply_) external {
        totalAssets = assets_;
        totalSupply = supply_;
    }

    function setClaimable(uint256 c) external {
        claimableShares = c;
    }

    function setRevertPreview(bool r) external {
        revertPreview = r;
    }

    function setRevertRequests(bool r) external {
        revertRequests = r;
    }

    function setRevertClaimable(bool r) external {
        revertClaimable = r;
    }

    function setOperator(address o) external {
        operator = o;
    }

    /// @dev Test hook: hand a request to another withdrawer (the real ARM never does this).
    function setWithdrawer(uint256 id, address w) external {
        _requests[id].withdrawer = w;
    }

    function withdrawalRequests(uint256 id) external view returns (address, bool, uint40, uint128, uint128) {
        require(!revertRequests, "requests");
        WithdrawalRequest memory r = _requests[id];
        return (r.withdrawer, r.claimed, r.claimTimestamp, r.assets, r.queued);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return shares * totalAssets / totalSupply;
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        require(!revertPreview, "preview");
        return convertToAssets(shares);
    }

    function claimable() external view returns (uint256) {
        require(!revertClaimable, "claimable");
        return claimableShares;
    }

    function withdrawalRequestShares(uint256 id) public view returns (uint256) {
        require(id < nextWithdrawalIndex, "InvalidWithdrawalRequest");
        uint256 prev = id == 0 ? 0 : _requests[id - 1].queued;
        return _requests[id].queued - prev;
    }

    function requestRedeem(uint256 shares) external returns (uint256 requestId, uint256 assets) {
        assets = convertToAssets(shares);
        requestId = nextWithdrawalIndex++;
        withdrawsQueuedShares += shares;
        _requests[requestId] = WithdrawalRequest({
            withdrawer: msg.sender,
            claimed: false,
            claimTimestamp: uint40(block.timestamp + claimDelay),
            assets: uint128(assets),
            queued: uint128(withdrawsQueuedShares)
        });
        balanceOf[msg.sender] -= shares;
        balanceOf[address(this)] += shares;
    }

    function claimRedeem(uint256 id) external returns (uint256 assets) {
        WithdrawalRequest memory r = _requests[id];
        require(r.claimTimestamp <= block.timestamp, "ClaimDelayNotMet");
        require(r.queued <= claimableShares, "QueuePendingLiquidity");
        require(r.withdrawer == msg.sender || msg.sender == operator, "NotRequesterOrOperator");
        require(!r.claimed, "AlreadyClaimed");
        uint256 shares = withdrawalRequestShares(id);
        uint256 atClaim = convertToAssets(shares);
        assets = r.assets < atClaim ? r.assets : atClaim;
        balanceOf[address(this)] -= shares;
        _requests[id].claimed = true;
    }
}
