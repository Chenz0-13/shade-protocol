#![allow(deprecated, reason = "p3-poseidon2-air is the AIR the Plonky3 examples still use")]
//! Spike: prove N copies of the pool withdraw statement's hash work with Plonky3 (KoalaBear, FRI, Keccak-256
//! Merkle trees and transcript), then report prover time, proof size, Plonky3's own proven/conjectured security
//! figures, and the verifier's Keccak-256 work (counted during a real verify) for an EVM/Stylus cost model.
//!
//! Proxy, stated plainly: the withdraw circuit is modelled as PERMS_PER_WITHDRAW Poseidon2 (width 16) permutations
//! (Merkle depth 20 plus commitments, nullifier, rho, binder and ext-data hashes, at 8-element digests). The
//! wiring between permutations (Merkle chaining, public-input binding, 64-bit range checks) is not constrained here;
//! it adds columns and constraints but does not change the proof-size or verifier-cost class.
//!
//! Usage: plonky3-spike <withdrawals> <log_blowup> <num_queries> <query_pow_bits> <max_log_arity> <ext:4|5> <cap_height> <vector_len:1|8>

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::time::Instant;

use p3_challenger::{HashChallenger, SerializingChallenger32};
use p3_commit::ExtensionMmcs;
use p3_dft::Radix2DitParallel;
use p3_field::coset::TwoAdicMultiplicativeCoset;
use p3_field::extension::{BinomialExtensionField, QuinticTrinomialExtensionField};
use p3_field::{ExtensionField, PrimeCharacteristicRing};
use p3_fri::{FriParameters, TwoAdicFriPcs};
use p3_keccak::Keccak256Hash;
use p3_koala_bear::{
    GenericPoseidon2LinearLayersKoalaBear, KOALABEAR_POSEIDON2_HALF_FULL_ROUNDS,
    KOALABEAR_POSEIDON2_PARTIAL_ROUNDS_16, KOALABEAR_S_BOX_DEGREE, KoalaBear,
};
use p3_matrix::Matrix;
use p3_merkle_tree::MerkleTreeMmcs;
use p3_poseidon2_air::{RoundConstants, VectorizedPoseidon2Air};
use p3_symmetric::{CompressionFunctionFromHasher, CryptographicHasher, SerializingHasher};
use p3_uni_stark::{AirLayout, OpeningShape, StarkConfig, StarkSecurityParams, prove, verify};
use p3_util::log2_strict_usize;
use rand::SeedableRng;
use rand::rngs::StdRng; // portable across 32/64-bit, unlike SmallRng

const PERMS_PER_WITHDRAW: usize = 64;

static COUNTING: AtomicBool = AtomicBool::new(false);
static CALLS: AtomicU64 = AtomicU64::new(0);
static WORDS: AtomicU64 = AtomicU64::new(0);
static BYTES: AtomicU64 = AtomicU64::new(0);

/// Keccak-256 (the EVM's keccak256) that counts calls and 32-byte words while COUNTING is on.
#[derive(Copy, Clone, Debug)]
struct CountingKeccak;

fn count(len: usize) {
    if COUNTING.load(Relaxed) {
        CALLS.fetch_add(1, Relaxed);
        WORDS.fetch_add(len.div_ceil(32) as u64, Relaxed);
        BYTES.fetch_add(len as u64, Relaxed);
    }
}

impl CryptographicHasher<u8, [u8; 32]> for CountingKeccak {
    fn hash_iter<I: IntoIterator<Item = u8>>(&self, input: I) -> [u8; 32] {
        let v: Vec<u8> = input.into_iter().collect();
        count(v.len());
        Keccak256Hash.hash_iter_slices([v.as_slice()])
    }
    fn hash_iter_slices<'a, I: IntoIterator<Item = &'a [u8]>>(&self, input: I) -> [u8; 32] {
        let parts: Vec<&[u8]> = input.into_iter().collect();
        count(parts.iter().map(|p| p.len()).sum());
        Keccak256Hash.hash_iter_slices(parts)
    }
}

type F = KoalaBear;
type H = SerializingHasher<CountingKeccak>;
type C = CompressionFunctionFromHasher<CountingKeccak, 2, 32>;
type ValMmcs = MerkleTreeMmcs<F, u8, H, C, 2, 32>;
type Dft = Radix2DitParallel<F>;
type Challenger = SerializingChallenger32<F, HashChallenger<u8, CountingKeccak, 32>>;

type P2Air<const V: usize> = VectorizedPoseidon2Air<
    F,
    GenericPoseidon2LinearLayersKoalaBear,
    16,
    { KOALABEAR_S_BOX_DEGREE },
    0,
    { KOALABEAR_POSEIDON2_HALF_FULL_ROUNDS },
    { KOALABEAR_POSEIDON2_PARTIAL_ROUNDS_16 },
    V,
>;

type ChMmcs<EF> = ExtensionMmcs<F, EF, ValMmcs>;

fn fri_setup<EF: ExtensionField<F>>(
    log_blowup: usize,
    queries: usize,
    pow: usize,
    arity: usize,
    cap: usize,
) -> (ValMmcs, FriParameters<ChMmcs<EF>>) {
    let val_mmcs = ValMmcs::new(SerializingHasher::new(CountingKeccak), C::new(CountingKeccak), cap);
    let ch_mmcs = ExtensionMmcs::<F, EF, _>::new(val_mmcs.clone());
    let fri = FriParameters {
        log_blowup,
        log_final_poly_len: 0,
        max_log_arity: arity,
        num_queries: queries,
        batch_proof_of_work_bits: 0,
        commit_proof_of_work_bits: 0,
        query_proof_of_work_bits: pow,
        mmcs: ch_mmcs,
    };
    (val_mmcs, fri)
}

/// Verify-only mode (also built for wasm32-wasip1 to count instructions): proof bytes on stdin, KoalaBear ext5,
/// vector_len 1. The AIR constants come from the same seed as the prover.
fn verify_stdin(log_blowup: usize, queries: usize, pow: usize, arity: usize, cap: usize) {
    use std::io::Read;
    type E5 = QuinticTrinomialExtensionField<F>;
    let mut bytes = Vec::new();
    std::io::stdin().read_to_end(&mut bytes).expect("read proof");
    let mut rng = StdRng::seed_from_u64(1);
    let air: P2Air<1> = VectorizedPoseidon2Air::new(RoundConstants::from_rng(&mut rng));
    // P3_STOP lets the wasm fuel measurement split fixed setup cost from verify cost.
    let stop = std::env::var("P3_STOP").unwrap_or_default();
    if stop == "air" { return; }
    let (val_mmcs, fri) = fri_setup::<E5>(log_blowup, queries, pow, arity, cap);
    let pcs = TwoAdicFriPcs::new(Dft::default(), val_mmcs, fri);
    let config = StarkConfig::new(pcs, Challenger::from_hasher(vec![], CountingKeccak));
    let proof: p3_uni_stark::Proof<StarkConfig<TwoAdicFriPcs<F, Dft, ValMmcs, ChMmcs<E5>>, E5, Challenger>> =
        postcard::from_bytes(&bytes).expect("deserialize");
    if stop == "deser" { return; }
    if stop == "sym" {
        // Generic-verifier preprocessing only: symbolic AIR evaluation used to size the quotient.
        // An on-chain verifier for a fixed AIR would hardcode this result.
        use p3_commit::Pcs;
        use p3_uni_stark::StarkGenericConfig;
        let layout = p3_air::AirLayout { main_width: p3_air::BaseAir::<F>::width(&air), ..Default::default() };
        let cons = p3_uni_stark::AirConstraints::<F>::evaluate(&air, layout);
        cons.check_next_row_reads().expect("next-row reads");
        let d = <_ as Pcs<E5, Challenger>>::natural_domain_for_degree(config.pcs(), 1usize << proof.degree_bits);
        println!("log_num_quotient_chunks {}", cons.log_num_quotient_chunks(d, 0));
        return;
    }
    COUNTING.store(true, Relaxed);
    verify(&config, &air, &proof, &[]).expect("verify");
    println!(
        "verified {} bytes; keccak calls {} words {}",
        bytes.len(),
        CALLS.load(Relaxed),
        WORDS.load(Relaxed)
    );
}

fn peak_rss_mib() -> f64 {
    let s = std::fs::read_to_string("/proc/self/status").unwrap_or_default();
    s.lines()
        .find(|l| l.starts_with("VmHWM:"))
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|k| k.parse::<f64>().ok())
        .map_or(0.0, |kib| kib / 1024.0)
}

fn run<EF: ExtensionField<F>, const V: usize>(withdrawals: usize, log_blowup: usize, queries: usize, pow: usize, arity: usize, cap: usize)
where
    rand::distr::StandardUniform: rand::distr::Distribution<F>,
{
    let mut rng = StdRng::seed_from_u64(1);
    let air: P2Air<V> = VectorizedPoseidon2Air::new(RoundConstants::from_rng(&mut rng));
    let perms = (withdrawals * PERMS_PER_WITHDRAW).next_power_of_two().max(V * 16);

    let (val_mmcs, fri) = fri_setup::<EF>(log_blowup, queries, pow, arity, cap);
    let regime = fri.security_regime();
    let grinding = fri.grinding_sites();

    let t0 = Instant::now();
    let trace = air.generate_vectorized_trace_rows(perms, log_blowup);
    let t_trace = t0.elapsed();
    let height = trace.height();
    let width = trace.width();
    let sec = StarkSecurityParams::from_air::<F, EF, _>(
        regime,
        &air,
        AirLayout::from_air(&air),
        TwoAdicMultiplicativeCoset::new(F::ONE, log2_strict_usize(height)).unwrap(),
        EF::bits(),
        128,
        2,
        OpeningShape::new(),
        grinding,
    );

    let pcs = TwoAdicFriPcs::new(Dft::default(), val_mmcs, fri);
    let config = StarkConfig::new(pcs, Challenger::from_hasher(vec![], CountingKeccak));

    let t1 = Instant::now();
    let proof = prove(&config, &air, trace, &[]).expect("prove");
    let t_prove = t1.elapsed();
    let bytes = postcard::to_allocvec(&proof).expect("serialize");

    CALLS.store(0, Relaxed);
    WORDS.store(0, Relaxed);
    BYTES.store(0, Relaxed);
    COUNTING.store(true, Relaxed);
    let t2 = Instant::now();
    verify(&config, &air, &proof, &[]).expect("verify");
    let t_verify = t2.elapsed();
    COUNTING.store(false, Relaxed);

    let proven = proof.proven_security(&sec);
    let conj = proof.conjectured_security(&sec);
    println!(
        "{{\"vector_len\":{V},\"withdrawals\":{withdrawals},\"perms\":{perms},\"trace_height\":{height},\"trace_width\":{width},\"ext_degree\":{},\
\"log_blowup\":{log_blowup},\"queries\":{queries},\"query_pow_bits\":{pow},\"max_log_arity\":{arity},\"cap_height\":{cap},\
\"trace_gen_s\":{:.3},\"prove_s\":{:.3},\"verify_ms\":{:.2},\"peak_rss_mib\":{:.0},\"proof_bytes\":{},\
\"proven_bits\":{},\"proven_udr\":{},\"proven_ldr\":{},\"conjectured_bits\":{},\
\"verify_keccak_calls\":{},\"verify_keccak_words\":{},\"verify_keccak_bytes\":{}}}",
        <EF as p3_field::BasedVectorSpace<F>>::DIMENSION,
        t_trace.as_secs_f64(),
        t_prove.as_secs_f64(),
        t_verify.as_secs_f64() * 1e3,
        peak_rss_mib(),
        bytes.len(),
        proven.security_bits(),
        proven.unique_decoding_bits,
        proven.list_decoding_bits,
        conj.security_bits,
        CALLS.load(Relaxed),
        WORDS.load(Relaxed),
        BYTES.load(Relaxed),
    );
    std::fs::write(format!("/tmp/p3proof_{withdrawals}_{log_blowup}_{queries}.bin"), &bytes).ok();
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("verify") {
        let a: Vec<usize> = std::env::args().skip(2).map(|s| s.parse().expect("number")).collect();
        let [lb, q, pow, ar, cap] = a[..] else { panic!("usage: verify <log_blowup> <queries> <pow> <arity> <cap>") };
        return verify_stdin(lb, q, pow, ar, cap);
    }
    let a: Vec<usize> = std::env::args().skip(1).map(|s| s.parse().expect("number")).collect();
    let [w, lb, q, pow, ar, ext, cap, v] = a[..] else {
        panic!("usage: plonky3-spike <withdrawals> <log_blowup> <num_queries> <query_pow_bits> <max_log_arity> <ext:4|5> <cap_height> <vector_len:1|8>")
    };
    type E4 = BinomialExtensionField<F, 4>;
    type E5 = QuinticTrinomialExtensionField<F>;
    match (ext, v) {
        (4, 1) => run::<E4, 1>(w, lb, q, pow, ar, cap),
        (4, 8) => run::<E4, 8>(w, lb, q, pow, ar, cap),
        (5, 1) => run::<E5, 1>(w, lb, q, pow, ar, cap),
        (5, 8) => run::<E5, 8>(w, lb, q, pow, ar, cap),
        _ => panic!("ext must be 4 or 5, vector_len 1 or 8"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Smoke test: prove and verify one withdrawal at the 103-bit config (panics on failure).
    #[test]
    fn prove_verify_one_withdrawal_ext5() {
        run::<QuinticTrinomialExtensionField<F>, 1>(1, 4, 44, 16, 3, 0);
    }
}
