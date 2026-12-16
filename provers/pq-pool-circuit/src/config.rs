//! Proof system configuration: KoalaBear, quintic extension, FRI with Keccak-256 Merkle trees and transcript
//! (EVM-native hashing for the on-chain verifier).

use p3_challenger::{HashChallenger, SerializingChallenger32};
use p3_commit::ExtensionMmcs;
use p3_dft::Radix2DitParallel;
use p3_field::extension::QuinticTrinomialExtensionField;
use p3_fri::{FriParameters, TwoAdicFriPcs};
use p3_keccak::Keccak256Hash;
use p3_merkle_tree::MerkleTreeMmcs;
use p3_symmetric::{CompressionFunctionFromHasher, SerializingHasher};
use p3_uni_stark::StarkConfig;

use crate::F;

pub type EF = QuinticTrinomialExtensionField<F>;
type H = SerializingHasher<Keccak256Hash>;
type C = CompressionFunctionFromHasher<Keccak256Hash, 2, 32>;
pub type ValMmcs = MerkleTreeMmcs<F, u8, H, C, 2, 32>;
pub type ChMmcs = ExtensionMmcs<F, EF, ValMmcs>;
pub type Dft = Radix2DitParallel<F>;
pub type Challenger = SerializingChallenger32<F, HashChallenger<u8, Keccak256Hash, 32>>;
pub type Pcs = TwoAdicFriPcs<F, Dft, ValMmcs, ChMmcs>;
pub type Config = StarkConfig<Pcs, EF, Challenger>;
pub type Proof = p3_uni_stark::Proof<Config>;

#[derive(Clone, Copy, Debug)]
pub struct Params {
    pub log_blowup: usize,
    pub queries: usize,
    pub pow: usize,
    pub arity: usize,
    pub cap: usize,
    /// log2 of the final FRI polynomial length (folding stops at log_blowup + final_poly).
    pub final_poly: usize,
}

/// The step-4 103-bit configuration.
pub const DEFAULT: Params = Params { log_blowup: 4, queries: 44, pow: 16, arity: 3, cap: 0, final_poly: 0 };

pub fn fri(p: Params) -> (ValMmcs, FriParameters<ChMmcs>) {
    let val = ValMmcs::new(SerializingHasher::new(Keccak256Hash), C::new(Keccak256Hash), p.cap);
    let fri = FriParameters {
        log_blowup: p.log_blowup,
        log_final_poly_len: p.final_poly,
        max_log_arity: p.arity,
        num_queries: p.queries,
        batch_proof_of_work_bits: 0,
        commit_proof_of_work_bits: 0,
        query_proof_of_work_bits: p.pow,
        mmcs: ExtensionMmcs::new(val.clone()),
    };
    (val, fri)
}

pub fn config(p: Params) -> Config {
    let (val, fri) = fri(p);
    StarkConfig::new(Pcs::new(Dft::default(), val, fri), Challenger::from_hasher(Vec::new(), Keccak256Hash))
}
