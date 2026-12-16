//! End-to-end batch generator for ShadePoolV2 (forge fixtures and the testnet run):
//!   pool_e2e <out_dir> <chain_id> <pool> <relayer> <fee_wei> <unit_wei> <values,...> <recipients,...> [seed]
//! Writes: empty_root.txt, deposits.txt (c0..c7,amount per line), and for batch k in {1 = deposits, 2 = withdraw all, 3 = double spend of note 0}:
//! batch<k>.proof.hex, batch<k>.root (8 limbs), batch<k>.recs.hex, batch<k>.wds.hex, batch<k>.pv.
use p3_field::{PrimeCharacteristicRing, PrimeField32};
use pq_pool_circuit::evm::{self, Program};
use pq_pool_circuit::*;
use rand::rngs::StdRng;
use rand::{RngExt, SeedableRng};

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn unhex(s: &str) -> Vec<u8> {
    let s = s.trim_start_matches("0x");
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}
fn pack(d: &[F]) -> String {
    let mut b = [0u8; 32];
    for (i, x) in d.iter().enumerate() {
        let v = x.as_canonical_u32().to_be_bytes();
        b[28 - 4 * i..32 - 4 * i].copy_from_slice(&v);
    }
    format!("0x{}", hex(&b))
}
fn limbs(d: &[F]) -> String {
    d.iter().map(|x| x.as_canonical_u32().to_string()).collect::<Vec<_>>().join(",")
}

/// ext = keccak256(chainid u256 | pool | recipient | relayer | fee u128), eight 32-bit BE words mod p.
pub fn ext_of(chain_id: u64, pool: &[u8], recipient: &[u8], relayer: &[u8], fee: u128) -> Ext {
    let mut m = vec![0u8; 24];
    m.extend(chain_id.to_be_bytes());
    m.extend_from_slice(pool);
    m.extend_from_slice(recipient);
    m.extend_from_slice(relayer);
    m.extend(fee.to_be_bytes());
    let h = evm::keccak(&m);
    core::array::from_fn(|i| F::from_u32(u32::from_be_bytes(h[4 * i..4 * i + 4].try_into().unwrap()) % F::ORDER_U32))
}

fn record_bytes(r: &Record) -> Vec<u8> {
    let mut v = vec![r.flag as u8];
    v.extend(r.amount.to_be_bytes());
    for x in r.nf.iter().chain(r.cm_out.iter()) {
        v.extend(x.as_canonical_u32().to_be_bytes());
    }
    v
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let out = &a[1];
    let chain_id: u64 = a[2].parse().unwrap();
    let pool = unhex(&a[3]);
    let relayer = unhex(&a[4]);
    let fee: u128 = a[5].parse().unwrap();
    let unit: u128 = a[6].parse().unwrap();
    let values: Vec<u32> = a[7].split(',').map(|x| x.parse().unwrap()).collect();
    let recipients: Vec<Vec<u8>> = a[8].split(',').map(unhex).collect();
    let seed: u64 = a.get(9).map(|s| s.parse().unwrap()).unwrap_or(7);
    assert_eq!(values.len(), recipients.len());
    for v in &values {
        assert!((*v as u128) * unit >= fee, "fee above value");
    }
    std::fs::create_dir_all(out).unwrap();
    let mut rng = StdRng::seed_from_u64(seed);
    let h = Hasher::default();
    let cfg = config::config(evm::PARAMS);
    let air = PoolAir::default();
    let prog = Program::compile();
    let mut tree = Tree::default();
    std::fs::write(format!("{out}/empty_root.txt"), pack(&tree.root())).unwrap();

    let mut owned = Vec::new();
    let mut dep = Vec::new();
    let mut dlines = String::new();
    for (i, v) in values.iter().enumerate() {
        let key = SpendKey::random(&mut rng);
        let note = Note { value: *v, rho: core::array::from_fn(|_| F::from_u32(rng.random_range(0..1 << 30))), own: key.own(&h) };
        let cm = h.commit(&note);
        dlines.push_str(&format!("{},{}\n", limbs(&cm), v));
        owned.push((key, note.clone(), i as u64));
        dep.push(Item::Deposit { note });
    }
    std::fs::write(format!("{out}/deposits.txt"), dlines).unwrap();
    pad_items(&mut dep, &mut rng, &h);

    let emit = |k: usize, items: &[Item], wds: Vec<u8>, tree: &mut Tree, rng: &mut StdRng| {
        let b = build_batch(tree, items, rng);
        let t = std::time::Instant::now();
        let proof = p3_uni_stark::prove(&cfg, &air, b.trace, &b.public_values).unwrap();
        let bytes = evm::encode(&proof);
        evm::verify(&bytes, &b.public_values, &prog).unwrap();
        let recs: Vec<u8> = b.records.iter().flat_map(record_bytes).collect();
        eprintln!("batch{k}: items {} proof {} bytes recs {} wds {} prove {:?}", items.len(), bytes.len(), recs.len(), wds.len(), t.elapsed());
        std::fs::write(format!("{out}/batch{k}.proof.hex"), hex(&bytes)).unwrap();
        std::fs::write(format!("{out}/batch{k}.root"), limbs(&b.public_values[8..16])).unwrap();
        std::fs::write(format!("{out}/batch{k}.recs.hex"), hex(&recs)).unwrap();
        std::fs::write(format!("{out}/batch{k}.wds.hex"), hex(&wds)).unwrap();
        std::fs::write(format!("{out}/batch{k}.pv"), limbs(&b.public_values)).unwrap();
    };
    emit(1, &dep, vec![], &mut tree, &mut rng);

    let mut items = Vec::new();
    let mut wds = Vec::new();
    for ((k, note, idx), rcp) in owned.iter().zip(&recipients) {
        let out_note = Note { value: 0, rho: core::array::from_fn(|_| F::from_u32(rng.random_range(0..1 << 30))), own: SpendKey::random(&mut rng).own(&h) };
        let ext = ext_of(chain_id, &pool, rcp, &relayer, fee);
        items.push(Item::Withdraw { key: k.clone(), note: note.clone(), leaf_index: *idx, out: out_note, amount: note.value, ext });
        wds.extend_from_slice(rcp);
        wds.extend_from_slice(&relayer);
        wds.extend(fee.to_be_bytes());
    }
    pad_items(&mut items, &mut rng, &h);
    emit(2, &items, wds, &mut tree, &mut rng);

    // batch3: a double spend of note 0 (valid proof; only the contract's nullifier set stops it).
    let (k, note, idx) = &owned[0];
    let out_note = Note { value: 0, rho: [F::ONE; 4], own: SpendKey::random(&mut rng).own(&h) };
    let ext = ext_of(chain_id, &pool, &recipients[0], &relayer, fee);
    let mut w3 = recipients[0].clone();
    w3.extend_from_slice(&relayer);
    w3.extend(fee.to_be_bytes());
    let it = vec![Item::Withdraw { key: k.clone(), note: note.clone(), leaf_index: *idx, out: out_note, amount: note.value, ext }];
    emit(3, &it, w3, &mut tree, &mut rng);
}
