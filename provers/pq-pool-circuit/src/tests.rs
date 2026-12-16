use super::*;
use p3_air::check_all_constraints;
use p3_symmetric::Permutation;
use rand::SeedableRng;
use rand::rngs::StdRng;

fn rng() -> StdRng {
    StdRng::seed_from_u64(7)
}

/// A pool with one deposited note per key, ready to be spent.
fn setup(n: usize, rng: &mut StdRng) -> (Tree, Vec<(SpendKey, Note, u64)>) {
    let h = Hasher::default();
    let mut tree = Tree::default();
    let mut owned = Vec::new();
    let mut items = Vec::new();
    for i in 0..n {
        let key = SpendKey::random(rng);
        let note = Note { value: 1000 + i as u32, rho: core::array::from_fn(|_| F::from_u32(rng.random_range(0..1 << 30))), own: key.own(&h) };
        owned.push((key, note.clone(), i as u64));
        items.push(Item::Deposit { note });
    }
    pad_items(&mut items, rng, &h);
    let b = build_batch(&mut tree, &items, rng);
    assert!(check_all_constraints(&PoolAir::default(), &b.trace, &b.public_values, Some(5)).failures.is_empty());
    (tree, owned)
}

fn withdraw(key: &SpendKey, note: &Note, idx: u64, amount: u32, rng: &mut StdRng) -> Item {
    let h = Hasher::default();
    let change_key = SpendKey::random(rng);
    let out = Note { value: note.value - amount, rho: [F::from_u32(9); 4], own: change_key.own(&h) };
    Item::Withdraw { key: key.clone(), note: note.clone(), leaf_index: idx, out, amount, ext: core::array::from_fn(|j| F::from_u32(11 * (j as u32 + 1))) }
}

fn failures(items: &[Item], tree: &mut Tree, rng: &mut StdRng, tweak: impl FnOnce(&mut Batch)) -> usize {
    let mut b = build_batch(tree, items, rng);
    tweak(&mut b);
    check_all_constraints(&PoolAir::default(), &b.trace, &b.public_values, Some(5)).failures.len()
}

#[test]
fn air_poseidon2_matches_reference_permutation() {
    let h = Hasher::default();
    let p = p3_koala_bear::default_koalabear_poseidon2_16();
    let mut r = rng();
    for _ in 0..4 {
        let x: [F; 16] = core::array::from_fn(|_| F::from_u32(r.random_range(0..F::ORDER_U32)));
        assert_eq!(h.perm(x), p.permute(x));
    }
}

#[test]
fn honest_withdrawals_and_deposits_satisfy_air() {
    let mut r = rng();
    let (mut tree, owned) = setup(3, &mut r);
    let h = Hasher::default();
    let mut items: Vec<Item> = owned.iter().map(|(k, n, i)| withdraw(k, n, *i, 400, &mut r)).collect();
    let k = SpendKey::random(&mut r);
    items.push(Item::Deposit { note: Note { value: 77, rho: [F::ONE; 4], own: k.own(&h) } });
    let b = build_batch(&mut tree, &items, &mut r);
    let rep = check_all_constraints(&PoolAir::default(), &b.trace, &b.public_values, Some(5));
    assert!(rep.failures.is_empty(), "{:?}", rep.failures);
    assert_eq!(b.records.len(), 4);
    assert_eq!(b.records[3].flag, 1);
    assert_eq!(b.public_values[PV_LEAF_START], F::from_u32(4));
}

#[test]
fn overspend_is_rejected() {
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (k, n, i) = &owned[0];
    let mut it = withdraw(k, n, *i, 100, &mut r);
    if let Item::Withdraw { amount, .. } = &mut it {
        *amount = 101; // change still says value - 100
    }
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn value_wraparound_is_rejected() {
    // v_out + amount = v_in mod p with a huge amount: range checks must catch it.
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (k, n, i) = &owned[0];
    let h = Hasher::default();
    let p = F::ORDER_U32;
    let amount = p - 1; // v_out = v_in + 1 - p  ==  v_in + 1 (mod p)
    let out = Note { value: n.value + 1, rho: [F::ZERO; 4], own: SpendKey::random(&mut r).own(&h) };
    let it = Item::Withdraw { key: k.clone(), note: n.clone(), leaf_index: *i, out, amount, ext: [F::ZERO; 8] };
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn note_not_in_tree_is_rejected() {
    let mut r = rng();
    let (mut tree, owned) = setup(2, &mut r);
    let (k, n, _) = &owned[0];
    let it = withdraw(k, n, 1, 10, &mut r); // wrong leaf index
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn wrong_spend_key_is_rejected() {
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (_, n, i) = &owned[0];
    let thief = SpendKey::random(&mut r);
    let it = withdraw(&thief, n, *i, 10, &mut r);
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn reusing_a_signature_for_other_ext_is_rejected() {
    // The prover saw the owner's signature on (ext, cm_out) and tries ext2: for every bit where the new message
    // differs it lacks the secret, so it substitutes a random one.
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (k, n, i) = &owned[0];
    let h = Hasher::default();
    let honest = withdraw(k, n, *i, 10, &mut r);
    let Item::Withdraw { out, ext, .. } = &honest else { unreachable!() };
    let mut ext2 = *ext;
    ext2[7] = F::from_u32(5);
    let b1 = msg_bits(&msg_digest(&h, ext, &h.commit(out)));
    let b2 = msg_bits(&msg_digest(&h, &ext2, &h.commit(out)));
    let mut forged = k.clone();
    for j in 0..MSG_BITS {
        if b1[j] != b2[j] {
            forged.lamport_sk[j][b2[j] as usize] = random_digest(&mut r);
        }
    }
    let it = Item::Withdraw { key: forged, note: n.clone(), leaf_index: *i, out: out.clone(), amount: 10, ext: ext2 };
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn redirecting_change_is_rejected() {
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (k, n, i) = &owned[0];
    let h = Hasher::default();
    let honest = withdraw(k, n, *i, 10, &mut r);
    let Item::Withdraw { out, ext, .. } = &honest else { unreachable!() };
    let thief_out = Note { own: SpendKey::random(&mut r).own(&h), ..out.clone() };
    let b1 = msg_bits(&msg_digest(&h, ext, &h.commit(out)));
    let b2 = msg_bits(&msg_digest(&h, ext, &h.commit(&thief_out)));
    let mut forged = k.clone();
    for j in 0..MSG_BITS {
        if b1[j] != b2[j] {
            forged.lamport_sk[j][b2[j] as usize] = random_digest(&mut r);
        }
    }
    let it = Item::Withdraw { key: forged, note: n.clone(), leaf_index: *i, out: thief_out, amount: 10, ext: *ext };
    assert!(failures(&[it], &mut tree, &mut r, |_| {}) > 0);
}

#[test]
fn public_values_are_bound() {
    let mut r = rng();
    let (tree0, owned) = setup(2, &mut r);
    let base = |r: &mut StdRng| -> Vec<Item> { owned.iter().map(|(k, n, i)| withdraw(k, n, *i, 5, r)).collect() };
    for idx in [PV_OLD_ROOT + 3, PV_NEW_ROOT, PV_LEAF_START, PV_CHAIN + 7] {
        let mut tree = Tree::default();
        // Rebuild the same starting tree.
        for l in 0..tree0.len {
            tree.append(tree0.leaf(l));
        }
        let items = base(&mut r);
        assert!(failures(&items, &mut tree, &mut r, |b| b.public_values[idx] += F::ONE) > 0, "pv {idx}");
    }
}

#[test]
fn tampered_trace_cells_are_rejected() {
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let (k, n, i) = &owned[0];
    let items = vec![withdraw(k, n, *i, 10, &mut r)];
    let b = build_batch(&mut tree, &items, &mut r);
    for (row, col) in [(R_CHAIN, C_CHAIN), (R_INS + 5, C_HOLD + 2), (R_RANGE + 3, C_ACC), (100, C_BIT), (R_REC2, cin(2)), (511, C_POS), (R_MSG, C_NF + 1), (R_KEY + 3, C_EXT + 7), (R_REC2, cin(5))] {
        let mut t = b.trace.clone();
        t.values[row * WIDTH + col] += F::ONE;
        let rep = check_all_constraints(&PoolAir::default(), &t, &b.public_values, Some(1));
        assert!(!rep.failures.is_empty(), "row {row} col {col}");
    }
}

#[test]
fn prove_and_verify_two_withdrawals() {
    let mut r = rng();
    let (mut tree, owned) = setup(2, &mut r);
    let items: Vec<Item> = owned.iter().map(|(k, n, i)| withdraw(k, n, *i, 250, &mut r)).collect();
    let b = build_batch(&mut tree, &items, &mut r);
    let cfg = config::config(config::DEFAULT);
    let air = PoolAir::default();
    let proof = p3_uni_stark::prove(&cfg, &air, b.trace, &b.public_values).unwrap();
    p3_uni_stark::verify(&cfg, &air, &proof, &b.public_values).unwrap();
    let mut bad = b.public_values.clone();
    bad[PV_CHAIN] += F::ONE;
    assert!(p3_uni_stark::verify(&cfg, &air, &proof, &bad).is_err());
}

#[test]
fn signed_message_is_248_bits_and_layout_fits() {
    assert_eq!(MSG_BITS, 248);
    assert!(R_RANGE + 3 * RANGE_ROWS <= BLOCK);
    let h = Hasher::default();
    let m = msg_digest(&h, &[F::ONE; 8], &[F::TWO; 8]);
    assert_eq!(msg_bits(&m).len(), 248);
}

fn evm_fixture(n: usize) -> (Vec<u8>, Vec<F>) {
    let mut r = rng();
    let (mut tree, owned) = setup(n, &mut r);
    let items: Vec<Item> = owned.iter().map(|(k, nn, i)| withdraw(k, nn, *i, 3, &mut r)).collect();
    let b = build_batch(&mut tree, &items, &mut r);
    let cfg = config::config(evm::PARAMS);
    let proof = p3_uni_stark::prove(&cfg, &PoolAir::default(), b.trace, &b.public_values).unwrap();
    (evm::encode(&proof), b.public_values)
}

#[test]
fn evm_reference_verifier_accepts_real_proofs() {
    let prog = evm::Program::compile();
    eprintln!("program: {} ops, {} regs, {} consts, {} constraints", prog.code.len(), prog.n_regs, prog.consts.len(), prog.n_constraints);
    for n in [1, 2] {
        let (bytes, pv) = evm_fixture(n);
        evm::verify(&bytes, &pv, &prog).unwrap();
    }
}

#[test]
fn evm_reference_verifier_rejects_tampering() {
    let prog = evm::Program::compile();
    let (bytes, pv) = evm_fixture(1);
    let mut bad_pv = pv.clone();
    bad_pv[PV_CHAIN + 2] += F::ONE;
    assert!(evm::verify(&bytes, &bad_pv, &prog).is_err());
    let open = 65;
    let rows = 65 + evm::OPEN_BYTES + 32 * evm::schedule(10).len() + 24;
    for off in [1, 40, open + 7, open + evm::OPEN_BYTES - 3, rows - 10, rows + 5, rows + 4 * WIDTH + 1, bytes.len() - 1, bytes.len() - 40] {
        let mut b = bytes.clone();
        b[off] ^= 1;
        assert!(evm::verify(&b, &pv, &prog).is_err(), "offset {off}");
    }
    assert!(evm::verify(&bytes[..bytes.len() - 1], &pv, &prog).is_err());
}

#[test]
fn evm_program_vanishes_on_trace_rows() {
    let prog = evm::Program::compile();
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let items: Vec<Item> = owned.iter().map(|(k, nn, i)| withdraw(k, nn, *i, 3, &mut r)).collect();
    let b = build_batch(&mut tree, &items, &mut r);
    let table = periodic_table();
    let h = b.trace.values.len() / WIDTH;
    let alpha = config::EF::from(F::from_u32(7));
    for row in [0usize, 1, 2, 3, 5, 300, R_KEY, R_MSG, R_INS + 3, R_RANGE + 2, 900] {
        let lo: Vec<config::EF> = b.trace.values[row * WIDTH..(row + 1) * WIDTH].iter().map(|&x| config::EF::from(x)).collect();
        let nr = (row + 1) % h;
        let nx: Vec<config::EF> = b.trace.values[nr * WIDTH..(nr + 1) * WIDTH].iter().map(|&x| config::EF::from(x)).collect();
        let per: Vec<config::EF> = table.iter().map(|c| config::EF::from(c[row % BLOCK])).collect();
        let one = config::EF::ONE;
        let z = config::EF::ZERO;
        let sels = [if row == 0 { one } else { z }, if row == h - 1 { one } else { z }, if row == h - 1 { z } else { one }];
        let v = prog.eval(&lo, &nx, &b.public_values, &per, sels, alpha);
        assert_eq!(v, z, "row {row}");
        for col in [1usize, 17, 50, 100, 140, 163, C_ACC, C_CHAIN + 3] {
            let mut lo2 = lo.clone();
            lo2[col] += one;
            let v2 = prog.eval(&lo2, &nx, &b.public_values, &per, sels, alpha);
            if col < P2W {
                assert_ne!(v2, z, "row {row} col {col}");
            }
        }
    }
}

#[test]
fn poseidon2_internal_columns_are_constrained() {
    let mut r = rng();
    let (mut tree, owned) = setup(1, &mut r);
    let items: Vec<Item> = owned.iter().map(|(k, nn, i)| withdraw(k, nn, *i, 3, &mut r)).collect();
    let b = build_batch(&mut tree, &items, &mut r);
    let mut bad = Vec::new();
    for col in [16usize, 17, 40, 60, 80, 100, 120, 140, 150, 160, 163] {
        let mut t = b.trace.clone();
        t.values[5 * WIDTH + col] += F::ONE;
        let rep = check_all_constraints(&PoolAir::default(), &t, &b.public_values, Some(1));
        if rep.failures.is_empty() {
            bad.push(col);
        }
    }
    assert!(bad.is_empty(), "unconstrained poseidon2 columns: {bad:?}");
}
