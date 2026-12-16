// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolPoseidon2Code} from "./PoolPoseidon2Code.sol";

/// @notice Recomputes the pool circuit's record chain on-chain (3 Poseidon2 permutations per record, run by the
/// raw-bytecode permutation contract) and derives each withdrawal's ext binding from keccak(extData).
///
/// Packed record (53 bytes): flag u8 | amount u32 | nf[4] u32 | cm_out[8] u32 (big-endian, canonical KoalaBear).
/// Packed withdrawal data, one per flag-0 record in order (56 bytes): recipient | relayer | fee u128 (wei).
contract PoolRecordHasher {
    uint256 internal constant P = 2130706433;
    uint256 internal constant MAX_VALUE = (1 << 28) - 1;
    uint256 public constant RECORD_BYTES = 53;
    uint256 public constant WITHDRAW_BYTES = 56;

    /// Poseidon2 permutation contract (16 words in, 16 words out), pinned by code hash.
    address public immutable p2;

    error BadRecord(uint256 index);
    error BadWithdrawData();
    error BadPermutation();

    constructor(address p2_) {
        if (p2_.codehash != PoolPoseidon2Code.CODEHASH) revert BadPermutation();
        p2 = p2_;
    }

    /// ext = 8 field elements from keccak256(chainid, pool, recipient, relayer, fee): 32-bit big-endian words mod p.
    function extOf(uint256 chainId, address pool, address recipient, address relayer, uint128 fee)
        public
        pure
        returns (uint256[8] memory ext)
    {
        bytes32 h = keccak256(abi.encodePacked(chainId, pool, recipient, relayer, fee));
        for (uint256 i = 0; i < 8; i++) {
            ext[i] = (uint256(h) >> (224 - 32 * i) & 0xffffffff) % P;
        }
    }

    /// Single permutation, for tests and off-chain checks.
    function permute(uint256[16] calldata s) external view returns (uint256[16] memory out) {
        (bool ok, bytes memory r) = p2.staticcall(abi.encode(s));
        if (!ok) revert BadPermutation();
        out = abi.decode(r, (uint256[16]));
    }

    function recordChain(bytes calldata recs, bytes calldata wds, address pool)
        external
        view
        returns (uint256[8] memory chain)
    {
        address perm = p2;
        if (recs.length % RECORD_BYTES != 0) revert BadRecord(type(uint256).max);
        uint256 n = recs.length / RECORD_BYTES;
        assembly ("memory-safe") {
            // scratch: S = state (512 bytes), K = keccak preimage (108 bytes)
            let S := mload(0x40)
            let K := add(S, 512)
            mstore(0x40, add(K, 128))
            let w := 0
            function bad(j) {
                mstore(0, 0x2c1d1df400000000000000000000000000000000000000000000000000000000) // BadRecord(uint256)
                mstore(4, j)
                revert(0, 36)
            }
            function call16(perm_, s) {
                if iszero(staticcall(gas(), perm_, s, 512, s, 512)) { revert(0, 0) }
            }
            for { let j := 0 } lt(j, n) { j := add(j, 1) } {
                let o := add(recs.offset, mul(j, 53))
                let head := calldataload(o)
                let flag := byte(0, head)
                let amount := and(shr(216, head), 0xffffffff)
                if or(gt(flag, 1), gt(amount, MAX_VALUE)) { bad(j) }
                // perm 1: ext[8] || cm[8]
                switch flag
                case 0 {
                    let q := add(wds.offset, mul(w, 56))
                    if gt(add(mul(w, 56), 56), wds.length) {
                        mstore(0, 0x5b3742b700000000000000000000000000000000000000000000000000000000) // BadWithdrawData()
                        revert(0, 4)
                    }
                    mstore(K, chainid())
                    mstore(add(K, 32), shl(96, pool))
                    calldatacopy(add(K, 52), q, 56)
                    let hh := keccak256(K, 108)
                    for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                        mstore(add(S, shl(5, i)), mod(and(shr(sub(224, shl(5, i)), hh), 0xffffffff), P))
                    }
                    w := add(w, 1)
                }
                default {
                    for { let i := 0 } lt(i, 8) { i := add(i, 1) } { mstore(add(S, shl(5, i)), 0) }
                }
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                    let x := shr(224, calldataload(add(o, add(21, shl(2, i)))))
                    if iszero(lt(x, P)) { bad(j) }
                    mstore(add(S, shl(5, add(8, i))), x)
                }
                call16(perm, S)
                // perm 2: [3, flag, amount, nf[4], rec1[8], 0]
                for { let i := 8 } i {} {
                    i := sub(i, 1)
                    mstore(add(S, shl(5, add(7, i))), mload(add(S, shl(5, i))))
                }
                mstore(S, 3)
                mstore(add(S, 32), flag)
                mstore(add(S, 64), amount)
                for { let i := 0 } lt(i, 4) { i := add(i, 1) } {
                    let x := shr(224, calldataload(add(o, add(5, shl(2, i)))))
                    if iszero(lt(x, P)) { bad(j) }
                    mstore(add(S, shl(5, add(3, i))), x)
                }
                mstore(add(S, 480), 0)
                call16(perm, S)
                // perm 3: chain[8] || r[8]
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                    mstore(add(S, shl(5, add(8, i))), mload(add(S, shl(5, i))))
                    mstore(add(S, shl(5, i)), mload(add(chain, shl(5, i))))
                }
                call16(perm, S)
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } { mstore(add(chain, shl(5, i)), mload(add(S, shl(5, i)))) }
            }
            if iszero(eq(mul(w, 56), wds.length)) {
                mstore(0, 0x5b3742b700000000000000000000000000000000000000000000000000000000)
                revert(0, 4)
            }
        }
    }
}
