// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

/// @notice Merkl reward-tree leaf and proof verification, matching Angle's Distributor.
library MerklProof {
    function leaf(address user, address token, uint256 cumulativeAmount) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, token, cumulativeAmount));
    }

    function verify(bytes32 leaf_, bytes32[] memory proof, bytes32 root) internal pure returns (bool) {
        bytes32 currentHash = leaf_;
        uint256 n = proof.length;
        for (uint256 i; i < n;) {
            bytes32 sibling = proof[i];
            if (currentHash < sibling) currentHash = keccak256(abi.encode(currentHash, sibling));
            else currentHash = keccak256(abi.encode(sibling, currentHash));
            unchecked { ++i; }
        }
        return currentHash == root;
    }
}
