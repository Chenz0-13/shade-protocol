//! EVM verifier support for the pool circuit.
//!
//! - encode(): flattens a Plonky3 proof into the calldata layout the Solidity verifier reads;
//! - Program: the AIR constraints compiled (Plonky3 symbolic builder, CSE, register reuse) into a small
//!   register-machine program that the Solidity verifier interprets at the out-of-domain point;
//! - verify(): a reference verifier over the encoded bytes that mirrors the Solidity code step by step.
//!   It never calls the Plonky3 verifier (only keccak and field arithmetic), so passing here pins the
//!   Fiat-Shamir transcript, the domains and the FRI folding the Solidity port must reproduce.

use std::collections::HashMap;
use std::sync::Arc;

use p3_air::symbolic::{AirLayout, BaseEntry, BaseLeaf, SymbolicExpr, SymbolicExpression, get_symbolic_constraints};
use p3_field::{BasedVectorSpace, Field, PrimeCharacteristicRing, PrimeField32, TwoAdicField};
use p3_keccak::Keccak256Hash;
use p3_symmetric::CryptographicHasher;

use crate::config::{EF, Proof};
use crate::*;

pub const LOG_BLOWUP: usize = 7;
pub const NUM_QUERIES: usize = 22;
pub const QUERY_POW_BITS: usize = 28;
pub const NUM_CHUNKS: usize = 2;
pub const OPEN_EXT: usize = 2 * WIDTH + NUM_CHUNKS * 5;
pub const OPEN_BYTES: usize = OPEN_EXT * 20;
pub const MIN_LOG_N: usize = 10;
pub const MAX_LOG_N: usize = 15;
pub const PARAMS: config::Params = config::Params { log_blowup: LOG_BLOWUP, queries: NUM_QUERIES, pow: QUERY_POW_BITS, arity: 3, cap: 0, final_poly: LOG_FINAL };
/// Final FRI polynomial: 2^LOG_FINAL coefficients (two fewer arity-8 rounds than folding to a constant).
pub const LOG_FINAL: usize = 6;

/// FRI folding schedule: arity 8 rounds, remainder last, down to the final polynomial (matches Plonky3's
/// fold_schedule for one input height).
pub fn schedule(log_n: usize) -> Vec<usize> {
    let mut v = Vec::new();
    let mut r = log_n - LOG_FINAL;
    while r > 0 {
        let a = r.min(3);
        v.push(a);
        r -= a;
    }
    v
}

/// Fiat-Shamir domain separators (constant per trace size), captured from the Plonky3 transcript.
pub struct Seps {
    pub sep0: Vec<u8>,
    pub sep_pcs: Vec<u8>,
    pub sep_fri: Vec<u8>,
}
pub fn seps(log_n: usize) -> Option<Seps> {
    let t = include_str!("../results/evm-seps.txt");
    let unhex = |s: &str| (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect::<Vec<u8>>();
    t.lines().find_map(|l| {
        let p: Vec<&str> = l.split(' ').collect();
        (p[0].parse::<usize>().ok()? == log_n).then(|| Seps { sep0: unhex(p[1]), sep_pcs: unhex(p[2]), sep_fri: unhex(p[3]) })
    })
}

pub fn keccak(b: &[u8]) -> [u8; 32] {
    Keccak256Hash.hash_slice(b)
}
fn mont(x: F) -> [u8; 4] {
    x.to_unique_u32().to_le_bytes()
}
fn ef_coeffs(e: &EF) -> &[F] {
    <EF as BasedVectorSpace<F>>::as_basis_coefficients_slice(e)
}
fn ef_bytes(e: &EF) -> Vec<u8> {
    ef_coeffs(e).iter().flat_map(|&c| mont(c)).collect()
}
fn rinv() -> F {
    F::from_u64((1u64 << 32) % F::ORDER_U32 as u64).inverse()
}
pub fn reverse_bits(x: usize, bits: usize) -> usize {
    if bits == 0 { 0 } else { x.reverse_bits() >> (usize::BITS as usize - bits) }
}

// ---------------------------------------------------------------- encoding

fn cap_root<T: serde::Serialize>(c: &T) -> Vec<u8> {
    let v = postcard::to_allocvec(c).unwrap();
    v[v.len() - 32..].to_vec()
}

/// Calldata layout (field elements are 4-byte little-endian Montgomery words, as the transcript hashes them):
/// u8 log_n | trace root | quotient root | opened values (2W+10 ext) | R FRI roots | final poly (2^LOG_FINAL ext) |
/// query PoW witness | per query: trace row (W), quotient row (10), per round (arity-1) sibling ext values |
/// Merkle streams for trace, quotient, FRI rounds: u16 BE count + count digests.
pub fn encode(proof: &Proof) -> Vec<u8> {
    let mut o = vec![proof.degree_bits as u8];
    o.extend(cap_root(&proof.commitments.trace));
    o.extend(cap_root(&proof.commitments.quotient_chunks));
    let ov = &proof.opened_values;
    for e in ov.trace_local.iter().chain(ov.trace_next.as_ref().unwrap()).chain(ov.quotient_chunks.iter().flatten()) {
        o.extend(ef_bytes(e));
    }
    let fp = &proof.opening_proof;
    for c in &fp.commit_phase_commits {
        o.extend(cap_root(c));
    }
    assert_eq!(fp.final_poly.len(), 1 << LOG_FINAL);
    for c in &fp.final_poly {
        o.extend(ef_bytes(c));
    }
    o.extend(mont(fp.query_pow_witness));
    for q in 0..NUM_QUERIES {
        for b in &fp.input_openings {
            for m in &b.opened_values[q] {
                for &x in m {
                    o.extend(mont(x));
                }
            }
        }
        for r in &fp.commit_phase_openings {
            for e in &r.sibling_values[q] {
                o.extend(ef_bytes(e));
            }
        }
    }
    let streams: Vec<&Vec<[u8; 32]>> = fp
        .input_openings
        .iter()
        .map(|b| &b.opening_proof.sibling_hashes)
        .chain(fp.commit_phase_openings.iter().map(|r| &r.opening_proof.sibling_hashes))
        .collect();
    for s in streams {
        o.extend((s.len() as u16).to_be_bytes());
        for d in s {
            o.extend(d);
        }
    }
    o
}

// ---------------------------------------------------------------- constraint program

pub const OP_ADD: u8 = 0;
pub const OP_SUB: u8 = 1;
pub const OP_MUL: u8 = 2;
pub const OP_MULB: u8 = 3;
pub const OP_NEG: u8 = 4;
pub const OP_ACC: u8 = 5;

/// Register file: [0,W) local row, [W,2W) next row, then public values, periodic values, is_first_row,
/// is_last_row, is_transition, then the constant pool, then temporaries (reused).
pub struct Program {
    pub consts: Vec<F>,
    pub code: Vec<[u16; 4]>,
    pub n_regs: usize,
    pub n_constraints: usize,
}
pub const R_PV: usize = 2 * WIDTH;
pub const R_PER: usize = R_PV + NUM_PV;
pub const R_SEL: usize = R_PER + NUM_SEL;
pub const R_CONST: usize = R_SEL + 3;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
enum Node {
    In(usize),
    K(u32),
    Add(usize, usize),
    Sub(usize, usize),
    Mul(usize, usize),
    Neg(usize),
}

struct Builder {
    nodes: Vec<Node>,
    index: HashMap<Node, usize>,
    memo: HashMap<*const SymbolicExpression<F>, usize>,
}
impl Builder {
    fn k(&self, id: usize) -> Option<F> {
        if let Node::K(v) = self.nodes[id] { Some(F::from_u32(v)) } else { None }
    }
    fn mk(&mut self, n: Node) -> usize {
        let n = match n {
            Node::Add(a, b) if a > b => Node::Add(b, a),
            Node::Mul(a, b) if a > b => Node::Mul(b, a),
            x => x,
        };
        // Constant folding and identities.
        let folded = match n {
            Node::Add(a, b) => match (self.k(a), self.k(b)) {
                (Some(x), Some(y)) => Some(Node::K((x + y).as_canonical_u32())),
                (Some(x), None) if x.is_zero() => return b,
                (None, Some(y)) if y.is_zero() => return a,
                _ => None,
            },
            Node::Sub(a, b) => match (self.k(a), self.k(b)) {
                (Some(x), Some(y)) => Some(Node::K((x - y).as_canonical_u32())),
                (None, Some(y)) if y.is_zero() => return a,
                (Some(x), None) if x.is_zero() => Some(Node::Neg(b)),
                _ if a == b => Some(Node::K(0)),
                _ => None,
            },
            Node::Mul(a, b) => match (self.k(a), self.k(b)) {
                (Some(x), Some(y)) => Some(Node::K((x * y).as_canonical_u32())),
                (Some(x), None) if x.is_zero() => Some(Node::K(0)),
                (None, Some(y)) if y.is_zero() => Some(Node::K(0)),
                (Some(x), None) if x.is_one() => return b,
                (None, Some(y)) if y.is_one() => return a,
                _ => None,
            },
            Node::Neg(a) => self.k(a).map(|x| Node::K((-x).as_canonical_u32())),
            _ => None,
        };
        let n = folded.unwrap_or(n);
        if let Some(&id) = self.index.get(&n) {
            return id;
        }
        self.nodes.push(n);
        self.index.insert(n, self.nodes.len() - 1);
        self.nodes.len() - 1
    }
    fn expr(&mut self, e: &Arc<SymbolicExpression<F>>) -> usize {
        let key = Arc::as_ptr(e);
        if let Some(&id) = self.memo.get(&key) {
            return id;
        }
        let id = self.expr_ref(e);
        self.memo.insert(key, id);
        id
    }
    fn expr_ref(&mut self, e: &SymbolicExpression<F>) -> usize {
        match e {
            SymbolicExpr::Leaf(l) => match l {
                BaseLeaf::Variable(v) => match v.entry {
                    BaseEntry::Main { offset } => self.mk(Node::In(offset * WIDTH + v.index)),
                    BaseEntry::Public => self.mk(Node::In(R_PV + v.index)),
                    BaseEntry::Periodic => self.mk(Node::In(R_PER + v.index)),
                    BaseEntry::Preprocessed { .. } => panic!("no preprocessed columns"),
                },
                BaseLeaf::IsFirstRow => self.mk(Node::In(R_SEL)),
                BaseLeaf::IsLastRow => self.mk(Node::In(R_SEL + 1)),
                BaseLeaf::IsTransition => self.mk(Node::In(R_SEL + 2)),
                BaseLeaf::Constant(c) => self.mk(Node::K(c.as_canonical_u32())),
            },
            SymbolicExpr::Add { x, y, .. } => {
                let (a, b) = (self.expr(x), self.expr(y));
                self.mk(Node::Add(a, b))
            }
            SymbolicExpr::Sub { x, y, .. } => {
                let (a, b) = (self.expr(x), self.expr(y));
                self.mk(Node::Sub(a, b))
            }
            SymbolicExpr::Mul { x, y, .. } => {
                let (a, b) = (self.expr(x), self.expr(y));
                self.mk(Node::Mul(a, b))
            }
            SymbolicExpr::Neg { x, .. } => {
                let a = self.expr(x);
                self.mk(Node::Neg(a))
            }
        }
    }
}

impl Program {
    pub fn compile() -> Self {
        let air = PoolAir::default();
        let layout = AirLayout { main_width: WIDTH, num_public_values: NUM_PV, num_periodic_columns: NUM_SEL, ..Default::default() };
        let cs = get_symbolic_constraints::<F, _>(&air, layout);
        let mut b = Builder { nodes: Vec::new(), index: HashMap::new(), memo: HashMap::new() };
        // Keep every root Arc alive while memoizing by pointer.
        let arcs: Vec<Arc<SymbolicExpression<F>>> = cs.into_iter().map(Arc::new).collect();
        let roots: Vec<usize> = arcs.iter().map(|a| b.expr(a)).collect();
        // Emission order: post-order per constraint, ACC after each root.
        let mut emitted = vec![false; b.nodes.len()];
        let mut seq: Vec<(usize, bool)> = Vec::new(); // (node, is_acc)
        fn visit(b: &Builder, id: usize, emitted: &mut Vec<bool>, seq: &mut Vec<(usize, bool)>) {
            if emitted[id] {
                return;
            }
            let mut stack = vec![(id, false)];
            while let Some((n, expanded)) = stack.pop() {
                if emitted[n] {
                    continue;
                }
                if expanded {
                    emitted[n] = true;
                    if !matches!(b.nodes[n], Node::In(_) | Node::K(_)) {
                        seq.push((n, false));
                    }
                    continue;
                }
                stack.push((n, true));
                match b.nodes[n] {
                    Node::Add(x, y) | Node::Sub(x, y) | Node::Mul(x, y) => {
                        stack.push((y, false));
                        stack.push((x, false));
                    }
                    Node::Neg(x) => stack.push((x, false)),
                    _ => {}
                }
            }
        }
        for &r in &roots {
            visit(&b, r, &mut emitted, &mut seq);
            seq.push((r, true));
        }
        // Constant pool.
        let mut consts: Vec<F> = Vec::new();
        let mut reg: Vec<usize> = vec![usize::MAX; b.nodes.len()];
        for (i, n) in b.nodes.iter().enumerate() {
            match *n {
                Node::In(r) => reg[i] = r,
                Node::K(v) => {
                    reg[i] = R_CONST + consts.len();
                    consts.push(F::from_u32(v));
                }
                _ => {}
            }
        }
        let temp0 = R_CONST + consts.len();
        // Liveness.
        let mut last = vec![0usize; b.nodes.len()];
        for (t, &(n, acc)) in seq.iter().enumerate() {
            if acc {
                last[n] = t;
                continue;
            }
            match b.nodes[n] {
                Node::Add(x, y) | Node::Sub(x, y) | Node::Mul(x, y) => {
                    last[x] = t;
                    last[y] = t;
                }
                Node::Neg(x) => last[x] = t,
                _ => {}
            }
        }
        let is_temp = |n: usize, b: &Builder| !matches!(b.nodes[n], Node::In(_) | Node::K(_));
        let is_base = |n: usize, b: &Builder| match b.nodes[n] {
            Node::K(_) => true,
            Node::In(r) => (R_PV..R_PER).contains(&r),
            _ => false,
        };
        let mut free: Vec<usize> = Vec::new();
        let mut n_regs = temp0;
        let mut code = Vec::new();
        for (t, &(n, acc)) in seq.iter().enumerate() {
            if acc {
                code.push([OP_ACC as u16, 0, reg[n] as u16, 0]);
                if is_temp(n, &b) && last[n] == t {
                    free.push(reg[n]);
                }
                continue;
            }
            let (op, x, y) = match b.nodes[n] {
                Node::Add(x, y) => (OP_ADD, x, y),
                Node::Sub(x, y) => (OP_SUB, x, y),
                Node::Mul(x, y) => {
                    if is_base(y, &b) {
                        (OP_MULB, x, y)
                    } else if is_base(x, &b) {
                        (OP_MULB, y, x)
                    } else {
                        (OP_MUL, x, y)
                    }
                }
                Node::Neg(x) => (OP_NEG, x, x),
                _ => unreachable!(),
            };
            // Free operands whose last use is here before allocating the destination (in-place is safe in the
            // interpreter: it reads both operands before writing).
            for o in [x, y] {
                if is_temp(o, &b) && last[o] == t && !free.contains(&reg[o]) {
                    free.push(reg[o]);
                }
            }
            let d = free.pop().unwrap_or_else(|| {
                n_regs += 1;
                n_regs - 1
            });
            reg[n] = d;
            code.push([op as u16, d as u16, reg[x] as u16, reg[y] as u16]);
        }
        assert!(n_regs < u16::MAX as usize);
        Program { consts, code, n_regs, n_constraints: roots.len() }
    }

    pub fn eval(&self, local: &[EF], next: &[EF], pv: &[F], periodic: &[EF], sels: [EF; 3], alpha: EF) -> EF {
        let mut r = vec![EF::ZERO; self.n_regs];
        r[..WIDTH].copy_from_slice(local);
        r[WIDTH..2 * WIDTH].copy_from_slice(next);
        for (i, &v) in pv.iter().enumerate() {
            r[R_PV + i] = EF::from(v);
        }
        r[R_PER..R_PER + NUM_SEL].copy_from_slice(periodic);
        r[R_SEL..R_SEL + 3].copy_from_slice(&sels);
        for (i, &k) in self.consts.iter().enumerate() {
            r[R_CONST + i] = EF::from(k);
        }
        let mut acc = EF::ZERO;
        for &[op, d, a, b] in &self.code {
            let (a, b) = (r[a as usize], r[b as usize]);
            let v = match op as u8 {
                OP_ADD => a + b,
                OP_SUB => a - b,
                OP_MUL => a * b,
                OP_MULB => a * ef_coeffs(&b)[0],
                OP_NEG => -a,
                OP_ACC => {
                    acc = acc * alpha + a;
                    continue;
                }
                _ => unreachable!(),
            };
            r[d as usize] = v;
        }
        acc
    }
}

// ---------------------------------------------------------------- reference verifier

struct Reader<'a> {
    b: &'a [u8],
    p: usize,
}
impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.p + n > self.b.len() {
            return Err("short proof".into());
        }
        self.p += n;
        Ok(&self.b[self.p - n..self.p])
    }
    fn f(&mut self, ri: F) -> Result<F, String> {
        let w = u32::from_le_bytes(self.take(4)?.try_into().unwrap());
        if w >= F::ORDER_U32 {
            return Err("non-canonical word".into());
        }
        Ok(F::from_u32(w) * ri)
    }
    fn ef(&mut self, ri: F) -> Result<EF, String> {
        let c: Vec<F> = (0..5).map(|_| self.f(ri)).collect::<Result<_, _>>()?;
        Ok(EF::from_basis_coefficients_fn(|i| c[i]))
    }
}

struct Transcript {
    input: Vec<u8>,
    out: Vec<u8>,
}
impl Transcript {
    fn observe(&mut self, b: &[u8]) {
        if !b.is_empty() {
            self.out.clear();
            self.input.extend_from_slice(b);
        }
    }
    fn byte(&mut self) -> u8 {
        if self.out.is_empty() {
            let h = keccak(&self.input);
            self.input = h.to_vec();
            self.out = h.to_vec();
        }
        self.out.pop().unwrap()
    }
    fn u32(&mut self) -> u32 {
        u32::from_le_bytes([self.byte(), self.byte(), self.byte(), self.byte()])
    }
    fn f(&mut self) -> F {
        loop {
            let v = self.u32() & 0x7fff_ffff;
            if v < F::ORDER_U32 {
                return F::from_u32(v);
            }
        }
    }
    fn ef(&mut self) -> EF {
        let c: Vec<F> = (0..5).map(|_| self.f()).collect();
        EF::from_basis_coefficients_fn(|i| c[i])
    }
}

fn ifft4(y: [EF; 4], root_inv: F) -> [EF; 4] {
    let [y0, y2, y1, y3] = y;
    let a0 = y0 + y2;
    let a1 = y0 - y2;
    let a2 = y1 + y3;
    let a3 = (y1 - y3) * root_inv;
    [a0 + a2, a1 + a3, a0 - a2, a1 - a3]
}

pub fn fold_row(index: usize, log_height: usize, log_arity: usize, beta: EF, e: &[EF]) -> EF {
    let g = F::two_adic_generator(log_height + log_arity);
    let power = reverse_bits(index, log_height) as u64;
    match log_arity {
        1 => {
            let start = g.exp_u64(power);
            (e[0] + e[1]).halve() + (e[0] - e[1]) * beta * start.double().inverse()
        }
        2 => {
            let sinv = g.exp_u64((1u64 << (log_height + 2)) - power);
            let c = ifft4([e[0], e[1], e[2], e[3]], -F::two_adic_generator(2));
            let x = beta * sinv;
            (((c[3] * x + c[2]) * x + c[1]) * x + c[0]) * F::ONE.halve().halve()
        }
        3 => {
            let sinv = g.exp_u64((1u64 << (log_height + 3)) - power);
            let root = F::two_adic_generator(3);
            let rs = root.square();
            let fri = -rs;
            let b = ifft4([e[0], e[1], e[2], e[3]], fri);
            let b2 = ifft4([e[4], e[5], e[6], e[7]], fri);
            let t1 = b2[1] * -(rs * root);
            let t2 = b2[2] * fri;
            let t3 = b2[3] * -root;
            let c = [b[0] + b2[0], b[1] + t1, b[2] + t2, b[3] + t3, b[0] - b2[0], b[1] - t1, b[2] - t2, b[3] - t3];
            let x = beta * sinv;
            let mut acc = c[7];
            for k in (0..7).rev() {
                acc = acc * x + c[k];
            }
            acc * F::ONE.halve().halve().halve()
        }
        _ => unreachable!(),
    }
}

/// Binary Merkle multiproof check: leaves (index, digest) in any order, siblings consumed level by level in
/// ascending index order (Plonky3's pruned-path order).
pub fn merkle_multi(root: &[u8], depth: usize, mut leaves: Vec<(usize, [u8; 32])>, stream: &[[u8; 32]]) -> Result<(), String> {
    leaves.sort_by_key(|l| l.0);
    let mut nodes: Vec<(usize, [u8; 32])> = Vec::new();
    for (i, h) in leaves {
        if let Some(last) = nodes.last() {
            if last.0 == i {
                if last.1 != h {
                    return Err("inconsistent duplicate leaf".into());
                }
                continue;
            }
        }
        nodes.push((i, h));
    }
    let mut s = stream.iter();
    let c = |a: &[u8; 32], b: &[u8; 32]| {
        let mut x = [0u8; 64];
        x[..32].copy_from_slice(a);
        x[32..].copy_from_slice(b);
        keccak(&x)
    };
    for _ in 0..depth {
        let mut next = Vec::with_capacity(nodes.len());
        let mut i = 0;
        while i < nodes.len() {
            let (idx, h) = nodes[i];
            if idx & 1 == 0 && i + 1 < nodes.len() && nodes[i + 1].0 == idx + 1 {
                next.push((idx >> 1, c(&h, &nodes[i + 1].1)));
                i += 2;
            } else {
                let sib = s.next().ok_or("merkle stream short")?;
                next.push((idx >> 1, if idx & 1 == 0 { c(&h, sib) } else { c(sib, &h) }));
                i += 1;
            }
        }
        nodes = next;
    }
    if s.next().is_some() {
        return Err("merkle stream long".into());
    }
    if nodes.len() != 1 || nodes[0].1[..] != root[..] {
        return Err("merkle root mismatch".into());
    }
    Ok(())
}

pub fn periodic_values(zeta: EF, log_n: usize) -> Vec<EF> {
    let table = periodic_table();
    let log_p = BLOCK.trailing_zeros() as usize;
    let y = zeta.exp_power_of_2(log_n - log_p);
    let h = F::two_adic_generator(log_p);
    let scale = (y.exp_power_of_2(log_p) - EF::ONE) * F::from_usize(BLOCK).inverse();
    let mut hp = F::ONE;
    let mut w = Vec::with_capacity(BLOCK);
    for _ in 0..BLOCK {
        w.push(scale * hp * (y - hp).inverse());
        hp *= h;
    }
    table.iter().map(|col| col.iter().zip(&w).filter(|(c, _)| !c.is_zero()).map(|(&c, &wi)| wi * c).sum()).collect()
}

pub fn verify(bytes: &[u8], pv: &[F], prog: &Program) -> Result<(), String> {
    let ri = rinv();
    let mut rd = Reader { b: bytes, p: 0 };
    let log_n = rd.take(1)?[0] as usize;
    if !(MIN_LOG_N..=MAX_LOG_N).contains(&log_n) {
        return Err("unsupported size".into());
    }
    if pv.len() != NUM_PV {
        return Err("pv length".into());
    }
    let sp = seps(log_n).ok_or("no separators")?;
    let n = 1usize << log_n;
    let log_h = log_n + LOG_BLOWUP;
    let sched = schedule(log_n);
    let trace_root = rd.take(32)?;
    let quot_root = rd.take(32)?;
    let open_start = rd.p;
    let opened: Vec<EF> = (0..OPEN_EXT).map(|_| rd.ef(ri)).collect::<Result<_, _>>()?;
    let open_bytes = &bytes[open_start..rd.p];
    let fri_roots: Vec<&[u8]> = sched.iter().map(|_| rd.take(32)).collect::<Result<_, _>>()?;
    let fp_start = rd.p;
    let final_poly: Vec<EF> = (0..1usize << LOG_FINAL).map(|_| rd.ef(ri)).collect::<Result<_, _>>()?;
    let fp_bytes = &bytes[fp_start..rd.p];
    let pow_bytes = rd.take(4)?;
    if u32::from_le_bytes(pow_bytes.try_into().unwrap()) >= F::ORDER_U32 {
        return Err("pow witness".into());
    }

    // Transcript.
    let mut tr = Transcript { input: Vec::new(), out: Vec::new() };
    tr.observe(&sp.sep0);
    tr.observe(trace_root);
    let pvb: Vec<u8> = pv.iter().flat_map(|&x| mont(x)).collect();
    tr.observe(&pvb);
    let alpha = tr.ef();
    tr.observe(quot_root);
    let zeta = tr.ef();
    tr.observe(&sp.sep_pcs);
    tr.observe(open_bytes);
    let fri_alpha = tr.ef();
    tr.observe(&sp.sep_fri);
    let mut betas = Vec::new();
    for r in &fri_roots {
        tr.observe(r);
        betas.push(tr.ef());
    }
    tr.observe(fp_bytes);
    tr.byte();
    tr.observe(pow_bytes);
    if tr.u32() & ((1 << QUERY_POW_BITS) - 1) != 0 {
        return Err("query pow".into());
    }
    let indices: Vec<usize> = (0..NUM_QUERIES).map(|_| (tr.u32() & ((1u32 << log_h) - 1)) as usize).collect();

    // Out-of-domain constraint check.
    let (local, rest) = opened.split_at(WIDTH);
    let (next, chunks) = rest.split_at(WIDTH);
    let g = F::two_adic_generator(log_n);
    let ginv = g.inverse();
    let z_h = zeta.exp_power_of_2(log_n) - EF::ONE;
    let sels = [z_h * (zeta - EF::ONE).inverse(), z_h * (zeta - ginv).inverse(), zeta - ginv];
    let per = periodic_values(zeta, log_n);
    let folded = prog.eval(local, next, pv, &per, sels, alpha);
    let s0 = F::GENERATOR;
    let s1 = F::GENERATOR * F::two_adic_generator(log_n + 1);
    let zv = |s: F, x: EF| (x * s.inverse()).exp_power_of_2(log_n) - EF::ONE;
    let zps = [zv(s1, zeta) * zv(s1, EF::from(s0)).inverse(), zv(s0, zeta) * zv(s0, EF::from(s1)).inverse()];
    let mut quotient = EF::ZERO;
    for (i, z) in zps.iter().enumerate() {
        let mut c = EF::ZERO;
        for k in 0..5 {
            c += chunks[5 * i + k] * <EF as BasedVectorSpace<F>>::ith_basis_element(k).unwrap();
        }
        quotient += *z * c;
    }
    if folded * z_h.inverse() != quotient {
        return Err("ood constraint mismatch".into());
    }
    let _ = n;

    // FRI: reduced openings, folding, Merkle checks.
    let zeta_next = zeta * g;
    let apow: Vec<EF> = fri_alpha.powers().take(OPEN_EXT).collect();
    let dot = |off: usize, v: &[EF]| -> EF { v.iter().enumerate().map(|(k, &x)| apow[off + k] * x).sum() };
    let sz_t = dot(0, local);
    let sz_n = dot(WIDTH, next);
    let sz_q = dot(2 * WIDTH, chunks);
    let mut trace_leaves = Vec::new();
    let mut quot_leaves = Vec::new();
    let mut fri_leaves: Vec<Vec<(usize, [u8; 32])>> = vec![Vec::new(); sched.len()];
    let wgen = F::two_adic_generator(log_h);
    for &idx in &indices {
        let row_start = rd.p;
        let row: Vec<F> = (0..WIDTH).map(|_| rd.f(ri)).collect::<Result<_, _>>()?;
        trace_leaves.push((idx, keccak(&bytes[row_start..rd.p])));
        let q_start = rd.p;
        let qrow: Vec<F> = (0..10).map(|_| rd.f(ri)).collect::<Result<_, _>>()?;
        quot_leaves.push((idx, keccak(&bytes[q_start..rd.p])));
        let x = F::GENERATOR * wgen.exp_u64(reverse_bits(idx, log_h) as u64);
        let sx_t: EF = row.iter().enumerate().map(|(k, &v)| apow[k] * v).sum();
        let sx_n: EF = row.iter().enumerate().map(|(k, &v)| apow[WIDTH + k] * v).sum();
        let sx_q: EF = qrow.iter().enumerate().map(|(k, &v)| apow[2 * WIDTH + k] * v).sum();
        let mut folded = (sz_t - sx_t + sz_q - sx_q) * (zeta - x).inverse() + (sz_n - sx_n) * (zeta_next - x).inverse();
        let mut i = idx;
        let mut lh = log_h;
        for (r, &a) in sched.iter().enumerate() {
            let ar = 1usize << a;
            let pos = i % ar;
            let mut evals = Vec::with_capacity(ar);
            let sib_start = rd.p;
            let sibs: Vec<EF> = (0..ar - 1).map(|_| rd.ef(ri)).collect::<Result<_, _>>()?;
            let _ = sib_start;
            let mut si = sibs.into_iter();
            for j in 0..ar {
                evals.push(if j == pos { folded } else { si.next().unwrap() });
            }
            i >>= a;
            lh -= a;
            folded = fold_row(i, lh, a, betas[r], &evals);
            let leaf: Vec<u8> = evals.iter().flat_map(ef_bytes).collect();
            fri_leaves[r].push((i, keccak(&leaf)));
        }
        // final polynomial at x = gen(lf)^rev(i, lf), lf = log_blowup + LOG_FINAL (Plonky3: unshifted domain)
        let lf = LOG_BLOWUP + LOG_FINAL;
        let xf = F::two_adic_generator(lf).exp_u64(reverse_bits(i, lf) as u64);
        let fe = final_poly.iter().rev().fold(EF::ZERO, |acc, &c| acc * xf + c);
        if folded != fe {
            return Err("fri final mismatch".into());
        }
    }
    let stream = |rd: &mut Reader| -> Result<Vec<[u8; 32]>, String> {
        let c = u16::from_be_bytes(rd.take(2)?.try_into().unwrap()) as usize;
        (0..c).map(|_| Ok(rd.take(32)?.try_into().unwrap())).collect()
    };
    let st = stream(&mut rd)?;
    merkle_multi(trace_root, log_h, trace_leaves, &st)?;
    let sq = stream(&mut rd)?;
    merkle_multi(quot_root, log_h, quot_leaves, &sq)?;
    let mut lh = log_h;
    for (r, &a) in sched.iter().enumerate() {
        lh -= a;
        let s = stream(&mut rd)?;
        merkle_multi(fri_roots[r], lh, std::mem::take(&mut fri_leaves[r]), &s)?;
    }
    if rd.p != bytes.len() {
        return Err("trailing bytes".into());
    }
    Ok(())
}
