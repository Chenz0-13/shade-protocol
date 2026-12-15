//! Transcript logger: proves one small batch with a challenger whose Keccak calls are recorded, then verifies
//! and writes every challenger hash (input, output) plus the proof's fields to a JSON file. Used to pin the exact
//! Fiat-Shamir byte layout for the EVM verifier.
use std::sync::Mutex;

use p3_challenger::{HashChallenger, SerializingChallenger32};
use p3_commit::ExtensionMmcs;
use p3_field::{BasedVectorSpace, PrimeCharacteristicRing, PrimeField32};
use p3_fri::TwoAdicFriPcs;
use p3_keccak::Keccak256Hash;
use p3_symmetric::CryptographicHasher;
use p3_uni_stark::StarkConfig;
use pq_pool_circuit::config::{Dft, EF, ValMmcs};
use pq_pool_circuit::*;
use rand::SeedableRng;
use rand::rngs::StdRng;

static LOG: Mutex<Vec<(Vec<u8>, [u8; 32])>> = Mutex::new(Vec::new());

#[derive(Clone)]
struct LogKeccak;
impl CryptographicHasher<u8, [u8; 32]> for LogKeccak {
    fn hash_iter<I: IntoIterator<Item = u8>>(&self, input: I) -> [u8; 32] {
        let v: Vec<u8> = input.into_iter().collect();
        let out = Keccak256Hash.hash_slice(&v);
        LOG.lock().unwrap().push((v, out));
        out
    }
}

type Ch = SerializingChallenger32<F, HashChallenger<u8, LogKeccak, 32>>;
type Pcs = TwoAdicFriPcs<F, Dft, ValMmcs, ExtensionMmcs<F, EF, ValMmcs>>;
type Cfg = StarkConfig<Pcs, EF, Ch>;

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn efs(v: &[EF]) -> String {
    let s: Vec<String> = v
        .iter()
        .map(|e| {
            let c: Vec<String> = <EF as BasedVectorSpace<F>>::as_basis_coefficients_slice(e).iter().map(|x: &F| x.as_canonical_u32().to_string()).collect();
            format!("[{}]", c.join(","))
        })
        .collect();
    format!("[{}]", s.join(","))
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let n: usize = a.get(1).map(|s| s.parse().unwrap()).unwrap_or(1);
    let out = a.get(2).cloned().unwrap_or("tlog.json".into());
    let p = config::Params { log_blowup: 6, queries: 28, pow: 20, arity: 3, cap: 0 };
    let (val, fri) = config::fri(p);
    let cfg: Cfg = StarkConfig::new(Pcs::new(Dft::default(), val, fri), Ch::from_hasher(Vec::new(), LogKeccak));
    let mut rng = StdRng::seed_from_u64(1);
    let h = Hasher::default();
    let mut tree = Tree::default();
    let mut items: Vec<Item> = (0..n)
        .map(|i| Item::Deposit { note: Note { value: 5 + i as u32, rho: [F::ONE; 4], own: SpendKey::random(&mut rng).own(&h) } })
        .collect();
    pad_items(&mut items, &mut rng, &h);
    let b = build_batch(&mut tree, &items, &mut rng);
    let air = PoolAir::default();
    let proof = p3_uni_stark::prove(&cfg, &air, b.trace, &b.public_values).unwrap();
    LOG.lock().unwrap().clear();
    p3_uni_stark::verify(&cfg, &air, &proof, &b.public_values).unwrap();
    let log = LOG.lock().unwrap();
    let mut j = String::from("{\"hashes\":[");
    for (i, (inp, o)) in log.iter().enumerate() {
        if i > 0 {
            j.push(',');
        }
        j.push_str(&format!("{{\"in\":\"{}\",\"out\":\"{}\"}}", hex(inp), hex(o)));
    }
    let fp = &proof.opening_proof;
    let ov = &proof.opened_values;
    let pv: Vec<u32> = b.public_values.iter().map(|x| x.as_canonical_u32()).collect();
    j.push_str(&format!(
        "],\"degree_bits\":{},\"ood_pow\":{},\"trace_commit\":\"{}\",\"quot_commit\":\"{}\",\"pv\":{:?},\"trace_local\":{},\"trace_next\":{},\"quot\":[{}],\"fri_commits\":[{}],\"final_poly\":{},\"batch_pow\":{},\"commit_pows\":{:?},\"query_pow\":{},\"siblings_per_round\":{:?},\"input_batches\":{}}}",
        proof.degree_bits,
        proof.ood_pow_witness.as_canonical_u32(),
        hex(&bytes_of(&proof.commitments.trace)),
        hex(&bytes_of(&proof.commitments.quotient_chunks)),
        pv,
        efs(&ov.trace_local),
        efs(ov.trace_next.as_ref().unwrap()),
        ov.quotient_chunks.iter().map(|c| efs(c)).collect::<Vec<_>>().join(","),
        fp.commit_phase_commits.iter().map(|c| format!("\"{}\"", hex(&bytes_of(c)))).collect::<Vec<_>>().join(","),
        efs(&fp.final_poly),
        fp.batch_pow_witness.as_canonical_u32(),
        fp.commit_pow_witnesses.iter().map(|w| w.as_canonical_u32()).collect::<Vec<_>>(),
        fp.query_pow_witness.as_canonical_u32(),
        fp.commit_phase_openings.iter().map(|o| o.sibling_values[0].len()).collect::<Vec<_>>(),
        fp.input_openings.len(),
    ));
    std::fs::write(&out, j).unwrap();
    println!("hashes {} -> {out}", log.len());
}

fn bytes_of<T: serde::Serialize>(c: &T) -> Vec<u8> {
    // MerkleCap serializes as its digests; postcard adds length prefixes we strip by taking the last 32 bytes.
    let v = postcard::to_allocvec(c).unwrap();
    v[v.len() - 32..].to_vec()
}
