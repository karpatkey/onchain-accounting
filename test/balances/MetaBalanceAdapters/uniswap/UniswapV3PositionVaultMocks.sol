// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

/// @notice Minimal kpk `UniswapV3PositionVault` mock — the share-token and NFT views
///         `UniswapV3PositionVaultsMetaBalanceAdapter` reads, each settable.
contract MockUniswapV3PositionVault {
    string public name;
    uint256 public totalSupply;
    uint256 public activeTokenId;
    mapping(address => uint256) public balanceOf;

    address internal _pool;
    bool internal _poolReverts;
    uint256 internal _rangedOrderTokenId;
    bool internal _rangedOrderZeroForOne;
    mapping(address => bool) internal _revoked;

    constructor(string memory name_, address pool_) {
        name = name_;
        _pool = pool_;
    }

    function setPool(address pool_) external {
        _pool = pool_;
    }

    /// @notice Make `pool()` revert, to prove a read never reaches it.
    function setPoolReverts(bool reverts) external {
        _poolReverts = reverts;
    }

    function setTotalSupply(uint256 supply) external {
        totalSupply = supply;
    }

    /// @notice Sets one holder's shares without touching `totalSupply`, so a test can make them exceed it.
    function setBalance(address account, uint256 shares) external {
        balanceOf[account] = shares;
    }

    function setActiveTokenId(uint256 tokenId) external {
        activeTokenId = tokenId;
    }

    /// @notice Revokes (or restores) an account's investor status; every account is an investor by default.
    function setRevoked(address account, bool revoked) external {
        _revoked[account] = revoked;
    }

    function isInvestor(address account) external view returns (bool) {
        return !_revoked[account];
    }

    function setRangedOrder(uint256 tokenId, bool zeroForOne) external {
        _rangedOrderTokenId = tokenId;
        _rangedOrderZeroForOne = zeroForOne;
    }

    function pool() external view returns (address) {
        require(!_poolReverts, "pool reverts");
        return _pool;
    }

    function rangedOrderId() external view returns (uint256 tokenId, bool zeroForOne) {
        return (_rangedOrderTokenId, _rangedOrderZeroForOne);
    }
}

/// @notice ERC20-like mock with settable balances, for a vault's idle token balances.
contract MockBalanceToken {
    string public symbol;
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }

    function setBalance(address account, uint256 amount) external {
        balanceOf[account] = amount;
    }
}
