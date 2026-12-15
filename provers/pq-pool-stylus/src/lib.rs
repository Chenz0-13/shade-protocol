#![cfg_attr(target_arch = "wasm32", no_std)]
//! Stylus verifier for the pool-v2 batch circuit.
//!
//! Same calldata as PoolStarkVerifier.sol: verifyBatch(bytes proof, uint256[25] pv), the same proof
//! encoding (provers/pq-pool-circuit/src/evm.rs::encode) and the same embedded data (program.hex and
//! tables.hex, the runtime code of the Solidity verifier's data contracts). The steps mirror the reference
//! verifier evm::verify: Keccak transcript, out-of-domain check through the constraint program, FRI
//! (blowup 128, 22 queries, 28-bit query grinding, arity-8 folds, 64-coefficient final polynomial) and
//! Keccak Merkle multiproofs. On Stylus Keccak is the native_keccak256 host call.
//! Returns abi bool true, or reverts with a short reason string.

extern crate alloc;

use alloc::vec;
use alloc::vec::Vec;

use p3_field::extension::QuinticTrinomialExtensionField;
use p3_field::{BasedVectorSpace, Field, PrimeCharacteristicRing, PrimeField32, TwoAdicField};
use p3_koala_bear::KoalaBear;

pub type F = KoalaBear;
pub type EF = QuinticTrinomialExtensionField<F>;

include!(concat!(env!("OUT_DIR"), "/consts.rs"));
static PROGRAM: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/program.bin"));
static TABLES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/tables.bin"));

pub const LOG_BLOWUP: usize = 7;
pub const NUM_QUERIES: usize = 22;
pub const QUERY_POW_BITS: usize = 28;
pub const LOG_FINAL: usize = 6;
pub const NUM_CHUNKS: usize = 2;
pub const OPEN_EXT: usize = 2 * WIDTH + NUM_CHUNKS * 5;
pub const MIN_LOG_N: usize = 10;
pub const MAX_LOG_N: usize = 15;
pub const BLOCK: usize = 1024;
/// verifyBatch(bytes,uint256[25])
pub const SELECTOR: [u8; 4] = [0xd4, 0x20, 0x6b, 0x65];

pub type Res<T> = Result<T, &'static str>;

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "vm_hooks")]
unsafe extern "C" {
    fn native_keccak256(bytes: *const u8, len: usize, output: *mut u8);
}

#[inline]
pub fn keccak(b: &[u8]) -> [u8; 32] {
    #[cfg(target_arch = "wasm32")]
    {
        let mut out = [0u8; 32];
        unsafe { native_keccak256(b.as_ptr(), b.len(), out.as_mut_ptr()) };
        out
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        use p3_symmetric::CryptographicHasher;
        p3_keccak::Keccak256Hash.hash_slice(b)
    }
}

fn mont(x: F) -> [u8; 4] {
    x.to_unique_u32().to_le_bytes()
}
fn ef_coeffs(e: &EF) -> &[F] {
    <EF as BasedVectorSpace<F>>::as_basis_coefficients_slice(e)
}
fn rinv() -> F {
    F::from_u64((1u64 << 32) % F::ORDER_U32 as u64).inverse()
}
fn reverse_bits(x: usize, bits: usize) -> usize {
    if bits == 0 { 0 } else { x.reverse_bits() >> (usize::BITS as usize - bits) }
}
fn schedule(log_n: usize) -> Vec<usize> {
    let mut v = Vec::new();
    let mut r = log_n - LOG_FINAL;
    while r > 0 {
        let a = r.min(3);
        v.push(a);
        r -= a;
    }
    v
}
fn be32(b: &[u8]) -> u32 {
    u32::from_be_bytes([b[0], b[1], b[2], b[3]])
}

struct Reader<'a> {
    b: &'a [u8],
    p: usize,
    ri: F,
}
impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Res<&'a [u8]> {
        if self.p + n > self.b.len() {
            return Err("short proof");
        }
        self.p += n;
        Ok(&self.b[self.p - n..self.p])
    }
    fn f(&mut self) -> Res<F> {
        let t = self.take(4)?;
        let w = u32::from_le_bytes([t[0], t[1], t[2], t[3]]);
        if w >= F::ORDER_U32 {
            return Err("non-canonical word");
        }
        Ok(F::from_u32(w) * self.ri)
    }
    fn ef(&mut self) -> Res<EF> {
        let c = [self.f()?, self.f()?, self.f()?, self.f()?, self.f()?];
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
            self.input.clear();
            self.input.extend_from_slice(&h);
            self.out.extend_from_slice(&h);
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
        let c = [self.f(), self.f(), self.f(), self.f(), self.f()];
        EF::from_basis_coefficients_fn(|i| c[i])
    }
}

fn batch_inverse(v: &mut [EF]) {
    let mut acc = EF::ONE;
    let mut pre = Vec::with_capacity(v.len());
    for x in v.iter() {
        pre.push(acc);
        acc *= *x;
    }
    let mut inv = acc.inverse();
    for i in (0..v.len()).rev() {
        let t = v[i];
        v[i] = inv * pre[i];
        inv *= t;
    }
}

/// Constraint program at the out-of-domain point (same interpreter as the Solidity verifier).
fn eval_program(local: &[EF], next: &[EF], pv: &[F], periodic: &[EF], sels: [EF; 3], alpha: EF) -> EF {
    let mut r = vec![EF::ZERO; N_REGS];
    r[..WIDTH].copy_from_slice(local);
    r[WIDTH..2 * WIDTH].copy_from_slice(next);
    for (i, &v) in pv.iter().enumerate() {
        r[R_PV + i] = EF::from(v);
    }
    r[R_PER..R_PER + NUM_SEL].copy_from_slice(periodic);
    r[R_SEL..R_SEL + 3].copy_from_slice(&sels);
    for i in 0..N_CONSTS {
        r[R_CONST + i] = EF::from(F::from_u32(be32(&TABLES[4 * i..])));
    }
    let mut acc = EF::ZERO;
    for op in PROGRAM.chunks_exact(5) {
        let w = ((op[0] as u64) << 32) | ((op[1] as u64) << 24) | ((op[2] as u64) << 16) | ((op[3] as u64) << 8) | op[4] as u64;
        let (o, d, a, b) = ((w >> 36) as u8, ((w >> 24) & 0xfff) as usize, ((w >> 12) & 0xfff) as usize, (w & 0xfff) as usize);
        let (x, y) = (r[a], r[b]);
        let v = match o {
            0 => x + y,
            1 => x - y,
            2 => x * y,
            3 => x * ef_coeffs(&y)[0],
            4 => -x,
            _ => {
                acc = acc * alpha + x;
                continue;
            }
        };
        r[d] = v;
    }
    acc
}

/// Periodic columns at zeta from the sparse entries (row 10 | col 6 | log2 value 5 bits).
fn periodic_values(zeta: EF, log_n: usize) -> Vec<EF> {
    let log_p = BLOCK.trailing_zeros() as usize;
    let y = zeta.exp_power_of_2(log_n - log_p);
    let h = F::two_adic_generator(log_p);
    let scale = (y.exp_power_of_2(log_p) - EF::ONE) * F::from_usize(BLOCK).inverse();
    let mut hp = F::ONE;
    let mut hs = Vec::with_capacity(BLOCK);
    let mut den = Vec::with_capacity(BLOCK);
    for _ in 0..BLOCK {
        hs.push(hp);
        den.push(y - hp);
        hp *= h;
    }
    batch_inverse(&mut den);
    let w: Vec<EF> = (0..BLOCK).map(|i| scale * hs[i] * den[i]).collect();
    let mut per = vec![EF::ZERO; NUM_SEL];
    for e in TABLES[ENTRIES_OFF..ENTRIES_OFF + 3 * N_ENTRIES].chunks_exact(3) {
        let v = ((e[0] as u32) << 16) | ((e[1] as u32) << 8) | e[2] as u32;
        let (row, col, lg) = ((v >> 11) as usize, ((v >> 5) & 63) as usize, v & 31);
        per[col] += w[row] * F::from_u32(1u32 << lg);
    }
    per
}

fn ifft4(y: [EF; 4], root_inv: F) -> [EF; 4] {
    let [y0, y2, y1, y3] = y;
    let a0 = y0 + y2;
    let a1 = y0 - y2;
    let a2 = y1 + y3;
    let a3 = (y1 - y3) * root_inv;
    [a0 + a2, a1 + a3, a0 - a2, a1 - a3]
}

fn fold_row(index: usize, log_height: usize, log_arity: usize, beta: EF, e: &[EF]) -> EF {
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
        _ => {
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
    }
}

fn merkle_multi(root: &[u8], depth: usize, mut leaves: Vec<(usize, [u8; 32])>, rd: &mut Reader) -> Res<()> {
    let t = rd.take(2)?;
    let count = u16::from_be_bytes([t[0], t[1]]) as usize;
    let stream = rd.take(32 * count)?;
    leaves.sort_unstable_by_key(|l| l.0);
    let mut nodes: Vec<(usize, [u8; 32])> = Vec::with_capacity(leaves.len());
    for (i, h) in leaves {
        if let Some(last) = nodes.last() {
            if last.0 == i {
                if last.1 != h {
                    return Err("inconsistent duplicate leaf");
                }
                continue;
            }
        }
        nodes.push((i, h));
    }
    let mut s = stream.chunks_exact(32);
    let mut buf = [0u8; 64];
    let mut next = Vec::with_capacity(nodes.len());
    for _ in 0..depth {
        next.clear();
        let mut i = 0;
        while i < nodes.len() {
            let (idx, h) = nodes[i];
            if idx & 1 == 0 && i + 1 < nodes.len() && nodes[i + 1].0 == idx + 1 {
                buf[..32].copy_from_slice(&h);
                buf[32..].copy_from_slice(&nodes[i + 1].1);
                i += 2;
            } else {
                let sib = s.next().ok_or("merkle stream short")?;
                if idx & 1 == 0 {
                    buf[..32].copy_from_slice(&h);
                    buf[32..].copy_from_slice(sib);
                } else {
                    buf[..32].copy_from_slice(sib);
                    buf[32..].copy_from_slice(&h);
                }
                i += 1;
            }
            next.push((idx >> 1, keccak(&buf)));
        }
        core::mem::swap(&mut nodes, &mut next);
    }
    if s.next().is_some() {
        return Err("merkle stream long");
    }
    if nodes.len() != 1 || nodes[0].1[..] != root[..] {
        return Err("merkle root mismatch");
    }
    Ok(())
}

/// Verifies an encoded proof against 25 canonical public values.
pub fn verify(bytes: &[u8], pv: &[F; 25]) -> Res<()> {
    let mut rd = Reader { b: bytes, p: 0, ri: rinv() };
    let log_n = rd.take(1)?[0] as usize;
    if !(MIN_LOG_N..=MAX_LOG_N).contains(&log_n) {
        return Err("unsupported size");
    }
    let sp = SEPS.iter().find(|s| s.0 == log_n).ok_or("no separators")?.1;
    let log_h = log_n + LOG_BLOWUP;
    let sched = schedule(log_n);
    let trace_root = rd.take(32)?;
    let quot_root = rd.take(32)?;
    let open_start = rd.p;
    let mut opened = Vec::with_capacity(OPEN_EXT);
    for _ in 0..OPEN_EXT {
        opened.push(rd.ef()?);
    }
    let open_bytes = &bytes[open_start..rd.p];
    let mut fri_roots = Vec::with_capacity(sched.len());
    for _ in &sched {
        fri_roots.push(rd.take(32)?);
    }
    let fp_start = rd.p;
    let mut final_poly = Vec::with_capacity(1 << LOG_FINAL);
    for _ in 0..1usize << LOG_FINAL {
        final_poly.push(rd.ef()?);
    }
    let fp_bytes = &bytes[fp_start..rd.p];
    let pow_bytes = rd.take(4)?;
    if u32::from_le_bytes([pow_bytes[0], pow_bytes[1], pow_bytes[2], pow_bytes[3]]) >= F::ORDER_U32 {
        return Err("pow witness");
    }

    let mut tr = Transcript { input: Vec::with_capacity(8192), out: Vec::with_capacity(32) };
    tr.observe(&TABLES[sp[0]..sp[0] + sp[1]]);
    tr.observe(trace_root);
    let mut pvb = Vec::with_capacity(100);
    for &x in pv {
        pvb.extend_from_slice(&mont(x));
    }
    tr.observe(&pvb);
    let alpha = tr.ef();
    tr.observe(quot_root);
    let zeta = tr.ef();
    tr.observe(&TABLES[sp[2]..sp[2] + sp[3]]);
    tr.observe(open_bytes);
    let fri_alpha = tr.ef();
    tr.observe(&TABLES[sp[4]..sp[4] + sp[5]]);
    let mut betas = Vec::with_capacity(sched.len());
    for r in &fri_roots {
        tr.observe(r);
        betas.push(tr.ef());
    }
    tr.observe(fp_bytes);
    tr.byte();
    tr.observe(pow_bytes);
    if tr.u32() & ((1u32 << QUERY_POW_BITS) - 1) != 0 {
        return Err("query pow");
    }
    let mut indices = [0usize; NUM_QUERIES];
    for q in indices.iter_mut() {
        *q = (tr.u32() & ((1u32 << log_h) - 1)) as usize;
    }

    // Out-of-domain constraint check.
    let (local, rest) = opened.split_at(WIDTH);
    let (next, chunks) = rest.split_at(WIDTH);
    let g = F::two_adic_generator(log_n);
    let ginv = g.inverse();
    let z_h = zeta.exp_power_of_2(log_n) - EF::ONE;
    let mut inv3 = [zeta - EF::ONE, zeta - ginv, z_h];
    batch_inverse(&mut inv3);
    let sels = [z_h * inv3[0], z_h * inv3[1], zeta - ginv];
    let per = periodic_values(zeta, log_n);
    let folded = eval_program(local, next, pv, &per, sels, alpha);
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
    if folded * inv3[2] != quotient {
        return Err("ood constraint mismatch");
    }

    // FRI.
    let zeta_next = zeta * g;
    let apow: Vec<EF> = fri_alpha.powers().take(OPEN_EXT).collect();
    let dot = |off: usize, v: &[EF]| -> EF { v.iter().enumerate().map(|(k, &x)| apow[off + k] * x).sum() };
    let sz_t = dot(0, local);
    let sz_n = dot(WIDTH, next);
    let sz_q = dot(2 * WIDTH, chunks);
    let mut trace_leaves = Vec::with_capacity(NUM_QUERIES);
    let mut quot_leaves = Vec::with_capacity(NUM_QUERIES);
    let mut fri_leaves: Vec<Vec<(usize, [u8; 32])>> = (0..sched.len()).map(|_| Vec::with_capacity(NUM_QUERIES)).collect();
    let wgen = F::two_adic_generator(log_h);
    let lf = LOG_BLOWUP + LOG_FINAL;
    let gf = F::two_adic_generator(lf);
    let mut evals: Vec<EF> = Vec::with_capacity(8);
    let mut leaf: Vec<u8> = Vec::with_capacity(160);
    for &idx in &indices {
        let row_start = rd.p;
        let mut sx_t = EF::ZERO;
        let mut sx_n = EF::ZERO;
        for k in 0..WIDTH {
            let v = rd.f()?;
            sx_t += apow[k] * v;
            sx_n += apow[WIDTH + k] * v;
        }
        trace_leaves.push((idx, keccak(&bytes[row_start..rd.p])));
        let q_start = rd.p;
        let mut sx_q = EF::ZERO;
        for k in 0..10 {
            sx_q += apow[2 * WIDTH + k] * rd.f()?;
        }
        quot_leaves.push((idx, keccak(&bytes[q_start..rd.p])));
        let x = F::GENERATOR * wgen.exp_u64(reverse_bits(idx, log_h) as u64);
        let mut dd = [zeta - x, zeta_next - x];
        batch_inverse(&mut dd);
        let mut folded = (sz_t - sx_t + sz_q - sx_q) * dd[0] + (sz_n - sx_n) * dd[1];
        let mut i = idx;
        let mut lh = log_h;
        for (r, &a) in sched.iter().enumerate() {
            let ar = 1usize << a;
            let pos = i % ar;
            evals.clear();
            leaf.clear();
            let sib_start = rd.p;
            rd.take(20 * (ar - 1))?;
            let mut sp_ = sib_start;
            for j in 0..ar {
                if j == pos {
                    evals.push(folded);
                    for &c in ef_coeffs(&folded) {
                        leaf.extend_from_slice(&mont(c));
                    }
                } else {
                    let mut sub = Reader { b: bytes, p: sp_, ri: rd.ri };
                    evals.push(sub.ef()?);
                    leaf.extend_from_slice(&bytes[sp_..sp_ + 20]);
                    sp_ += 20;
                }
            }
            i >>= a;
            lh -= a;
            folded = fold_row(i, lh, a, betas[r], &evals);
            fri_leaves[r].push((i, keccak(&leaf)));
        }
        let xf = gf.exp_u64(reverse_bits(i, lf) as u64);
        let fe = final_poly.iter().rev().fold(EF::ZERO, |acc, &c| acc * xf + c);
        if folded != fe {
            return Err("fri final mismatch");
        }
    }
    merkle_multi(trace_root, log_h, trace_leaves, &mut rd)?;
    merkle_multi(quot_root, log_h, quot_leaves, &mut rd)?;
    let mut lh = log_h;
    for (r, &a) in sched.iter().enumerate() {
        lh -= a;
        merkle_multi(fri_roots[r], lh, core::mem::take(&mut fri_leaves[r]), &mut rd)?;
    }
    if rd.p != bytes.len() {
        return Err("trailing bytes");
    }
    Ok(())
}

/// ABI entry: selector | offset(bytes) | pv[25] | len | proof (padded). Strict layout checks.
pub fn verify_calldata(cd: &[u8]) -> Res<()> {
    if cd.len() < 4 + 32 * 27 || cd[..4] != SELECTOR {
        return Err("bad selector");
    }
    let a = &cd[4..];
    let word = |o: usize| -> Res<&[u8]> { a.get(o..o + 32).ok_or("short calldata") };
    let off = word(0)?;
    if off[..28].iter().any(|&b| b != 0) || be32(&off[28..]) as usize != 32 * 26 {
        return Err("bad offset");
    }
    let mut pv = [F::ZERO; 25];
    for (i, p) in pv.iter_mut().enumerate() {
        let w = word(32 + 32 * i)?;
        let v = be32(&w[28..]);
        if w[..28].iter().any(|&b| b != 0) || v >= F::ORDER_U32 {
            return Err("pv not canonical");
        }
        *p = F::from_u32(v);
    }
    let lw = word(32 * 26)?;
    if lw[..28].iter().any(|&b| b != 0) {
        return Err("bad length");
    }
    let len = be32(&lw[28..]) as usize;
    let proof = a.get(32 * 27..32 * 27 + len).ok_or("short calldata")?;
    verify(proof, &pv)
}

#[cfg(target_arch = "wasm32")]
mod stylus {
    #[global_allocator]
    static ALLOC: dlmalloc::GlobalDlmalloc = dlmalloc::GlobalDlmalloc;

    #[link(wasm_import_module = "vm_hooks")]
    unsafe extern "C" {
        fn read_args(dest: *mut u8);
        fn write_result(data: *const u8, len: usize);
        fn pay_for_memory_grow(pages: u16);
    }

    #[panic_handler]
    fn panic(_: &core::panic::PanicInfo) -> ! {
        core::arch::wasm32::unreachable()
    }

    /// Keeps the pay_for_memory_grow import that Stylus requires (as stylus-sdk's mark_used does).
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn mark_used() {
        unsafe { pay_for_memory_grow(0) };
        core::arch::wasm32::unreachable()
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn user_entrypoint(len: usize) -> usize {
        let mut input = alloc::vec![0u8; len];
        unsafe { read_args(input.as_mut_ptr()) };
        match super::verify_calldata(&input) {
            Ok(()) => {
                let mut out = [0u8; 32];
                out[31] = 1;
                unsafe { write_result(out.as_ptr(), 32) };
                0
            }
            Err(e) => {
                unsafe { write_result(e.as_ptr(), e.len()) };
                1
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::string::String;

    fn fx(n: usize) -> (Vec<u8>, [F; 25]) {
        let d = concat!(env!("CARGO_MANIFEST_DIR"), "/../../contracts/evm/test/fixtures/pq-pool/");
        let h = std::fs::read_to_string(format!("{d}fixture_{n}.hex")).unwrap();
        let h = h.trim();
        let b = (0..h.len() / 2).map(|i| u8::from_str_radix(&h[2 * i..2 * i + 2], 16).unwrap()).collect();
        let pvs = std::fs::read_to_string(format!("{d}fixture_{n}.pv")).unwrap();
        let v: Vec<u32> = pvs.trim().split(',').map(|x| x.trim().parse().unwrap()).collect();
        let mut pv = [F::ZERO; 25];
        for i in 0..25 {
            pv[i] = F::from_u32(v[i]);
        }
        (b, pv)
    }
    fn calldata(proof: &[u8], pv: &[F; 25]) -> Vec<u8> {
        let mut c = SELECTOR.to_vec();
        let w = |v: u32| {
            let mut x = [0u8; 32];
            x[28..].copy_from_slice(&v.to_be_bytes());
            x
        };
        c.extend(w(32 * 26));
        for p in pv {
            c.extend(w(p.as_canonical_u32()));
        }
        c.extend(w(proof.len() as u32));
        c.extend_from_slice(proof);
        let body = c.len() - 4;
        c.resize(4 + body.div_ceil(32) * 32, 0);
        c
    }

    #[test]
    fn accepts_fixtures() {
        for n in [1, 2, 32] {
            let (b, pv) = fx(n);
            assert_eq!(verify(&b, &pv), Ok(()), "fixture {n}");
            assert_eq!(verify_calldata(&calldata(&b, &pv)), Ok(()), "calldata {n}");
        }
    }

    #[test]
    fn rejects_tampering() {
        let (b, pv) = fx(2);
        for pos in [0usize, 1, 40, 70, 5000, b.len() / 2, b.len() - 40, b.len() - 1] {
            let mut t = b.clone();
            t[pos] ^= 1;
            assert!(verify(&t, &pv).is_err(), "byte {pos}");
        }
        let mut pv2 = pv;
        pv2[3] += F::ONE;
        assert!(verify(&b, &pv2).is_err());
        assert!(verify(&b[..b.len() - 1], &pv).is_err());
        let mut long = b.clone();
        long.push(0);
        assert!(verify(&long, &pv).is_err());
        let mut cd = calldata(&b, &pv);
        cd[0] ^= 1;
        assert!(verify_calldata(&cd).is_err());
        let mut cd = calldata(&b, &pv);
        cd[4 + 32 + 3] = 1; // pv[0] high byte: non-canonical
        assert!(verify_calldata(&cd).is_err());
        let _ = String::new();
    }
}
