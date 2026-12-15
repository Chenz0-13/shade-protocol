// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolPoseidon2} from "./PoolPoseidon2.sol";

/// @notice Recomputes the pool circuit's record chain on-chain (3 Poseidon2 permutations per record) and derives
/// each withdrawal's ext binding from keccak(extData). Kept separate from the pool so the pool stays small.
///
/// Packed record (53 bytes): flag u8 | amount u32 | nf[4] u32 | cm_out[8] u32 (big-endian, canonical KoalaBear).
/// Packed withdrawal data, one per flag-0 record in order (56 bytes): recipient | relayer | fee u128 (wei).
contract PoolRecordHasher {
    uint256 internal constant P = 2130706433;
    uint256 internal constant TAG_REC = 3;
    uint256 internal constant MAX_VALUE = (1 << 28) - 1;
    uint256 public constant RECORD_BYTES = 53;
    uint256 public constant WITHDRAW_BYTES = 56;

    error BadRecord(uint256 index);
    error BadWithdrawData();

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

    function recordChain(bytes calldata recs, bytes calldata wds, address pool)
        external
        view
        returns (uint256[8] memory chain)
    {
        uint256 n = recs.length / RECORD_BYTES;
        if (n * RECORD_BYTES != recs.length) revert BadRecord(type(uint256).max);
        uint256 w;
        for (uint256 j = 0; j < n; j++) {
            uint256 o = j * RECORD_BYTES;
            uint256 flag = uint8(recs[o]);
            uint256 amount = uint32(bytes4(recs[o + 1:o + 5]));
            if (flag > 1 || amount > MAX_VALUE) revert BadRecord(j);
            uint256[8] memory ext;
            if (flag == 0) {
                uint256 q = w * WITHDRAW_BYTES;
                if (q + WITHDRAW_BYTES > wds.length) revert BadWithdrawData();
                ext = extOf(
                    block.chainid,
                    pool,
                    address(bytes20(wds[q:q + 20])),
                    address(bytes20(wds[q + 20:q + 40])),
                    uint128(bytes16(wds[q + 40:q + 56]))
                );
                w++;
            }
            uint256[8] memory cm;
            uint256[16] memory s;
            for (uint256 i = 0; i < 8; i++) {
                cm[i] = uint32(bytes4(recs[o + 21 + 4 * i:o + 25 + 4 * i]));
                if (cm[i] >= P) revert BadRecord(j);
            }
            uint256[8] memory rec1 = PoolPoseidon2.compress(ext, cm);
            s[0] = TAG_REC;
            s[1] = flag;
            s[2] = amount;
            for (uint256 i = 0; i < 4; i++) {
                uint256 x = uint32(bytes4(recs[o + 5 + 4 * i:o + 9 + 4 * i]));
                if (x >= P) revert BadRecord(j);
                s[3 + i] = x;
            }
            for (uint256 i = 0; i < 8; i++) {
                s[7 + i] = rec1[i];
            }
            PoolPoseidon2.permute(s);
            uint256[8] memory r;
            for (uint256 i = 0; i < 8; i++) {
                r[i] = s[i];
            }
            chain = PoolPoseidon2.compress(chain, r);
        }
        if (w * WITHDRAW_BYTES != wds.length) revert BadWithdrawData();
    }
}
