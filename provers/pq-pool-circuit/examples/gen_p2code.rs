//! Generates the Poseidon2 (KoalaBear, width 16) permutation as raw EVM bytecode with a small stack-tracking
//! assembler, plus PoolPoseidon2Code.sol (code hash) and the runtime hex:
//!   gen_p2code <runtime_hex_path> <sol_path>
//! Interface: calldata = 16 words (each < 2^64), returns the 16 permuted words, canonical.
//! State lives in memory 0..512; the S-box/M4 work runs on the stack; partial rounds reduce lazily (every 5 rounds;
//! bounds in comments) and the final layer reduces mod p.
use p3_field::{PrimeCharacteristicRing, PrimeField32};
use p3_koala_bear::{
    GenericPoseidon2LinearLayersKoalaBear, KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL, KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL,
    KOALABEAR_POSEIDON2_RC_16_INTERNAL,
};
use p3_poseidon2::GenericPoseidon2LinearLayers;

type F = p3_koala_bear::KoalaBear;
const P: u64 = 2130706433;

struct Asm {
    code: Vec<u8>,
    st: Vec<Option<String>>,
    max_depth: usize,
}
impl Asm {
    fn emit(&mut self, b: u8) {
        self.code.push(b);
    }
    fn note(&mut self) {
        self.max_depth = self.max_depth.max(self.st.len());
    }
    fn push(&mut self, v: u64) {
        if v == 0 {
            self.emit(0x5f);
        } else {
            let bytes = v.to_be_bytes();
            let first = bytes.iter().position(|&b| b != 0).unwrap();
            let n = 8 - first;
            self.emit(0x5f + n as u8);
            self.code.extend_from_slice(&bytes[first..]);
        }
        self.st.push(None);
        self.note();
    }
    fn depth(&self, name: &str) -> usize {
        let pos = self.st.iter().rposition(|x| x.as_deref() == Some(name)).expect("unknown stack name");
        self.st.len() - pos
    }
    fn dup(&mut self, name: &str) {
        let d = self.depth(name);
        assert!(d <= 16, "dup too deep");
        self.emit(0x7f + d as u8);
        self.st.push(None);
        self.note();
    }
    fn dupn(&mut self, d: usize) {
        assert!(d >= 1 && d <= 16);
        self.emit(0x7f + d as u8);
        self.st.push(None);
        self.note();
    }
    fn swapn(&mut self, n: usize) {
        assert!(n >= 1 && n <= 16);
        self.emit(0x8f + n as u8);
        let l = self.st.len();
        self.st.swap(l - 1, l - 1 - n);
    }
    fn op(&mut self, opc: u8, nin: usize) {
        self.emit(opc);
        for _ in 0..nin {
            self.st.pop().unwrap();
        }
        self.st.push(None);
    }
    fn set(&mut self, name: &str) {
        *self.st.last_mut().unwrap() = Some(name.to_string());
    }
    fn kill(&mut self, name: &str) {
        let d = self.depth(name);
        if d > 1 {
            self.swapn(d - 1);
        }
        self.emit(0x50);
        self.st.pop();
    }
    /// replace the named stack item by the unnamed top value, keeping the name
    fn replace(&mut self, name: &str) {
        let d = self.depth(name);
        assert!(d >= 2);
        self.swapn(d - 1);
        self.emit(0x50);
        self.st.pop();
        let pos = self.st.len() + 1 - d;
        self.st[pos] = Some(name.to_string());
    }
    fn mload(&mut self, off: u64) {
        self.push(off);
        self.op(0x51, 1);
    }
    fn mstore(&mut self, off: u64) {
        self.push(off);
        self.emit(0x52);
        self.st.pop();
        self.st.pop();
    }
    fn add(&mut self) {
        self.op(0x01, 2);
    }
    // [v] -> [v^3 mod p]
    fn cube(&mut self) {
        self.push(P);
        self.dupn(2);
        self.dupn(3);
        self.op(0x09, 3);
        self.push(P);
        self.swapn(2);
        self.op(0x09, 3);
    }

    /// One external layer (optionally preceded by add-rc + S-box). Inputs < 2^64; outputs < 35p unless reduce.
    fn full(&mut self, rc: Option<&[u32; 16]>, reduce: bool) {
        for c in 0..4u64 {
            for j in 0..4u64 {
                let off = 32 * (4 * c + j);
                match rc {
                    Some(rc) => {
                        self.push(P);
                        self.push(rc[(4 * c + j) as usize] as u64);
                        self.mload(off);
                        self.op(0x08, 3);
                        self.cube();
                    }
                    None => self.mload(off),
                }
                self.set(&format!("x{j}"));
            }
            // M4 (Plonky3 apply_mat4): y0 = t01123 + t01, y1 = t01123 + 2 x2, y2 = t01233 + t23, y3 = t01233 + 2 x0
            self.dup("x0");
            self.dup("x1");
            self.add();
            self.set("t01");
            self.dup("x2");
            self.dup("x3");
            self.add();
            self.set("t23");
            self.dup("t01");
            self.dup("t23");
            self.add();
            self.set("t0123");
            self.dup("t0123");
            self.dup("x1");
            self.add();
            self.set("t01123");
            self.dup("t0123");
            self.dup("x3");
            self.add();
            self.set("t01233");
            self.kill("t0123");
            for j in 0..4u64 {
                match j {
                    0 => {
                        self.dup("t01123");
                        self.dup("t01");
                        self.add();
                    }
                    1 => {
                        self.dup("t01123");
                        self.dup("x2");
                        self.add();
                        self.dup("x2");
                        self.add();
                    }
                    2 => {
                        self.dup("t01233");
                        self.dup("t23");
                        self.add();
                    }
                    _ => {
                        self.dup("t01233");
                        self.dup("x0");
                        self.add();
                        self.dup("x0");
                        self.add();
                    }
                }
                self.dupn(1);
                self.mstore(32 * (4 * c + j));
                let tn = format!("t{j}");
                if c == 0 {
                    self.set(&tn);
                } else {
                    self.dup(&tn);
                    self.add();
                    self.replace(&tn);
                }
            }
            for n in ["x0", "x1", "x2", "x3", "t01", "t23", "t01123", "t01233"] {
                self.kill(n);
            }
        }
        for i in 0..16u64 {
            if reduce {
                self.push(P);
            }
            self.mload(32 * i);
            self.dup(&format!("t{}", i % 4));
            self.add();
            if reduce {
                self.op(0x06, 2);
            }
            self.mstore(32 * i);
        }
        for n in ["t0", "t1", "t2", "t3"] {
            self.kill(n);
        }
    }

    /// Partial round. With inputs < B: sum < 16B, outputs < 2^31.1 B; reducing every 5 rounds keeps every MUL
    /// input below 2^225 (inputs start below 2^64).
    fn partial(&mut self, rc: u32, diag: &[u64], reduce: bool) {
        self.push(P);
        self.push(rc as u64);
        self.mload(0);
        self.op(0x08, 3);
        self.cube();
        self.set("x");
        self.dup("x");
        for i in 1..16u64 {
            self.mload(32 * i);
            self.add();
        }
        self.set("sm");
        for i in 0..16usize {
            if reduce {
                self.push(P);
            }
            if i == 0 {
                self.dup("x");
            } else {
                self.mload(32 * i as u64);
            }
            if diag[i] != 1 {
                self.push(diag[i]);
                self.op(0x02, 2);
            }
            self.dup("sm");
            self.add();
            if reduce {
                self.op(0x06, 2);
            }
            self.mstore(32 * i as u64);
        }
        self.kill("sm");
        self.kill("x");
    }
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let mut diag = Vec::new();
    for i in 0..16 {
        let mut s = [F::ZERO; 16];
        s[i] = F::ONE;
        GenericPoseidon2LinearLayersKoalaBear::internal_linear_layer(&mut s);
        diag.push((s[i].as_canonical_u32() as u64 + P - 1) % P);
        for j in 0..16 {
            if j != i {
                assert_eq!(s[j], F::ONE);
            }
        }
    }
    let mut asm = Asm { code: vec![], st: vec![], max_depth: 0 };
    asm.push(512);
    asm.push(0);
    asm.push(0);
    asm.emit(0x37);
    asm.st.clear();
    asm.full(None, false);
    for r in KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL.iter() {
        let rc: [u32; 16] = core::array::from_fn(|i| r[i].as_canonical_u32());
        asm.full(Some(&rc), false);
    }
    for (k, c) in KOALABEAR_POSEIDON2_RC_16_INTERNAL.iter().enumerate() {
        asm.partial(c.as_canonical_u32(), &diag, k % 5 == 4);
    }
    let n_final = KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL.len();
    for (k, r) in KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL.iter().enumerate() {
        let rc: [u32; 16] = core::array::from_fn(|i| r[i].as_canonical_u32());
        asm.full(Some(&rc), k + 1 == n_final);
    }
    assert!(asm.st.is_empty(), "stack not clean");
    asm.push(512);
    asm.push(0);
    asm.emit(0xf3);
    let code = asm.code;
    let hex: String = code.iter().map(|b| format!("{b:02x}")).collect();
    std::fs::write(&a[1], &hex).unwrap();
    let h = pq_pool_circuit::evm::keccak(&code);
    let hh: String = h.iter().map(|b| format!("{b:02x}")).collect();
    let sol = format!(
        "// SPDX-License-Identifier: MIT\n// Generated by provers/pq-pool-circuit/examples/gen_p2code.rs. Do not edit.\npragma solidity ^0.8.24;\n\n/// @notice Code hash and size of the raw-bytecode Poseidon2 permutation (KoalaBear, width 16): calldata is 16\n/// words (each < 2^64), the return data is the 16 permuted words, canonical. Runtime: test/fixtures/pq-pool/p2code.hex.\nlibrary PoolPoseidon2Code {{\n    bytes32 internal constant CODEHASH = 0x{hh};\n    uint256 internal constant CODESIZE = {};\n}}\n",
        code.len()
    );
    std::fs::write(&a[2], sol).unwrap();
    println!("p2code bytes {} max stack {}", code.len(), asm.max_depth);
}
