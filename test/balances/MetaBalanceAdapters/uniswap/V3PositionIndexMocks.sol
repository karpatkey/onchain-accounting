// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MockPositionManager} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";

/// @notice {MockPositionManager} whose transfers and burns keep `balanceOf` and `tokenOfOwnerByIndex` in step with
///         `ownerOf`, as the real NPM does. Coverage compares valued positions against `balanceOf`, so a mock that
///         left a moved id on its old owner's list would make every gift/burn test meaningless.
contract MockTransferablePositionManager is MockPositionManager {
    function transfer(uint256 tokenId, address to) external {
        _detach(tokenId);
        _ownerTokens[to].push(tokenId);
        _tokenOwner[tokenId] = to;
    }

    /// @dev As the real NPM: `ownerOf` reverts and `positions` no longer describes a pool.
    function burnFully(uint256 tokenId) external {
        _detach(tokenId);
        delete _tokenOwner[tokenId];
        delete _positions[tokenId];
    }

    function _detach(uint256 tokenId) internal {
        uint256[] storage list = _ownerTokens[_tokenOwner[tokenId]];
        uint256 n = list.length;
        for (uint256 i; i < n; ++i) {
            if (list[i] == tokenId) {
                list[i] = list[n - 1];
                list.pop();
                return;
            }
        }
    }
}

/// @notice An NPM that answers `ownerOf` honestly but `positions` in a configurable broken way, to drive
///         `V3PositionIndex._bucketKeyOf`'s fail-open branches.
contract MockHostilePositionsNpm {
    enum Mode {
        Revert,
        Short,
        DirtyToken0,
        OversizedFee
    }

    address public owner;
    Mode public mode;

    constructor(address owner_) {
        owner = owner_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function ownerOf(uint256) external view returns (address) {
        return owner;
    }

    fallback(bytes calldata) external returns (bytes memory) {
        if (mode == Mode.Revert) revert("positions down");
        if (mode == Mode.Short) return abi.encode(uint256(0), address(0), address(1));
        uint256 t0 = mode == Mode.DirtyToken0 ? type(uint256).max : uint256(1);
        uint256 fee = mode == Mode.OversizedFee ? uint256(type(uint24).max) + 1 : 3000;
        return abi.encode(uint256(0), address(0), t0, address(2), fee, 0, 0, 0, 0, 0, 0, 0);
    }
}
