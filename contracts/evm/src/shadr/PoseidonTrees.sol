// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoseidonT3} from "../PoseidonT3.sol";

/// @notice Incremental Poseidon Merkle trees (same frontier scheme as ShadePool) keyed by bytes32.
/// Used for the per-pool epoch accumulator tree and the private Cover-account tree.
abstract contract PoseidonTrees {
    uint256 internal constant MAX_DEPTH = 20;
    uint256 internal constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

    struct Tree {
        uint256 nextIndex;
        uint256 root;
        uint256[20] filled;
    }

    uint256[21] internal zeros;
    mapping(bytes32 => Tree) internal trees;
    mapping(bytes32 => mapping(uint256 => bool)) internal knownRoot;

    error TreeFull();
    error FieldOverflow();

    constructor() {
        for (uint256 level = 0; level < MAX_DEPTH; level++) {
            zeros[level + 1] = _hash(zeros[level], zeros[level]);
        }
    }

    function _initTree(bytes32 key, uint256 depth) internal {
        Tree storage t = trees[key];
        for (uint256 level = 0; level < depth; level++) {
            t.filled[level] = zeros[level];
        }
        t.root = zeros[depth];
        knownRoot[key][t.root] = true;
    }

    function _insert(bytes32 key, uint256 depth, uint256 leaf) internal returns (uint256 index, uint256 root) {
        if (leaf >= FIELD) revert FieldOverflow();
        Tree storage t = trees[key];
        index = t.nextIndex;
        if (index >= (uint256(1) << depth)) revert TreeFull();
        uint256 i = index;
        uint256 current = leaf;
        for (uint256 level = 0; level < depth; level++) {
            if (i % 2 == 0) {
                t.filled[level] = current;
                current = _hash(current, zeros[level]);
            } else {
                current = _hash(t.filled[level], current);
            }
            i /= 2;
        }
        t.nextIndex = index + 1;
        t.root = current;
        knownRoot[key][current] = true;
        root = current;
    }

    function _hash(uint256 a, uint256 b) internal pure returns (uint256) {
        uint256[2] memory pair;
        pair[0] = a;
        pair[1] = b;
        return PoseidonT3.hash(pair);
    }
}
