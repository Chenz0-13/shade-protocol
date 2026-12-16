use p3_field::{Field, PrimeCharacteristicRing, PrimeField32, TwoAdicField};
use pq_pool_circuit::F;
fn main() {
    let g: Vec<String> = (0..=24).map(|k| F::two_adic_generator(k).as_canonical_u32().to_string()).collect();
    println!("gens {}", g.join(","));
    println!("rinv {}", F::from_u64((1u64 << 32) % 2130706433).inverse().as_canonical_u32());
    println!("r {}", (1u64 << 32) % 2130706433);
    println!("gen {}", F::GENERATOR.as_canonical_u32());
    println!("inv1024 {}", F::from_u32(1024).inverse().as_canonical_u32());
    println!("inv2 {}", F::TWO.inverse().as_canonical_u32());
}
