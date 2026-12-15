#![allow(deprecated, reason = "p3-poseidon2-air is deprecated upstream but is the Poseidon2 AIR at the pinned commit")]
//! Batched pool-v2 statement as one Plonky3 AIR. See docs/pq-pool-v2-circuit.md for the full specification.
//!
//! One block of BLOCK = 1024 rows per batch item (withdrawal, deposit or padding); every row is one Poseidon2
//! (KoalaBear, width 16, standard constants) permutation plus 54 auxiliary columns. Periodic columns (period
//! BLOCK) select which wiring constraints apply on each row.
//!
//! Per item the AIR proves:
//! - one-time spend authorization: a Lamport signature (248 bits) under the note's auth key on
//!   msg = P(TAG_MSG, C(ext[8], cm_out[8]))[0..8], so whoever proves the batch cannot redirect funds or change;
//! - key derivation: (npk, nf) = P(TAG_KEY, nk[8]); own = C(npk, auth_pk); cm_in = P(TAG_CM, v_in, rho[4], own[8]);
//! - Merkle membership of cm_in in the batch's old root (depth 20; withdrawals only);
//! - cm_out = P(TAG_CM, v_out, rho_out[4], own_out[8]);
//! - balance: withdrawal v_in = v_out + amount, deposit v_out = amount; all three values < 2^28 (range checked);
//! - record r = P(TAG_REC, flag, amount, nf[4], C(ext[8], cm_out[8])), chain' = C(chain, r);
//! - append cm_out at leaf position leaf_start + j: old path from the empty leaf must give the current root,
//!   the new path gives the next root; positions increase by one per block.
//! Public values: old_root[8], new_root[8], leaf_start, chain_final[8].

use std::borrow::{Borrow, BorrowMut};
use std::borrow::Cow;
use std::collections::HashMap;
use std::mem::MaybeUninit;

use p3_air::{Air, AirBuilder, BaseAir, WindowAccess};
use p3_field::{PrimeCharacteristicRing, PrimeField32};
use p3_koala_bear::{
    GenericPoseidon2LinearLayersKoalaBear, KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL,
    KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL, KOALABEAR_POSEIDON2_RC_16_INTERNAL, KoalaBear,
};
use p3_matrix::dense::RowMajorMatrix;
use p3_poseidon2_air::{Poseidon2Air, Poseidon2Cols, RoundConstants, generate_trace_rows_for_perm};
use p3_uni_stark::SubAirBuilder;
use rand::{Rng, RngExt};

pub mod config;
pub mod evm;

pub type F = KoalaBear;
pub type Digest = [F; 8];

pub const DEPTH: usize = 20;
pub const BLOCK: usize = 1024;
pub const LIMBS: usize = 8;
pub const LIMB_BITS: usize = 31;
pub const MSG_BITS: usize = LIMBS * LIMB_BITS; // 248
pub const VALUE_BITS: usize = 28;
pub const MAX_VALUE: u32 = (1 << VALUE_BITS) - 1;

pub const TAG_KEY: u32 = 1;
pub const TAG_CM: u32 = 2;
pub const TAG_REC: u32 = 3;
pub const TAG_MSG: u32 = 4;
pub const TAG_LH: u32 = 5;

// Row offsets inside a block.
pub const R_KEY: usize = 3 * MSG_BITS; // 744
pub const R_OWN: usize = R_KEY + 1;
pub const R_CMIN: usize = R_KEY + 2;
pub const R_MEM: usize = R_KEY + 3; // 20 rows
pub const R_CMOUT: usize = R_MEM + DEPTH; // 767
pub const R_REC1: usize = R_CMOUT + 1;
pub const R_MSG: usize = R_CMOUT + 2;
pub const R_REC2: usize = R_CMOUT + 3;
pub const R_CHAIN: usize = R_CMOUT + 4; // 771
pub const R_INS: usize = R_CHAIN + 1; // 40 rows: O_l at R_INS + 2l, N_l at R_INS + 2l + 1
pub const R_RANGE: usize = R_INS + 2 * DEPTH; // 812, 3 segments of 7 rows
pub const RANGE_ROWS: usize = VALUE_BITS / 4;
const _: () = assert!(R_RANGE + 3 * RANGE_ROWS <= BLOCK);

// Columns.
pub const P2W: usize = core::mem::size_of::<Poseidon2Cols<u8, 16, 3, 0, 4, 20>>(); // 164
pub const fn cin(k: usize) -> usize {
    k
}
pub const fn cout(k: usize) -> usize {
    P2W - 16 + k
}
pub const C_BIT: usize = P2W;
pub const C_B1: usize = P2W + 1;
pub const C_B2: usize = P2W + 2;
pub const C_B3: usize = P2W + 3;
pub const C_ACC: usize = P2W + 4;
pub const C_POS: usize = P2W + 5;
pub const C_FLAG: usize = P2W + 6;
pub const C_VIN: usize = P2W + 7;
pub const C_VOUT: usize = P2W + 8;
pub const C_AMT: usize = P2W + 9;
pub const C_EXT: usize = P2W + 10; // 8
pub const C_MSG: usize = P2W + 18; // 8
pub const C_HOLD: usize = P2W + 26; // 8
pub const C_ROOT: usize = P2W + 34; // 8
pub const C_CHAIN: usize = P2W + 42; // 8
pub const C_NF: usize = P2W + 50; // 4
pub const WIDTH: usize = P2W + 54;

// Public values.
pub const PV_OLD_ROOT: usize = 0;
pub const PV_NEW_ROOT: usize = 8;
pub const PV_LEAF_START: usize = 16;
pub const PV_CHAIN: usize = 17;
pub const NUM_PV: usize = 25;

// Periodic selector columns (period BLOCK).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(usize)]
pub enum Sel {
    Row0,
    H,
    Ms,
    Hlf,
    Hlr,
    La,
    Lend0,
    Lend1,
    Lend2,
    Lend3,
    Lend4,
    Lend5,
    Lend6,
    Lend7,
    Ah,
    Acc,
    Hc,
    Key,
    Oc,
    Cmin,
    Root,
    Cmout,
    R2,
    Ch,
    Chu,
    Msg,
    O0,
    On,
    No,
    Pow2,
    O19,
    N19,
    Rf,
    Rs,
    Re0,
    Re1,
    Re2,
    Inb,
    End,
}
pub const NUM_SEL: usize = Sel::End as usize + 1;

pub fn periodic_table() -> Vec<Vec<F>> {
    let mut t = vec![vec![F::ZERO; BLOCK]; NUM_SEL];
    let mut set = |s: Sel, r: usize| t[s as usize][r] = F::ONE;
    set(Sel::Row0, 0);
    for i in 0..MSG_BITS {
        let (h, l, a) = (3 * i, 3 * i + 1, 3 * i + 2);
        set(Sel::H, h);
        set(Sel::Ms, h);
        set(if i % LIMB_BITS == 0 { Sel::Hlf } else { Sel::Hlr }, h);
        set(Sel::La, l);
        if i % LIMB_BITS == LIMB_BITS - 1 {
            set([Sel::Lend0, Sel::Lend1, Sel::Lend2, Sel::Lend3, Sel::Lend4, Sel::Lend5, Sel::Lend6, Sel::Lend7][i / LIMB_BITS], l);
        }
        set(Sel::Ah, a);
        set(Sel::Acc, l);
        set(Sel::Acc, a);
        set(Sel::Hc, h);
        set(Sel::Hc, l);
    }
    set(Sel::Key, R_KEY);
    set(Sel::Oc, R_OWN);
    set(Sel::Hc, R_OWN);
    set(Sel::Cmin, R_CMIN);
    set(Sel::Ms, R_CMIN);
    set(Sel::Hc, R_CMIN);
    for l in 0..DEPTH {
        if l + 1 < DEPTH {
            set(Sel::Ms, R_MEM + l);
        }
        set(Sel::Hc, R_MEM + l);
    }
    set(Sel::Root, R_MEM + DEPTH - 1);
    set(Sel::Cmout, R_CMOUT);
    set(Sel::R2, R_REC1);
    set(Sel::Hc, R_REC1);
    set(Sel::Ch, R_REC2);
    set(Sel::Hc, R_REC2);
    set(Sel::Chu, R_CHAIN);
    set(Sel::Hc, R_CHAIN);
    set(Sel::Msg, R_MSG);
    set(Sel::Hc, R_MSG);
    set(Sel::O0, R_INS);
    for l in 0..DEPTH {
        set(Sel::On, R_INS + 2 * l);
        if l + 1 < DEPTH {
            set(Sel::No, R_INS + 2 * l + 1);
        }
    }
    set(Sel::O19, R_INS + 2 * DEPTH - 2);
    set(Sel::N19, R_INS + 2 * DEPTH - 1);
    for s in 0..3 {
        let base = R_RANGE + s * RANGE_ROWS;
        set(Sel::Rf, base);
        for r in 0..RANGE_ROWS - 1 {
            set(Sel::Rs, base + r);
        }
        set([Sel::Re0, Sel::Re1, Sel::Re2][s], base + RANGE_ROWS - 1);
    }
    for r in 0..BLOCK - 1 {
        set(Sel::Inb, r);
    }
    set(Sel::End, BLOCK - 1);
    for l in 0..DEPTH - 1 {
        t[Sel::Pow2 as usize][R_INS + 2 * l + 1] = F::from_u32(1 << (l + 1));
    }
    t
}

pub type P2Air = Poseidon2Air<F, GenericPoseidon2LinearLayersKoalaBear, 16, 3, 0, 4, 20>;
type P2Cols<T> = Poseidon2Cols<T, 16, 3, 0, 4, 20>;

pub fn round_constants() -> RoundConstants<F, 16, 4, 20> {
    RoundConstants::new(
        KOALABEAR_POSEIDON2_RC_16_EXTERNAL_INITIAL,
        KOALABEAR_POSEIDON2_RC_16_INTERNAL,
        KOALABEAR_POSEIDON2_RC_16_EXTERNAL_FINAL,
    )
}

pub struct PoolAir {
    p2: P2Air,
    periodic: Vec<Vec<F>>,
}

impl Default for PoolAir {
    fn default() -> Self {
        Self { p2: P2Air::new(round_constants()), periodic: periodic_table() }
    }
}

impl BaseAir<F> for PoolAir {
    fn width(&self) -> usize {
        WIDTH
    }
    fn main_next_row_columns(&self) -> Vec<usize> {
        (0..16).chain(P2W..WIDTH).collect()
    }
    fn max_constraint_degree(&self) -> Option<usize> {
        Some(3)
    }
    fn num_public_values(&self) -> usize {
        NUM_PV
    }
    fn num_periodic_columns(&self) -> usize {
        NUM_SEL
    }
    fn periodic_columns(&self) -> Cow<'_, [Vec<F>]> {
        Cow::Borrowed(&self.periodic)
    }
}

impl<AB: AirBuilder<F = F>> Air<AB> for PoolAir {
    fn eval(&self, b: &mut AB) {
        {
            let mut sub = SubAirBuilder::<AB, P2Air, AB::Var>::new(b, 0..P2W);
            self.p2.eval(&mut sub);
        }
        let main = b.main();
        let l: Vec<AB::Expr> = main.current_slice().iter().map(|&v| v.into()).collect();
        let n: Vec<AB::Expr> = main.next_slice().iter().map(|&v| v.into()).collect();
        let pv: Vec<AB::Expr> = b.public_values().iter().map(|&v| v.into()).collect();
        let pe: Vec<AB::Expr> = b.periodic_values().iter().map(|&v| v.into()).collect();
        let s = |x: Sel| pe[x as usize].clone();
        let k = |x: u32| AB::Expr::from_u32(x);
        let tr = b.is_transition();
        let one = AB::Expr::ONE;
        let flag = l[C_FLAG].clone();
        let nib = |r: &[AB::Expr]| {
            r[C_BIT].clone() * k(8) + r[C_B1].clone() * k(4) + r[C_B2].clone() * k(2) + r[C_B3].clone()
        };
        // Merkle step: cur goes left when bit = 0, right when bit = 1 (bit and inputs of the receiving row).
        let step = |b: &mut AB, sel: AB::Expr, bit: &AB::Expr, inp: &[AB::Expr], cur: &[AB::Expr]| {
            for i in 0..8 {
                b.when(sel.clone()).assert_zero(
                    inp[i].clone() + bit.clone() * (inp[8 + i].clone() - inp[i].clone()) - cur[i].clone(),
                );
            }
        };
        let o = |r: &[AB::Expr], i: usize| r[cout(i)].clone();

        // Booleans everywhere.
        for c in [C_BIT, C_B1, C_B2, C_B3, C_FLAG] {
            b.assert_bool(l[c].clone());
        }

        // Row 0: Lamport accumulator IV and balance.
        for i in 0..8 {
            b.when(s(Sel::Row0)).assert_zero(l[C_HOLD + i].clone());
        }
        b.when(s(Sel::Row0)).assert_zero(
            (one.clone() - flag.clone()) * (l[C_VIN].clone() - l[C_VOUT].clone() - l[C_AMT].clone())
                + flag.clone() * (l[C_VOUT].clone() - l[C_AMT].clone()),
        );

        // Lamport: H rows hash a revealed secret, L rows place it by message bit, A rows fold the leaf.
        b.when(s(Sel::H)).assert_eq(l[cin(0)].clone(), k(TAG_LH));
        for i in 9..16 {
            b.when(s(Sel::H)).assert_zero(l[cin(i)].clone());
        }
        let cur_o: Vec<AB::Expr> = (0..8).map(|i| o(&l, i)).collect();
        step(b, s(Sel::Ms), &n[C_BIT], &n[0..16], &cur_o);
        b.when(s(Sel::Hlf)).assert_eq(n[C_ACC].clone(), n[C_BIT].clone());
        b.when(s(Sel::Hlr)).assert_eq(n[C_ACC].clone(), l[C_ACC].clone() * k(2) + n[C_BIT].clone());
        for i in 0..8 {
            b.when(s(Sel::La)).assert_eq(n[cin(i)].clone(), l[C_HOLD + i].clone());
            b.when(s(Sel::La)).assert_eq(n[cin(8 + i)].clone(), o(&l, i));
            b.when(s(Sel::Ah)).assert_eq(n[C_HOLD + i].clone(), o(&l, i));
            b.when(s(Sel::Hc)).assert_eq(n[C_HOLD + i].clone(), l[C_HOLD + i].clone());
        }
        for (j, sel) in [Sel::Lend0, Sel::Lend1, Sel::Lend2, Sel::Lend3, Sel::Lend4, Sel::Lend5, Sel::Lend6, Sel::Lend7].into_iter().enumerate() {
            b.when(s(sel)).assert_eq(l[C_ACC].clone(), l[C_MSG + j].clone());
        }
        b.when(s(Sel::Acc)).assert_eq(n[C_ACC].clone(), l[C_ACC].clone());

        // KEY row: (npk, nf) = P(TAG_KEY, nk); OWN = C(npk, auth_pk); hold := nf.
        b.when(s(Sel::Key)).assert_eq(l[cin(0)].clone(), k(TAG_KEY));
        for i in 9..16 {
            b.when(s(Sel::Key)).assert_zero(l[cin(i)].clone());
        }
        for i in 0..8 {
            b.when(s(Sel::Key)).assert_eq(n[cin(i)].clone(), o(&l, i));
            b.when(s(Sel::Key)).assert_eq(n[cin(8 + i)].clone(), l[C_HOLD + i].clone());
            b.when(s(Sel::Key)).assert_eq(n[C_HOLD + i].clone(), o(&l, 8 + i));
            if i < 4 {
                b.when(s(Sel::Key)).assert_eq(l[C_NF + i].clone(), o(&l, 8 + i));
            }
            // OWN -> CM_IN: own goes into the note commitment.
            b.when(s(Sel::Oc)).assert_eq(n[cin(6 + i)].clone(), o(&l, i));
        }
        // CM_IN and CM_OUT: P(TAG_CM, v, rho[4], own[8], 0, 0).
        for (sel, v) in [(Sel::Cmin, C_VIN), (Sel::Cmout, C_VOUT)] {
            b.when(s(sel)).assert_eq(l[cin(0)].clone(), k(TAG_CM));
            b.when(s(sel)).assert_eq(l[cin(1)].clone(), l[v].clone());
            b.when(s(sel)).assert_zero(l[cin(14)].clone());
            b.when(s(sel)).assert_zero(l[cin(15)].clone());
        }
        // Membership root (withdrawals only).
        for i in 0..8 {
            b.when(s(Sel::Root) * (one.clone() - flag.clone()))
                .assert_eq(o(&l, i), pv[PV_OLD_ROOT + i].clone());
        }
        // CM_OUT -> REC1: rec1 = C(ext[8], cm_out[8]); hold := cm_out.
        for i in 0..8 {
            b.when(s(Sel::Cmout)).assert_eq(n[cin(i)].clone(), l[C_EXT + i].clone());
            b.when(s(Sel::Cmout)).assert_eq(n[cin(8 + i)].clone(), o(&l, i));
            b.when(s(Sel::Cmout)).assert_eq(n[C_HOLD + i].clone(), o(&l, i));
        }
        // REC1 -> MSG: P(TAG_MSG, rec1[8], 0..).
        b.when(s(Sel::R2)).assert_eq(n[cin(0)].clone(), k(TAG_MSG));
        for i in 0..8 {
            b.when(s(Sel::R2)).assert_eq(n[cin(1 + i)].clone(), o(&l, i));
        }
        for i in 9..16 {
            b.when(s(Sel::R2)).assert_zero(n[cin(i)].clone());
        }
        // MSG row: msg = out[0..8]; MSG -> REC2: P(TAG_REC, flag, amount, nf[4], rec1[8], 0).
        b.when(s(Sel::Msg)).assert_eq(n[cin(0)].clone(), k(TAG_REC));
        b.when(s(Sel::Msg)).assert_eq(n[cin(1)].clone(), flag.clone());
        b.when(s(Sel::Msg)).assert_eq(n[cin(2)].clone(), l[C_AMT].clone());
        for i in 0..4 {
            b.when(s(Sel::Msg)).assert_eq(n[cin(3 + i)].clone(), l[C_NF + i].clone());
        }
        for i in 0..8 {
            b.when(s(Sel::Msg)).assert_eq(o(&l, i), l[C_MSG + i].clone());
            b.when(s(Sel::Msg)).assert_eq(n[cin(7 + i)].clone(), l[cin(1 + i)].clone());
        }
        b.when(s(Sel::Msg)).assert_zero(n[cin(15)].clone());
        // REC2 -> CHAIN: C(chain, r); CHAIN row updates the chain carry.
        for i in 0..8 {
            b.when(s(Sel::Ch)).assert_eq(n[cin(i)].clone(), l[C_CHAIN + i].clone());
            b.when(s(Sel::Ch)).assert_eq(n[cin(8 + i)].clone(), o(&l, i));
            b.when(s(Sel::Chu)).assert_eq(n[C_CHAIN + i].clone(), o(&l, i));
            b.when(tr.clone() * (one.clone() - s(Sel::Chu)))
                .assert_eq(n[C_CHAIN + i].clone(), l[C_CHAIN + i].clone());
        }
        // Insertion: O chain (empty leaf -> current root) and N chain (cm_out -> next root), interleaved.
        for i in 0..8 {
            b.when(s(Sel::O0)).assert_zero(
                l[cin(i)].clone() + l[C_BIT].clone() * (l[cin(8 + i)].clone() - l[cin(i)].clone()),
            );
        }
        b.when(s(Sel::O0)).assert_eq(l[C_ACC].clone(), l[C_BIT].clone());
        let hold: Vec<AB::Expr> = (0..8).map(|i| l[C_HOLD + i].clone()).collect();
        step(b, s(Sel::On) + s(Sel::No), &n[C_BIT], &n[0..16], &hold);
        let nb = n[C_BIT].clone();
        for i in 0..8 {
            b.when(s(Sel::On)).assert_zero(
                (one.clone() - nb.clone()) * (n[cin(8 + i)].clone() - l[cin(8 + i)].clone())
                    + nb.clone() * (n[cin(i)].clone() - l[cin(i)].clone()),
            );
            b.when(s(Sel::On) + s(Sel::No)).assert_eq(n[C_HOLD + i].clone(), o(&l, i));
            b.when(s(Sel::O19)).assert_eq(o(&l, i), l[C_ROOT + i].clone());
            b.when(s(Sel::N19)).assert_eq(n[C_ROOT + i].clone(), o(&l, i));
            b.when(tr.clone() * (one.clone() - s(Sel::N19)))
                .assert_eq(n[C_ROOT + i].clone(), l[C_ROOT + i].clone());
        }
        b.when(s(Sel::On)).assert_eq(n[C_BIT].clone(), l[C_BIT].clone());
        b.when(s(Sel::On)).assert_eq(n[C_ACC].clone(), l[C_ACC].clone());
        b.when(s(Sel::No)).assert_eq(n[C_ACC].clone(), l[C_ACC].clone() + s(Sel::Pow2) * n[C_BIT].clone());
        b.when(s(Sel::N19)).assert_eq(l[C_ACC].clone(), l[C_POS].clone());

        // Range checks: 7 nibbles (28 bits) each for v_in, v_out, amount.
        b.when(s(Sel::Rf)).assert_eq(l[C_ACC].clone(), nib(&l));
        b.when(s(Sel::Rs)).assert_eq(n[C_ACC].clone(), l[C_ACC].clone() * k(16) + nib(&n));
        b.when(s(Sel::Re0)).assert_eq(l[C_ACC].clone(), l[C_VIN].clone());
        b.when(s(Sel::Re1)).assert_eq(l[C_ACC].clone(), l[C_VOUT].clone());
        b.when(s(Sel::Re2)).assert_eq(l[C_ACC].clone(), l[C_AMT].clone());

        // Block constants, positions, boundaries.
        for c in [C_FLAG, C_VIN, C_VOUT, C_AMT, C_POS].into_iter().chain(C_EXT..C_EXT + 8).chain(C_MSG..C_MSG + 8).chain(C_NF..C_NF + 4) {
            b.when(s(Sel::Inb)).assert_eq(n[c].clone(), l[c].clone());
        }
        b.when(tr * s(Sel::End)).assert_eq(n[C_POS].clone(), l[C_POS].clone() + one);
        b.when_first_row().assert_eq(l[C_POS].clone(), pv[PV_LEAF_START].clone());
        for i in 0..8 {
            b.when_first_row().assert_eq(l[C_ROOT + i].clone(), pv[PV_OLD_ROOT + i].clone());
            b.when_first_row().assert_zero(l[C_CHAIN + i].clone());
            b.when_last_row().assert_eq(l[C_ROOT + i].clone(), pv[PV_NEW_ROOT + i].clone());
            b.when_last_row().assert_eq(l[C_CHAIN + i].clone(), pv[PV_CHAIN + i].clone());
        }
    }
}

// ---------------------------------------------------------------- native model

/// Poseidon2 permutation computed through the AIR's own trace generator, so the native model and the AIR
/// agree by construction. Returns the output state; also writes the permutation columns into the row if given.
pub fn perm_into(row: Option<&mut [F]>, input: [F; 16], rc: &RoundConstants<F, 16, 4, 20>) -> [F; 16] {
    let mut buf = [F::ZERO; P2W];
    {
        // SAFETY: MaybeUninit<F> has the same layout as F; every column is written by the generator.
        let mu: &mut [MaybeUninit<F>] = unsafe { core::slice::from_raw_parts_mut(buf.as_mut_ptr().cast(), P2W) };
        let cols: &mut P2Cols<MaybeUninit<F>> = mu.borrow_mut();
        generate_trace_rows_for_perm::<F, GenericPoseidon2LinearLayersKoalaBear, 16, 3, 0, 4, 20>(cols, input, rc);
    }
    let cols: &P2Cols<F> = buf[..].borrow();
    let out = cols.ending_full_rounds[3].post;
    if let Some(r) = row {
        r[..P2W].copy_from_slice(&buf);
    }
    out
}

pub struct Hasher {
    rc: RoundConstants<F, 16, 4, 20>,
}
impl Default for Hasher {
    fn default() -> Self {
        Self { rc: round_constants() }
    }
}
impl Hasher {
    pub fn perm(&self, input: [F; 16]) -> [F; 16] {
        perm_into(None, input, &self.rc)
    }
    pub fn compress(&self, a: &Digest, b: &Digest) -> Digest {
        let mut i = [F::ZERO; 16];
        i[..8].copy_from_slice(a);
        i[8..].copy_from_slice(b);
        first8(&self.perm(i))
    }
    /// P(TAG_KEY, nk, 0..): npk = out[0..8], nf = out[8..12].
    pub fn key(&self, nk: &Digest) -> [F; 16] {
        let mut i = [F::ZERO; 16];
        i[0] = F::from_u32(TAG_KEY);
        i[1..9].copy_from_slice(nk);
        self.perm(i)
    }
    pub fn commit(&self, n: &Note) -> Digest {
        first8(&self.perm(cm_input(n)))
    }
    pub fn lamport_pk(&self, sk: &Digest) -> Digest {
        let mut i = [F::ZERO; 16];
        i[0] = F::from_u32(TAG_LH);
        i[1..9].copy_from_slice(sk);
        first8(&self.perm(i))
    }
}

pub fn first8(x: &[F; 16]) -> Digest {
    x[..8].try_into().unwrap()
}
fn cm_input(n: &Note) -> [F; 16] {
    let mut i = [F::ZERO; 16];
    i[0] = F::from_u32(TAG_CM);
    i[1] = F::from_u32(n.value);
    i[2..6].copy_from_slice(&n.rho);
    i[6..14].copy_from_slice(&n.own);
    i
}

#[derive(Clone, Debug)]
pub struct Note {
    pub value: u32,
    pub rho: [F; 4],
    pub own: Digest,
}

/// A one-time spending key: nullifier key and a 124-bit Lamport key. One per note.
#[derive(Clone)]
pub struct SpendKey {
    pub nk: Digest,
    pub lamport_sk: Vec<[Digest; 2]>,
}

pub fn random_digest<R: Rng>(rng: &mut R) -> Digest {
    core::array::from_fn(|_| F::from_u32(rng.random_range(0..F::ORDER_U32)))
}

impl SpendKey {
    pub fn random<R: Rng>(rng: &mut R) -> Self {
        Self { nk: random_digest(rng), lamport_sk: (0..MSG_BITS).map(|_| [random_digest(rng), random_digest(rng)]).collect() }
    }
    pub fn auth_pk(&self, h: &Hasher) -> Digest {
        let mut acc = [F::ZERO; 8];
        for pair in &self.lamport_sk {
            let leaf = h.compress(&h.lamport_pk(&pair[0]), &h.lamport_pk(&pair[1]));
            acc = h.compress(&acc, &leaf);
        }
        acc
    }
    pub fn npk_nf(&self, h: &Hasher) -> (Digest, [F; 4]) {
        let k = h.key(&self.nk);
        (first8(&k), k[8..12].try_into().unwrap())
    }
    pub fn own(&self, h: &Hasher) -> Digest {
        h.compress(&self.npk_nf(h).0, &self.auth_pk(h))
    }
}

pub type Ext = [F; 8];

pub fn msg_digest(h: &Hasher, ext: &Ext, cm_out: &Digest) -> [F; LIMBS] {
    let rec1 = h.compress(ext, cm_out);
    let mut i = [F::ZERO; 16];
    i[0] = F::from_u32(TAG_MSG);
    i[1..9].copy_from_slice(&rec1);
    first8(&h.perm(i))
}

pub fn msg_bits(msg: &[F; LIMBS]) -> Vec<bool> {
    let mut v = Vec::with_capacity(MSG_BITS);
    for limb in msg {
        let x = limb.as_canonical_u32();
        for j in (0..LIMB_BITS).rev() {
            v.push((x >> j) & 1 == 1);
        }
    }
    v
}

/// Append-only Poseidon2 Merkle tree (depth 20, empty leaf = 0^8), sparse.
pub struct Tree {
    h: Hasher,
    zeros: Vec<Digest>,
    nodes: HashMap<(usize, u64), Digest>,
    pub len: u64,
}
impl Default for Tree {
    fn default() -> Self {
        let h = Hasher::default();
        let mut zeros = vec![[F::ZERO; 8]];
        for l in 0..DEPTH {
            let z = zeros[l];
            zeros.push(h.compress(&z, &z));
        }
        Self { h, zeros, nodes: HashMap::new(), len: 0 }
    }
}
impl Tree {
    fn node(&self, level: usize, idx: u64) -> Digest {
        *self.nodes.get(&(level, idx)).unwrap_or(&self.zeros[level])
    }
    pub fn root(&self) -> Digest {
        self.node(DEPTH, 0)
    }
    pub fn path(&self, idx: u64) -> Vec<Digest> {
        (0..DEPTH).map(|l| self.node(l, (idx >> l) ^ 1)).collect()
    }
    pub fn leaf(&self, idx: u64) -> Digest {
        self.node(0, idx)
    }
    pub fn append(&mut self, leaf: Digest) -> u64 {
        let idx = self.len;
        assert!(idx < 1 << DEPTH, "tree full");
        let mut cur = leaf;
        self.nodes.insert((0, idx), cur);
        for l in 0..DEPTH {
            let i = idx >> l;
            let sib = self.node(l, i ^ 1);
            cur = if i & 1 == 0 { self.h.compress(&cur, &sib) } else { self.h.compress(&sib, &cur) };
            self.nodes.insert((l + 1, i >> 1), cur);
        }
        self.len += 1;
        idx
    }
}

/// One batch item.
#[derive(Clone)]
pub enum Item {
    Withdraw { key: SpendKey, note: Note, leaf_index: u64, out: Note, amount: u32, ext: Ext },
    Deposit { note: Note },
}

pub struct Batch {
    pub trace: RowMajorMatrix<F>,
    pub public_values: Vec<F>,
    pub records: Vec<Record>,
}

/// What the contract sees per item (the chain input).
#[derive(Clone, Debug, PartialEq)]
pub struct Record {
    pub flag: u32,
    pub amount: u32,
    pub nf: [F; 4],
    pub ext: Ext,
    pub cm_out: Digest,
}

pub fn record_digest(h: &Hasher, r: &Record) -> Digest {
    let rec1 = h.compress(&r.ext, &r.cm_out);
    let mut i = [F::ZERO; 16];
    i[0] = F::from_u32(TAG_REC);
    i[1] = F::from_u32(r.flag);
    i[2] = F::from_u32(r.amount);
    i[3..7].copy_from_slice(&r.nf);
    i[7..15].copy_from_slice(&rec1);
    first8(&h.perm(i))
}

pub fn record_chain(h: &Hasher, records: &[Record]) -> Digest {
    let mut chain = [F::ZERO; 8];
    for r in records {
        chain = h.compress(&chain, &record_digest(h, r));
    }
    chain
}

/// Pad an item list to a power of two with zero-value deposits (the contract treats amount-0 deposits as padding).
pub fn pad_items<R: Rng>(items: &mut Vec<Item>, rng: &mut R, h: &Hasher) {
    let target = items.len().max(1).next_power_of_two();
    while items.len() < target {
        let own = SpendKey::random(rng).own(h);
        items.push(Item::Deposit { note: Note { value: 0, rho: [F::ZERO; 4], own } });
    }
}

fn place(bit: bool, cur: &Digest, sib: &Digest) -> [F; 16] {
    let mut m = [F::ZERO; 16];
    if bit {
        m[..8].copy_from_slice(sib);
        m[8..].copy_from_slice(cur);
    } else {
        m[..8].copy_from_slice(cur);
        m[8..].copy_from_slice(sib);
    }
    m
}

/// Build the trace for a batch and apply it to the tree. The item count must be a power of two.
pub fn build_batch<R: Rng>(tree: &mut Tree, items: &[Item], rng: &mut R) -> Batch {
    assert!(items.len().is_power_of_two());
    let h = Hasher::default();
    let rc = round_constants();
    let old_root = tree.root();
    let leaf_start = tree.len;
    let mem_paths: Vec<Vec<Digest>> = items
        .iter()
        .map(|it| match it {
            Item::Withdraw { leaf_index, .. } => tree.path(*leaf_index),
            Item::Deposit { .. } => vec![[F::ZERO; 8]; DEPTH],
        })
        .collect();
    let mut values = F::zero_vec(items.len() * BLOCK * WIDTH);
    let mut chain = [F::ZERO; 8];
    let mut records = Vec::new();
    for (j, it) in items.iter().enumerate() {
        let (flag, key, note_in, leaf_index, note_out, amount, ext) = match it {
            Item::Withdraw { key, note, leaf_index, out, amount, ext } => {
                (0u32, key.clone(), note.clone(), *leaf_index, out.clone(), *amount, *ext)
            }
            Item::Deposit { note } => {
                let key = SpendKey::random(rng);
                let own = key.own(&h);
                (1u32, key, Note { value: 0, rho: [F::ZERO; 4], own }, 0, note.clone(), note.value, [F::ZERO; 8])
            }
        };
        let blk = &mut values[j * BLOCK * WIDTH..(j + 1) * BLOCK * WIDTH];
        let pos = leaf_start + j as u64;
        let root_before = tree.root();
        let ins_path = tree.path(pos);
        let cm_out = h.commit(&note_out);
        let msg = msg_digest(&h, &ext, &cm_out);
        let bits = msg_bits(&msg);
        let (npk, nf) = key.npk_nf(&h);
        let rec = Record { flag, amount, nf, ext, cm_out };
        let chain_next = h.compress(&chain, &record_digest(&h, &rec));
        records.push(rec);
        tree.append(cm_out);
        let root_after = tree.root();

        for r in 0..BLOCK {
            let x = &mut blk[r * WIDTH..(r + 1) * WIDTH];
            x[C_POS] = F::from_u64(pos);
            x[C_FLAG] = F::from_u32(flag);
            x[C_VIN] = F::from_u32(note_in.value);
            x[C_VOUT] = F::from_u32(note_out.value);
            x[C_AMT] = F::from_u32(amount);
            x[C_EXT..C_EXT + 8].copy_from_slice(&ext);
            x[C_MSG..C_MSG + 8].copy_from_slice(&msg);
            x[C_NF..C_NF + 4].copy_from_slice(&nf);
            let rt = if r <= R_INS + 2 * DEPTH - 1 { root_before } else { root_after };
            x[C_ROOT..C_ROOT + 8].copy_from_slice(&rt);
            let ch = if r <= R_CHAIN { chain } else { chain_next };
            x[C_CHAIN..C_CHAIN + 8].copy_from_slice(&ch);
        }
        let put = |blk: &mut [F], r: usize, input: [F; 16]| -> [F; 16] {
            perm_into(Some(&mut blk[r * WIDTH..(r + 1) * WIDTH]), input, &rc)
        };
        let set = |blk: &mut [F], r: usize, c: usize, v: F| blk[r * WIDTH + c] = v;
        let set8 = |blk: &mut [F], r: usize, c: usize, v: &Digest| {
            blk[r * WIDTH + c..r * WIDTH + c + 8].copy_from_slice(v)
        };

        // Lamport region.
        let mut lacc = [F::ZERO; 8];
        let mut acc = 0u32;
        for i in 0..MSG_BITS {
            let (rh, rl, ra) = (3 * i, 3 * i + 1, 3 * i + 2);
            let bit = bits[i];
            let sig = key.lamport_sk[i][bit as usize];
            let other = h.lamport_pk(&key.lamport_sk[i][1 - bit as usize]);
            let mut hin = [F::ZERO; 16];
            hin[0] = F::from_u32(TAG_LH);
            hin[1..9].copy_from_slice(&sig);
            set(blk, rh, C_ACC, F::from_u32(acc));
            let hh = first8(&put(blk, rh, hin));
            acc = if i % LIMB_BITS == 0 { bit as u32 } else { acc * 2 + bit as u32 };
            let leaf = first8(&put(blk, rl, place(bit, &hh, &other)));
            let mut ain = [F::ZERO; 16];
            ain[..8].copy_from_slice(&lacc);
            ain[8..].copy_from_slice(&leaf);
            for r in [rh, rl, ra] {
                set8(blk, r, C_HOLD, &lacc);
            }
            set(blk, rl, C_BIT, F::from_bool(bit));
            set(blk, rl, C_ACC, F::from_u32(acc));
            set(blk, ra, C_ACC, F::from_u32(acc));
            lacc = first8(&put(blk, ra, ain));
        }
        // KEY, OWN, CM_IN.
        let mut kin = [F::ZERO; 16];
        kin[0] = F::from_u32(TAG_KEY);
        kin[1..9].copy_from_slice(&key.nk);
        set8(blk, R_KEY, C_HOLD, &lacc);
        set(blk, R_KEY, C_ACC, F::from_u32(acc));
        let kout = put(blk, R_KEY, kin);
        debug_assert_eq!(first8(&kout), npk);
        let nf_half: Digest = kout[8..16].try_into().unwrap();
        let mut oin = [F::ZERO; 16];
        oin[..8].copy_from_slice(&npk);
        oin[8..].copy_from_slice(&lacc);
        let own = first8(&put(blk, R_OWN, oin));
        let _ = own; // a wrong key shows up as a membership failure in the AIR
        let mut cur = first8(&put(blk, R_CMIN, cm_input(&note_in)));
        for r in R_OWN..=R_CMOUT {
            set8(blk, r, C_HOLD, &nf_half);
        }
        // Membership.
        for lvl in 0..DEPTH {
            let bit = (leaf_index >> lvl) & 1 == 1;
            set(blk, R_MEM + lvl, C_BIT, F::from_bool(bit));
            cur = first8(&put(blk, R_MEM + lvl, place(bit, &cur, &mem_paths[j][lvl])));
        }
        // CM_OUT, REC1, MSG, REC2, CHAIN.
        let co = first8(&put(blk, R_CMOUT, cm_input(&note_out)));
        debug_assert_eq!(co, cm_out);
        let mut r1 = [F::ZERO; 16];
        r1[..8].copy_from_slice(&ext);
        r1[8..].copy_from_slice(&cm_out);
        let rec1 = first8(&put(blk, R_REC1, r1));
        let mut mi = [F::ZERO; 16];
        mi[0] = F::from_u32(TAG_MSG);
        mi[1..9].copy_from_slice(&rec1);
        let m = put(blk, R_MSG, mi);
        debug_assert_eq!(first8(&m), msg);
        let mut r2 = [F::ZERO; 16];
        r2[0] = F::from_u32(TAG_REC);
        r2[1] = F::from_u32(flag);
        r2[2] = F::from_u32(amount);
        r2[3..7].copy_from_slice(&nf);
        r2[7..15].copy_from_slice(&rec1);
        let rd = first8(&put(blk, R_REC2, r2));
        let mut c = [F::ZERO; 16];
        c[..8].copy_from_slice(&chain);
        c[8..].copy_from_slice(&rd);
        let cn = first8(&put(blk, R_CHAIN, c));
        debug_assert_eq!(cn, chain_next);
        for r in R_REC1..=R_INS {
            set8(blk, r, C_HOLD, &cm_out);
        }
        // Insertion.
        let (mut oc, mut nc) = ([F::ZERO; 8], cm_out);
        let mut pacc = 0u64;
        for lvl in 0..DEPTH {
            let bit = (pos >> lvl) & 1 == 1;
            pacc += (bit as u64) << lvl;
            let sib = ins_path[lvl];
            let (ro, rn) = (R_INS + 2 * lvl, R_INS + 2 * lvl + 1);
            set(blk, ro, C_BIT, F::from_bool(bit));
            set(blk, rn, C_BIT, F::from_bool(bit));
            set(blk, ro, C_ACC, F::from_u64(pacc));
            set(blk, rn, C_ACC, F::from_u64(pacc));
            if lvl > 0 {
                set8(blk, ro, C_HOLD, &nc);
            }
            oc = first8(&put(blk, ro, place(bit, &oc, &sib)));
            set8(blk, rn, C_HOLD, &oc);
            nc = first8(&put(blk, rn, place(bit, &nc, &sib)));
        }
        debug_assert_eq!(oc, root_before);
        debug_assert_eq!(nc, root_after);
        debug_assert_eq!(pacc, pos);
        // Range checks.
        for (sidx, v) in [note_in.value, note_out.value, amount].into_iter().enumerate() {
            let base = R_RANGE + sidx * RANGE_ROWS;
            let mut a = 0u32;
            for r in 0..RANGE_ROWS {
                let nibv = (v >> (4 * (RANGE_ROWS - 1 - r))) & 15;
                a = a * 16 + nibv;
                let rr = base + r;
                set(blk, rr, C_BIT, F::from_u32((nibv >> 3) & 1));
                set(blk, rr, C_B1, F::from_u32((nibv >> 2) & 1));
                set(blk, rr, C_B2, F::from_u32((nibv >> 1) & 1));
                set(blk, rr, C_B3, F::from_u32(nibv & 1));
                set(blk, rr, C_ACC, F::from_u32(a));
            }
        }
        // Rows after the insertion: permutation of the zero state.
        for r in R_RANGE..BLOCK {
            let _ = put(blk, r, [F::ZERO; 16]);
        }
        chain = chain_next;
    }
    let mut pv = Vec::with_capacity(NUM_PV);
    pv.extend_from_slice(&old_root);
    pv.extend_from_slice(&tree.root());
    pv.push(F::from_u64(leaf_start));
    pv.extend_from_slice(&chain);
    debug_assert_eq!(chain, record_chain(&h, &records));
    Batch { trace: RowMajorMatrix::new(values, WIDTH), public_values: pv, records }
}


#[cfg(test)]
mod tests;
