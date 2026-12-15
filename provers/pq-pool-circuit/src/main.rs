//! Measure a batch: pq-pool-circuit <n_withdrawals> [log_blowup queries pow arity cap] [out_dir]
//! Builds a pool with n deposits, then proves a batch spending all of them. Prints one JSON line.
use std::time::Instant;

use pq_pool_circuit::*;
use p3_field::{PrimeCharacteristicRing, PrimeField32};
use rand::rngs::StdRng;
use rand::{RngExt, SeedableRng};

fn rss_kib() -> u64 {
    std::fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| s.lines().find(|l| l.starts_with("VmHWM:")).map(|l| l.split_whitespace().nth(1).unwrap().parse().unwrap()))
        .unwrap_or(0)
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let arg = |i: usize, d: usize| a.get(i).map(|s| s.parse().unwrap()).unwrap_or(d);
    let n = arg(1, 4);
    let p = config::Params { log_blowup: arg(2, 4), queries: arg(3, 44), pow: arg(4, 16), arity: arg(5, 3), cap: arg(6, 0), final_poly: arg(7, 0) };
    let out_dir = a.get(7).cloned();
    let mut rng = StdRng::seed_from_u64(42);
    let h = Hasher::default();
    let mut tree = Tree::default();
    let mut owned = Vec::new();
    let mut dep = Vec::new();
    for i in 0..n {
        let key = SpendKey::random(&mut rng);
        let note = Note { value: 1_000_000 + i as u32, rho: core::array::from_fn(|_| F::from_u32(rng.random_range(0..1 << 30))), own: key.own(&h) };
        owned.push((key, note.clone(), i as u64));
        dep.push(Item::Deposit { note });
    }
    pad_items(&mut dep, &mut rng, &h);
    let _ = build_batch(&mut tree, &dep, &mut rng);
    let mut items = Vec::new();
    for (k, note, idx) in &owned {
        let out = Note { value: note.value - 1234, rho: [F::from_u32(3); 4], own: SpendKey::random(&mut rng).own(&h) };
        let ext = core::array::from_fn(|j| F::from_u32(rng.random_range(0..1 << 30) + j as u32));
        items.push(Item::Withdraw { key: k.clone(), note: note.clone(), leaf_index: *idx, out, amount: 1234, ext });
    }
    pad_items(&mut items, &mut rng, &h);
    let t0 = Instant::now();
    let b = build_batch(&mut tree, &items, &mut rng);
    let trace_ms = t0.elapsed().as_millis();
    let rows = b.trace.values.len() / WIDTH;
    let cfg = config::config(p);
    let air = PoolAir::default();
    let t1 = Instant::now();
    let proof = p3_uni_stark::prove(&cfg, &air, b.trace, &b.public_values).unwrap();
    let prove_ms = t1.elapsed().as_millis();
    let bytes = postcard::to_allocvec(&proof).unwrap();
    let t2 = Instant::now();
    p3_uni_stark::verify(&cfg, &air, &proof, &b.public_values).unwrap();
    let verify_ms = t2.elapsed().as_secs_f64() * 1000.0;
    // Proven-bits estimate as in step 4: list-decoding-free (unique decoding) bound plus grinding.
    let rho_bits = p.log_blowup as f64;
    let proven = (p.queries as f64 * rho_bits / 2.0 + p.pow as f64).min(124.0);
    let conj = (p.queries as f64 * rho_bits + p.pow as f64).min(155.0);
    if let Some(d) = &out_dir {
        std::fs::create_dir_all(d).unwrap();
        std::fs::write(format!("{d}/proof_{n}.bin"), &bytes).unwrap();
        let pv: Vec<u32> = b.public_values.iter().map(|x| x.as_canonical_u32()).collect();
        let recs: Vec<String> = b
            .records
            .iter()
            .map(|r| {
                let f = |v: &[F]| v.iter().map(|x| x.as_canonical_u32().to_string()).collect::<Vec<_>>().join(",");
                format!("{{\"flag\":{},\"amount\":{},\"nf\":[{}],\"ext\":[{}],\"cm_out\":[{}]}}", r.flag, r.amount, f(&r.nf), f(&r.ext), f(&r.cm_out))
            })
            .collect();
        std::fs::write(format!("{d}/batch_{n}.json"), format!("{{\"public_values\":{:?},\"records\":[{}]}}", pv, recs.join(","))).unwrap();
    }
    println!(
        "{{\"items\":{},\"rows\":{},\"width\":{},\"lb\":{},\"q\":{},\"pow\":{},\"arity\":{},\"cap\":{},\"trace_ms\":{},\"prove_ms\":{},\"verify_ms\":{:.1},\"proof_bytes\":{},\"rss_mib\":{},\"proven_bits\":{},\"conjectured_bits\":{}}}",
        items.len(), rows, WIDTH, p.log_blowup, p.queries, p.pow, p.arity, p.cap, trace_ms, prove_ms, verify_ms, bytes.len(), rss_kib() / 1024, proven, conj
    );
    let _ = ONE;
}
const ONE: F = F::ONE;
