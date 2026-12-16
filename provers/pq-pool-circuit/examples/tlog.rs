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
// Only the verifier's transcript is recorded; the prover's (including query grinding, 2^pow hashes) is not.
static RECORD: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[derive(Clone)]
struct LogKeccak;
impl CryptographicHasher<u8, [u8; 32]> for LogKeccak {
    fn hash_iter<I: IntoIterator<Item = u8>>(&self, input: I) -> [u8; 32] {
        let v: Vec<u8> = input.into_iter().collect();
        let out = Keccak256Hash.hash_slice(&v);
        if RECORD.load(std::sync::atomic::Ordering::Relaxed) {
            LOG.lock().unwrap().push((v, out));
        }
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
    let p = pq_pool_circuit::evm::PARAMS;
    let seps_out = a.get(3).cloned();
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
    RECORD.store(true, std::sync::atomic::Ordering::Relaxed);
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
    // Fiat-Shamir separators: sep0 precedes the trace root in the first hash input; sep_pcs precedes the opened
    // values right after zeta was sampled; sep_fri precedes the first FRI root right after the FRI alpha.
    if let Some(sp) = seps_out {
        let troot = bytes_of(&proof.commitments.trace);
        let in0 = &log[0].0;
        assert_eq!(&in0[in0.len() - 132..in0.len() - 100], &troot[..]);
        let sep0 = &in0[..in0.len() - 132];
        let mont = |x: F| (x.as_canonical_u32() as u64 * ((1u64 << 32) % F::ORDER_U32 as u64) % F::ORDER_U32 as u64) as u32;
        let mut ob = Vec::new();
        for e in ov.trace_local.iter().chain(ov.trace_next.as_ref().unwrap()).chain(ov.quotient_chunks.iter().flatten()) {
            for c in <EF as BasedVectorSpace<F>>::as_basis_coefficients_slice(e) {
                ob.extend(mont(*c).to_le_bytes());
            }
        }
        let ip = log.iter().find(|(i, _)| i.len() > 32 + ob.len() && i.ends_with(&ob)).expect("opened values hash").0.clone();
        let sep_pcs = &ip[32..ip.len() - ob.len()];
        let r0 = bytes_of(&fp.commit_phase_commits[0]);
        let ifr = log.iter().find(|(i, _)| i.len() > 64 && i.ends_with(&r0)).expect("fri root hash").0.clone();
        let sep_fri = &ifr[32..ifr.len() - 32];
        let line = format!("{} {} {} {}\n", proof.degree_bits, hex(sep0), hex(sep_pcs), hex(sep_fri));
        let mut prev = std::fs::read_to_string(&sp).unwrap_or_default();
        prev.push_str(&line);
        std::fs::write(&sp, prev).unwrap();
        println!("seps log_n {} lens {} {} {}", proof.degree_bits, sep0.len(), sep_pcs.len(), sep_fri.len());
    }
    println!("hashes {} -> {out}", log.len());
}

fn bytes_of<T: serde::Serialize>(c: &T) -> Vec<u8> {
    // MerkleCap serializes as its digests; postcard adds length prefixes we strip by taking the last 32 bytes.
    let v = postcard::to_allocvec(c).unwrap();
    v[v.len() - 32..].to_vec()
}
