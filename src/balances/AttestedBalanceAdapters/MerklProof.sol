// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

/// @notice Merkl reward-tree leaf and proof verification, matching Angle's `Distributor` so that proofs served by the
///         Merkl API verify here.
/// @dev Reference: https://github.com/AngleProtocol/merkl-contracts/blob/main/contracts/Distributor.sol
library MerklProof {
    /// @notice The per-(user, token) leaf of a Merkl reward tree, committing the user's cumulative allocation.
    function leaf(address user, address token, uint256 cumulativeAmount) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, token, cumulativeAmount));
    }

    /// @notice Sorted-pair verification with `keccak256(abi.encode(a, b))`, as Merkl's `_verifyProof` does it.
    function verify(bytes32 leaf_, bytes32[] memory proof, bytes32 root) internal pure returns (bool) {
        bytes32 currentHash = leaf_;
        uint256 n = proof.length;
        for (uint256 i; i < n;) {
            bytes32 sibling = proof[i];
            if (currentHash < sibling) {
                currentHash = keccak256(abi.encode(currentHash, sibling));
            } else {
                currentHash = keccak256(abi.encode(sibling, currentHash));
            }
            unchecked {
                ++i;
            }
        }
        return currentHash == root;
    }
}
