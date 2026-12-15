#![cfg_attr(target_arch = "wasm32", no_std)]
#![allow(deprecated, reason = "p3-poseidon2-air VectorizedPoseidon2Air is the AIR the step-4 spike measured")]
//! Stylus verifier for the fixed step-4/5 Plonky3 statement.
//!
//! Config (must match the prover byte for byte): KoalaBear base field, quintic extension challenge field,
//! TwoAdicFriPcs (log_blowup 4, 44 queries, 16 query-PoW bits, max arity 2^3, cap height 0), Keccak-256
//! Merkle trees and a Keccak-256 Fiat-Shamir challenger. On Stylus the Keccak calls go to the
//! native_keccak256 host I/O; on the host they use p3-keccak, which computes the same function.
//!
//! The one change against the generic p3-uni-stark verifier is [FixedShapeAir]: the generic verifier
//! evaluates the whole AIR symbolically on every call (about 145M wasm instructions) only to size the
//! quotient and check next-row reads. For a fixed AIR those answers are constants, so the wrapper hands the
//! symbolic pass a one-constraint stand-in of the same maximum degree (3) and the same next-row reads (none),
//! while the real constraints are checked by the verifier folder. A test pins that the stand-in yields the
//! same quotient chunk count as the real AIR; a wrong stand-in can only make honest proofs fail.

extern crate alloc;

use alloc::vec::Vec;

use p3_air::{Air, AirBuilder, BaseAir, WindowAccess};
use p3_challenger::{HashChallenger, SerializingChallenger32};
use p3_commit::ExtensionMmcs;
use p3_dft::Radix2DitParallel;
use p3_field::extension::QuinticTrinomialExtensionField;
use p3_fri::{FriParameters, TwoAdicFriPcs};
use p3_koala_bear::{
    GenericPoseidon2LinearLayersKoalaBear, KOALABEAR_POSEIDON2_HALF_FULL_ROUNDS,
    KOALABEAR_POSEIDON2_PARTIAL_ROUNDS_16, KOALABEAR_S_BOX_DEGREE, KoalaBear,
};
use p3_merkle_tree::MerkleTreeMmcs;
use p3_poseidon2_air::{RoundConstants, VectorizedPoseidon2Air};
use p3_symmetric::{CompressionFunctionFromHasher, CryptographicHasher, SerializingHasher};
use p3_uni_stark::{StarkConfig, SymbolicAirBuilder, SymbolicExpression, VerifierConstraintFolder};
use rand::SeedableRng;
use rand::rngs::StdRng;

pub const LOG_BLOWUP: usize = 4;
pub const NUM_QUERIES: usize = 44;
pub const QUERY_POW_BITS: usize = 16;
pub const MAX_LOG_ARITY: usize = 3;
pub const CAP_HEIGHT: usize = 0;
/// Largest accepted trace (2^16 rows = 1024 withdrawals at 64 permutations each).
pub const MAX_DEGREE_BITS: usize = 16;

/// Keccak-256 as the EVM computes it.
#[derive(Copy, Clone, Debug, Default)]
pub struct EvmKeccak;

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "vm_hooks")]
unsafe extern "C" {
    fn native_keccak256(bytes: *const u8, len: usize, output: *mut u8);
}

impl EvmKeccak {
    #[inline]
    fn digest(bytes: &[u8]) -> [u8; 32] {
        #[cfg(target_arch = "wasm32")]
        {
            let mut out = [0u8; 32];
            unsafe { native_keccak256(bytes.as_ptr(), bytes.len(), out.as_mut_ptr()) };
            out
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            p3_keccak::Keccak256Hash.hash_slice(bytes)
        }
    }
}

impl CryptographicHasher<u8, [u8; 32]> for EvmKeccak {
    fn hash_iter<I: IntoIterator<Item = u8>>(&self, input: I) -> [u8; 32] {
        let v: Vec<u8> = input.into_iter().collect();
        Self::digest(&v)
    }
    fn hash_iter_slices<'a, I: IntoIterator<Item = &'a [u8]>>(&self, input: I) -> [u8; 32] {
        let mut v = Vec::new();
        for part in input {
            v.extend_from_slice(part);
        }
        Self::digest(&v)
    }
}

pub type F = KoalaBear;
pub type EF = QuinticTrinomialExtensionField<F>;
type H = SerializingHasher<EvmKeccak>;
type C = CompressionFunctionFromHasher<EvmKeccak, 2, 32>;
type ValMmcs = MerkleTreeMmcs<F, u8, H, C, 2, 32>;
type ChMmcs = ExtensionMmcs<F, EF, ValMmcs>;
type Dft = Radix2DitParallel<F>;
pub type Challenger = SerializingChallenger32<F, HashChallenger<u8, EvmKeccak, 32>>;
pub type Pcs = TwoAdicFriPcs<F, Dft, ValMmcs, ChMmcs>;
pub type Config = StarkConfig<Pcs, EF, Challenger>;
pub type Proof = p3_uni_stark::Proof<Config>;

pub type P2Air = VectorizedPoseidon2Air<
    F,
    GenericPoseidon2LinearLayersKoalaBear,
    16,
    { KOALABEAR_S_BOX_DEGREE },
    0,
    { KOALABEAR_POSEIDON2_HALF_FULL_ROUNDS },
    { KOALABEAR_POSEIDON2_PARTIAL_ROUNDS_16 },
    1,
>;

/// The AIR with its symbolic shape precomputed (see the crate docs).
pub struct FixedShapeAir(pub P2Air);

impl BaseAir<F> for FixedShapeAir {
    fn width(&self) -> usize {
        BaseAir::<F>::width(&self.0)
    }
    fn main_next_row_columns(&self) -> Vec<usize> {
        BaseAir::<F>::main_next_row_columns(&self.0)
    }
    fn max_constraint_degree(&self) -> Option<usize> {
        BaseAir::<F>::max_constraint_degree(&self.0)
    }
}

impl Air<SymbolicAirBuilder<F>> for FixedShapeAir {
    fn eval(&self, builder: &mut SymbolicAirBuilder<F>) {
        // Stand-in: one degree-3 constraint on the current row, no next-row reads.
        let main = builder.main();
        let x: SymbolicExpression<F> = main.current_slice()[0].into();
        builder.assert_zero(x.clone() * x.clone() * x);
    }
}

impl<'a> Air<VerifierConstraintFolder<'a, Config>> for FixedShapeAir {
    fn eval(&self, builder: &mut VerifierConstraintFolder<'a, Config>) {
        Air::<VerifierConstraintFolder<'a, Config>>::eval(&self.0, builder)
    }
}

/// The proxy statement's AIR (round constants from a seeded StdRng, exactly as the prover derives them).
pub fn real_air() -> P2Air {
    let mut rng = StdRng::seed_from_u64(1);
    VectorizedPoseidon2Air::new(RoundConstants::from_rng(&mut rng))
}

pub fn config() -> Config {
    let val_mmcs = ValMmcs::new(SerializingHasher::new(EvmKeccak), C::new(EvmKeccak), CAP_HEIGHT);
    let fri = FriParameters {
        log_blowup: LOG_BLOWUP,
        log_final_poly_len: 0,
        max_log_arity: MAX_LOG_ARITY,
        num_queries: NUM_QUERIES,
        batch_proof_of_work_bits: 0,
        commit_proof_of_work_bits: 0,
        query_proof_of_work_bits: QUERY_POW_BITS,
        mmcs: ExtensionMmcs::new(val_mmcs.clone()),
    };
    let pcs = Pcs::new(Dft::default(), val_mmcs, fri);
    StarkConfig::new(pcs, Challenger::from_hasher(Vec::new(), EvmKeccak))
}

/// Verify a postcard-encoded proof of the fixed statement. Returns false on any decode or verify failure.
pub fn verify_bytes(bytes: &[u8]) -> bool {
    let Ok(proof) = postcard::from_bytes::<Proof>(bytes) else { return false };
    if proof.degree_bits > MAX_DEGREE_BITS {
        return false;
    }
    let air = FixedShapeAir(real_air());
    p3_uni_stark::verify(&config(), &air, &proof, &[]).is_ok()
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

    /// Calldata: the postcard proof, no selector. Returns abi bool true, or reverts with empty data.
    #[unsafe(no_mangle)]
    pub extern "C" fn user_entrypoint(len: usize) -> usize {
        let mut input = alloc::vec![0u8; len];
        unsafe { read_args(input.as_mut_ptr()) };
        if !super::verify_bytes(&input) {
            return 1;
        }
        let mut out = [0u8; 32];
        out[31] = 1;
        unsafe { write_result(out.as_ptr(), 32) };
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p3_uni_stark::{AirConstraints, AirLayout};

    fn fixture(n: usize) -> Vec<u8> {
        std::fs::read(format!("{}/fixtures/proof_{n}.bin", env!("CARGO_MANIFEST_DIR"))).unwrap()
    }

    #[test]
    fn stand_in_matches_real_quotient_shape() {
        let real = real_air();
        let fixed = FixedShapeAir(real_air());
        let pcs = config();
        for bits in [6usize, 10, 12, 16] {
            let d = <Pcs as p3_commit::Pcs<EF, Challenger>>::natural_domain_for_degree(
                p3_uni_stark::StarkGenericConfig::pcs(&pcs),
                1 << bits,
            );
            let l = AirLayout { main_width: BaseAir::<F>::width(&real), ..Default::default() };
            let a = AirConstraints::<F>::evaluate(&real, l);
            let b = AirConstraints::<F>::evaluate(&fixed, l);
            assert_eq!(a.log_num_quotient_chunks(d, 0), b.log_num_quotient_chunks(d, 0));
            assert!(a.check_next_row_reads().is_ok() && b.check_next_row_reads().is_ok());
        }
        assert_eq!(BaseAir::<F>::main_next_row_columns(&fixed), BaseAir::<F>::main_next_row_columns(&real));
    }

    #[test]
    fn accepts_fixtures_and_matches_generic_verifier() {
        for n in [1usize, 64] {
            let bytes = fixture(n);
            assert!(verify_bytes(&bytes), "fixture {n}");
            let proof: Proof = postcard::from_bytes(&bytes).unwrap();
            assert!(p3_uni_stark::verify(&config(), &real_air(), &proof, &[]).is_ok());
        }
    }

    #[test]
    fn rejects_tampered_and_truncated() {
        let good = fixture(1);
        assert!(!verify_bytes(&good[..good.len() - 1]));
        assert!(!verify_bytes(&[]));
        let mut rejected = 0;
        for i in (0..good.len()).step_by(997) {
            let mut bad = good.clone();
            bad[i] ^= 0x01;
            if !verify_bytes(&bad) {
                rejected += 1;
            }
        }
        // Every flipped byte must be rejected.
        assert_eq!(rejected, good.len().div_ceil(997));
    }
}
