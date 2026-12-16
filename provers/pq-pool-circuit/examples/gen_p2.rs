//! Generates contracts/evm/src/pq/pool/PoolPoseidon2.sol (KoalaBear Poseidon2 width 16, the circuit's hash) and
//! test vectors. The linear layers are read off Plonky3 numerically and checked against the structured form the
//! Solidity code uses.
use p3_field::{PrimeCharacteristicRing, PrimeField32};
use p3_koala_bear::{
    GenericPoseidon2LinearLayersKoalaBear, KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL, KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL,
    KOALABEAR_POSEIDON2_RC_16_INTERNAL,
};
use p3_poseidon2::GenericPoseidon2LinearLayers;
use pq_pool_circuit::*;

fn mat(f: impl Fn(&mut [F; 16])) -> [[u32; 16]; 16] {
    let mut m = [[0u32; 16]; 16];
    for j in 0..16 {
        let mut s = [F::ZERO; 16];
        s[j] = F::ONE;
        f(&mut s);
        for i in 0..16 {
            m[i][j] = s[i].as_canonical_u32();
        }
    }
    m
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let me = mat(|s| GenericPoseidon2LinearLayersKoalaBear::external_linear_layer(s));
    let mi = mat(|s| GenericPoseidon2LinearLayersKoalaBear::internal_linear_layer(s));
    // External: out = y + colsum(y) per lane, y = M4 x per chunk  <=>  block (c,c) = 2 M4, block (c,d) = M4.
    let m4: Vec<Vec<u32>> = (0..4).map(|i| (0..4).map(|j| me[4 + i][j]).collect()).collect();
    for i in 0..16 {
        for j in 0..16 {
            let v = m4[i % 4][j % 4] as u64 * if i / 4 == j / 4 { 2 } else { 1 };
            assert_eq!(me[i][j] as u64, v % 2130706433, "external layer structure at {i},{j}");
        }
    }
    // Internal: out_i = sum + d_i x_i.
    let mut diag = Vec::new();
    for i in 0..16 {
        for j in 0..16 {
            if i != j {
                assert_eq!(mi[i][j], 1, "internal layer off-diagonal");
            }
        }
        diag.push((mi[i][i] as u64 + 2130706433 - 1) % 2130706433);
    }
    let row = |i: usize, v: &str| -> String {
        let t: Vec<String> = (0..4).map(|j| if m4[i][j] == 1 { format!("{v}{j}") } else { format!("mul({}, {v}{j})", m4[i][j]) }).collect();
        format!("add(add({}, {}), add({}, {}))", t[0], t[1], t[2], t[3])
    };
    let mut rc = String::new();
    for r in KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL.iter() {
        for x in r {
            rc.push_str(&format!("{:08x}", x.as_canonical_u32()));
        }
    }
    for x in KOALABEAR_POSEIDON2_RC_16_INTERNAL.iter() {
        rc.push_str(&format!("{:08x}", x.as_canonical_u32()));
    }
    for r in KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL.iter() {
        for x in r {
            rc.push_str(&format!("{:08x}", x.as_canonical_u32()));
        }
    }
    let mut y = String::new();
    y.push_str("            function extl(st) {\n");
    for j in 0..4 {
        y.push_str(&format!("                let x{j} := add(add(mload(add(st, {})), mload(add(st, {}))), add(mload(add(st, {})), mload(add(st, {}))))\n", 32 * j, 128 + 32 * j, 256 + 32 * j, 384 + 32 * j));
    }
    for i in 0..4 {
        y.push_str(&format!("                let t{i} := {}\n", row(i, "x")));
    }
    y.push_str("                for { let q := st } lt(q, add(st, 512)) { q := add(q, 128) } {\n");
    for j in 0..4 {
        y.push_str(&format!("                    let a{j} := mload(add(q, {}))\n", 32 * j));
    }
    for i in 0..4 {
        y.push_str(&format!("                    mstore(add(q, {}), mod(add({}, t{i}), 2130706433))\n", 32 * i, row(i, "a")));
    }
    y.push_str("                }\n            }\n");
    y.push_str("            function fullr(st, rcp) -> nrcp {\n                let k := mload(rcp)\n                let k2 := mload(add(rcp, 32))\n                for { let i := 0 } lt(i, 16) { i := add(i, 1) } {\n                    let p := add(st, shl(5, i))\n                    let c := and(shr(sub(224, shl(5, and(i, 7))), switchk(i, k, k2)), 0xffffffff)\n                    let x := addmod(mload(p), c, 2130706433)\n                    mstore(p, mulmod(mulmod(x, x, 2130706433), x, 2130706433))\n                }\n                extl(st)\n                nrcp := add(rcp, 64)\n            }\n            function switchk(i, k, k2) -> w {\n                w := k\n                if gt(i, 7) { w := k2 }\n            }\n");
    y.push_str("            function partr(st, c) {\n                let x := addmod(mload(st), c, 2130706433)\n                x := mulmod(mulmod(x, x, 2130706433), x, 2130706433)\n                mstore(st, x)\n                let sm := x\n                for { let i := 32 } lt(i, 512) { i := add(i, 32) } { sm := add(sm, mload(add(st, i))) }\n");
    for i in 0..16 {
        y.push_str(&format!("                mstore(add(st, {}), addmod(sm, mulmod({}, mload(add(st, {})), 2130706433), 2130706433))\n", 32 * i, diag[i], 32 * i));
    }
    y.push_str("            }\n");
    y.push_str("            let rcp := add(rc, 32)\n            extl(state)\n            for { let r := 0 } lt(r, 4) { r := add(r, 1) } { rcp := fullr(state, rcp) }\n            for { let r := 0 } lt(r, 20) { r := add(r, 1) } {\n                partr(state, shr(224, mload(rcp)))\n                rcp := add(rcp, 4)\n            }\n            for { let r := 0 } lt(r, 4) { r := add(r, 1) } { rcp := fullr(state, rcp) }\n");
    let sol = format!(
        "// SPDX-License-Identifier: MIT\n// Generated by provers/pq-pool-circuit/examples/gen_p2.rs. Do not edit.\npragma solidity ^0.8.24;\n\n/// @notice Poseidon2 permutation over KoalaBear, width 16, x^3 S-box, 8 full and 20 partial rounds, with the\n/// standard Plonky3 round constants: the hash the pool circuit uses for notes, the tree and the record chain.\nlibrary PoolPoseidon2 {{\n    /// Round constants, u32 big-endian: 4 x 16 initial external, 20 internal, 4 x 16 final external.\n    bytes internal constant RC = hex\"{rc}\";\n\n    /// Permutes 16 canonical field elements in place.\n    function permute(uint256[16] memory state) internal pure {{\n        bytes memory rc = RC;\n        assembly (\"memory-safe\") {{\n{y}        }}\n    }}\n\n    /// C(a, b) = P(a || b)[0..8], the 2-to-1 compression used by the tree and the chain.\n    function compress(uint256[8] memory a, uint256[8] memory b) internal pure returns (uint256[8] memory out) {{\n        uint256[16] memory s;\n        for (uint256 i = 0; i < 8; i++) {{\n            s[i] = a[i];\n            s[8 + i] = b[i];\n        }}\n        permute(s);\n        for (uint256 i = 0; i < 8; i++) {{\n            out[i] = s[i];\n        }}\n    }}\n}}\n"
    );
    std::fs::write(&a[1], sol).unwrap();
    // vectors: one line per permutation, 16 inputs then 16 outputs
    let h = Hasher::default();
    let mut v = String::new();
    for k in 0..3u32 {
        let inp: [F; 16] = core::array::from_fn(|i| F::from_u32((i as u32 + 1) * 1_000_003 * (k + 1) % 2130706433));
        let out = h.perm(inp);
        let line: Vec<String> = inp.iter().chain(out.iter()).map(|x| x.as_canonical_u32().to_string()).collect();
        v.push_str(&line.join(","));
        v.push('\n');
    }
    std::fs::write(&a[2], v).unwrap();
    println!("m4 {:?} diag {:?}", m4, diag);
}
