// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolStarkConsts as K} from "./PoolStarkConsts.sol";

/// Verifier interface used by the pool's timelock-swappable verifier slot. The Solidity verifier below and the
/// Stylus verifier (once Stylus activations reopen) take the same proof bytes and public values.
interface IPoolProofVerifier {
    function verifyBatch(bytes calldata proof, uint256[25] calldata pv) external view returns (bool);
}

/// @title PoolStarkVerifier
/// @notice On-chain verifier for the pool-v2 batch circuit: a Plonky3 uni-STARK over KoalaBear with the quintic
/// extension X^5 + X^2 - 1, FRI over Keccak-256 Merkle trees (blowup 64, 28 queries, 20-bit query grinding,
/// arity-8 folding) and a Keccak-256 Fiat-Shamir transcript that reproduces Plonky3's byte for byte.
/// The AIR constraints are evaluated at the out-of-domain point by interpreting a generated register program;
/// the program, the periodic selector table, constants and transcript separators live in two data contracts
/// pinned by code hash. Reference implementation: provers/pq-pool-circuit/src/evm.rs (same steps, same layout).
contract PoolStarkVerifier is IPoolProofVerifier {
    address public immutable program;
    address public immutable tables;

    error BadDataContract();

    constructor(address program_, address tables_) {
        if (program_.codehash != K.PROGRAM_CODEHASH || tables_.codehash != K.TABLES_CODEHASH) revert BadDataContract();
        program = program_;
        tables = tables_;
    }

    /// @notice Reverts (with a numeric reason) on an invalid proof; returns true otherwise.
    function verifyBatch(bytes calldata proof, uint256[25] calldata pv) external view returns (bool) {
        uint256 logN = proof.length == 0 ? 0 : uint8(proof[0]);
        (uint256 s0o, uint256 s0l, uint256 spo, uint256 spl, uint256 sfo, uint256 sfl) = K.seps(logN);
        address prog = program;
        address tab = tables;
        uint256 pvOff;
        assembly {
            pvOff := pv
        }
        _verify(proof, pvOff, prog, tab, s0o | (s0l << 32) | (spo << 64) | (spl << 96) | (sfo << 128) | (sfl << 160));
        return true;
    }

    function _verify(bytes calldata proof, uint256 pvOff, address prog, address tab, uint256 sepPack) private view {
        uint256 regsWidth = K.WIDTH;
        uint256 rPv = K.R_PV;
        uint256 rPer = K.R_PER;
        uint256 rSel = K.R_SEL;
        uint256 rConst = K.R_CONST;
        uint256 nOps = K.N_OPS;
        uint256 nConsts = K.N_CONSTS;
        uint256 nEntries = K.N_ENTRIES;
        uint256 entriesOff = K.ENTRIES_OFF;
        uint256 progLen = K.PROGRAM_LEN;
        uint256 tabLen = K.TABLES_LEN;
        assembly {
            // ------------------------------------------------------------ memory map
            // 0x100..: scalar words M(k); 0x1000: transcript buffer; 0x3900: ext slots (160 bytes each)
            function M(k) -> p { p := add(0x100, shl(5, k)) }
            function TB() -> p { p := 0x1000 }
            function SLOT(k) -> p { p := add(0x3900, mul(160, k)) }
            function EV() -> p { p := 0x5300 }
            function IFT() -> p { p := 0x5800 }
            function LB() -> p { p := 0x5d00 }
            function PER() -> p { p := 0x5e00 }
            function IDX() -> p { p := 0x7700 }
            function QX() -> p { p := 0x7b00 }
            function QD() -> p { p := 0x7f00 }
            function QSCR() -> p { p := 0x9100 }
            function LEAVES(t) -> p { p := add(0xa300, mul(0x700, t)) }
            function ROWSCR() -> p { p := 0xd400 }
            function PROG() -> p { p := 0xd800 }
            function TAB() -> p { p := 0x11c00 }
            function BIG() -> p { p := 0x15800 }
            // scalar word indices
            // 0 logN 1 logH 2 rounds 3 tlen 4 ocnt 5 out 6 open 7 friRoots 8 finalOff 9 powOff 10 qdata 11 qs
            // 12 streams 13 pEnd 14 troot 15 qroot
            // ext slot indices
            // 0 alpha 1 zeta 2 falpha 3 znext 4 final 5 scale 6 y 7 w 8 inv 9 d 10 htmp 11 acc 12 szt 13 szn 14 szq
            // 15 aw 16..19 t1..t4 20 ti 21 ta 22..24 seld 25 first 26 last 27 trans 28 u 29 c0 30 c1 31 q 32 fold
            // 33 x 34 t5 35 t6 36..40 betas

            function P() -> p { p := 2130706433 }
            function PP8() -> r { r := 36319279229020667912 }
            function RINV() -> r { r := 1057030144 }
            function RMONT() -> r { r := 33554430 }
            function fail(code) {
                mstore(0, code)
                revert(0, 32)
            }

            // ------------------------------------------------------------ base field
            function bexp(b, e) -> r {
                r := 1
                for {} e {} {
                    if and(e, 1) { r := mulmod(r, b, P()) }
                    b := mulmod(b, b, P())
                    e := shr(1, e)
                }
            }
            function binv(a) -> r {
                if iszero(a) { fail(90) }
                r := bexp(a, sub(P(), 2))
            }
            function revb(x, bits) -> r {
                for { let i := 0 } lt(i, bits) { i := add(i, 1) } {
                    r := or(shl(1, r), and(x, 1))
                    x := shr(1, x)
                }
            }
            function gen(k) -> g {
                switch k
                case 0 { g := 1 }
                case 1 { g := 2130706432 }
                case 2 { g := 2113994754 }
                case 3 { g := 1748172362 }
                case 4 { g := 148625052 }
                case 5 { g := 170455089 }
                case 6 { g := 1548376985 }
                case 7 { g := 699882112 }
                case 8 { g := 392596362 }
                case 9 { g := 665670555 }
                case 10 { g := 860702919 }
                case 11 { g := 2000983452 }
                case 12 { g := 1989134074 }
                case 13 { g := 809067698 }
                case 14 { g := 1047035213 }
                case 15 { g := 1168510561 }
                case 16 { g := 1848593786 }
                case 17 { g := 373019801 }
                case 18 { g := 1816824389 }
                case 19 { g := 339671193 }
                case 20 { g := 1364057261 }
                case 21 { g := 1213133211 }
                case 22 { g := 542991299 }
                case 23 { g := 1760025929 }
                case 24 { g := 1791270792 }
                default { fail(91) }
            }
            function bswap32(w) -> r {
                r := or(or(shl(24, and(w, 0xff)), shl(8, and(w, 0xff00))), or(and(shr(8, w), 0xff00), shr(24, w)))
            }
            // 4-byte little-endian word at a calldata offset
            function cdw(off) -> w { w := bswap32(shr(224, calldataload(off))) }
            // Montgomery word at a calldata offset -> canonical element (rejects non-canonical words)
            function cdf(off) -> x {
                let w := cdw(off)
                if iszero(lt(w, P())) { fail(1) }
                x := mulmod(w, RINV(), P())
            }
            // canonical element -> Montgomery word, byte-swapped so that shl(224, .) stores its LE bytes
            function montle(x) -> le { le := bswap32(mulmod(x, RMONT(), P())) }

            // ------------------------------------------------------------ quintic extension (5 words)
            function eset(d, a) {
                mstore(d, mload(a))
                mstore(add(d, 32), mload(add(a, 32)))
                mstore(add(d, 64), mload(add(a, 64)))
                mstore(add(d, 96), mload(add(a, 96)))
                mstore(add(d, 128), mload(add(a, 128)))
            }
            function ebase(d, x) {
                mstore(d, x)
                mstore(add(d, 32), 0)
                mstore(add(d, 64), 0)
                mstore(add(d, 96), 0)
                mstore(add(d, 128), 0)
            }
            function ecd(d, off) {
                mstore(d, cdf(off))
                mstore(add(d, 32), cdf(add(off, 4)))
                mstore(add(d, 64), cdf(add(off, 8)))
                mstore(add(d, 96), cdf(add(off, 12)))
                mstore(add(d, 128), cdf(add(off, 16)))
            }
            function eadd(d, a, b) {
                for { let c := 0 } lt(c, 160) { c := add(c, 32) } {
                    mstore(add(d, c), addmod(mload(add(a, c)), mload(add(b, c)), P()))
                }
            }
            function esub(d, a, b) {
                for { let c := 0 } lt(c, 160) { c := add(c, 32) } {
                    mstore(add(d, c), addmod(mload(add(a, c)), sub(P(), mload(add(b, c))), P()))
                }
            }
            function eneg(d, a) {
                for { let c := 0 } lt(c, 160) { c := add(c, 32) } {
                    mstore(add(d, c), mod(sub(P(), mload(add(a, c))), P()))
                }
            }
            function emulb(d, a, k) {
                for { let c := 0 } lt(c, 160) { c := add(c, 32) } {
                    mstore(add(d, c), mulmod(mload(add(a, c)), k, P()))
                }
            }
            function esubb(d, a, k) {
                eset(d, a)
                mstore(d, addmod(mload(a), sub(P(), k), P()))
            }
            function emul(d, a, b) {
                let a0 := mload(a)
                let a1 := mload(add(a, 32))
                let a2 := mload(add(a, 64))
                let a3 := mload(add(a, 96))
                let a4 := mload(add(a, 128))
                let b1 := mload(add(b, 32))
                let b2 := mload(add(b, 64))
                let b3 := mload(add(b, 96))
                let b4 := mload(add(b, 128))
                let t5 := add(add(mul(a1, b4), mul(a2, b3)), add(mul(a3, b2), mul(a4, b1)))
                let t6 := add(add(mul(a2, b4), mul(a3, b3)), mul(a4, b2))
                let t7 := add(mul(a3, b4), mul(a4, b3))
                let t8 := mul(a4, b4)
                let b0 := mload(b)
                let r0 := mod(add(add(mul(a0, b0), t5), sub(PP8(), t8)), P())
                let r1 := mod(add(add(mul(a0, b1), mul(a1, b0)), t6), P())
                let r2 := mod(add(add(add(mul(a0, b2), mul(a1, b1)), add(mul(a2, b0), t7)), add(t8, sub(PP8(), t5))), P())
                let r3 :=
                    mod(add(add(add(mul(a0, b3), mul(a1, b2)), add(mul(a2, b1), mul(a3, b0))), add(t8, sub(PP8(), t6))), P())
                let r4 := mod(
                    add(add(add(mul(a0, b4), mul(a1, b3)), add(mul(a2, b2), mul(a3, b1))), add(mul(a4, b0), sub(PP8(), t7))),
                    P()
                )
                mstore(d, r0)
                mstore(add(d, 32), r1)
                mstore(add(d, 64), r2)
                mstore(add(d, 96), r3)
                mstore(add(d, 128), r4)
            }
            // d = a * X  (X^5 = 1 - X^2)
            function emulx(d, a) {
                let a0 := mload(a)
                let a1 := mload(add(a, 32))
                let a2 := mload(add(a, 64))
                let a3 := mload(add(a, 96))
                let a4 := mload(add(a, 128))
                mstore(d, a4)
                mstore(add(d, 32), a0)
                mstore(add(d, 64), addmod(a1, sub(P(), a4), P()))
                mstore(add(d, 96), a2)
                mstore(add(d, 128), a3)
            }
            function eiszero(a) -> z {
                z := iszero(or(or(mload(a), mload(add(a, 32))), or(or(mload(add(a, 64)), mload(add(a, 96))), mload(add(a, 128)))))
            }
            function eeq(a, b) -> r {
                r := and(
                    and(eq(mload(a), mload(b)), eq(mload(add(a, 32)), mload(add(b, 32)))),
                    and(
                        and(eq(mload(add(a, 64)), mload(add(b, 64))), eq(mload(add(a, 96)), mload(add(b, 96)))),
                        eq(mload(add(a, 128)), mload(add(b, 128)))
                    )
                )
            }
            // d = a^(p^5 - 2)
            function einv(d, a) {
                if eiszero(a) { fail(92) }
                let e := 0x7b13d82cc877606388ef602760a00027affffff
                eset(SLOT(21), a)
                ebase(SLOT(20), 1)
                for { let i := 155 } i {} {
                    i := sub(i, 1)
                    emul(SLOT(20), SLOT(20), SLOT(20))
                    if and(shr(i, e), 1) { emul(SLOT(20), SLOT(20), SLOT(21)) }
                }
                eset(d, SLOT(20))
            }
            // invert n ext values at base (stride 160) in place, scratch n ext
            function ebatchinv(base, n, scr) {
                eset(scr, base)
                for { let i := 1 } lt(i, n) { i := add(i, 1) } {
                    emul(add(scr, mul(160, i)), add(scr, mul(160, sub(i, 1))), add(base, mul(160, i)))
                }
                einv(SLOT(8), add(scr, mul(160, sub(n, 1))))
                for { let i := sub(n, 1) } i { i := sub(i, 1) } {
                    let ai := add(base, mul(160, i))
                    emul(SLOT(9), SLOT(8), add(scr, mul(160, sub(i, 1))))
                    emul(SLOT(8), SLOT(8), ai)
                    eset(ai, SLOT(9))
                }
                eset(base, SLOT(8))
            }

            // ------------------------------------------------------------ transcript
            function tobs(src, len) {
                if len {
                    let dst := add(TB(), mload(M(3)))
                    for { let i := 0 } lt(i, len) { i := add(i, 32) } { mstore(add(dst, i), mload(add(src, i))) }
                    mstore(M(3), add(mload(M(3)), len))
                    mstore(M(4), 0)
                }
            }
            function tobscd(off, len) {
                calldatacopy(add(TB(), mload(M(3))), off, len)
                mstore(M(3), add(mload(M(3)), len))
                mstore(M(4), 0)
            }
            function tobs4(le) {
                mstore(add(TB(), mload(M(3))), shl(224, le))
                mstore(M(3), add(mload(M(3)), 4))
                mstore(M(4), 0)
            }
            function tbyte() -> b {
                let c := mload(M(4))
                if iszero(c) {
                    let h := keccak256(TB(), mload(M(3)))
                    mstore(TB(), h)
                    mstore(M(3), 32)
                    mstore(M(5), h)
                    c := 32
                }
                c := sub(c, 1)
                mstore(M(4), c)
                b := byte(c, mload(M(5)))
            }
            function tu32() -> v {
                v := tbyte()
                v := or(v, shl(8, tbyte()))
                v := or(v, shl(16, tbyte()))
                v := or(v, shl(24, tbyte()))
            }
            function tf() -> x {
                for {} 1 {} {
                    x := and(tu32(), 0x7fffffff)
                    if lt(x, P()) { break }
                }
            }
            function tef(d) {
                mstore(d, tf())
                mstore(add(d, 32), tf())
                mstore(add(d, 64), tf())
                mstore(add(d, 96), tf())
                mstore(add(d, 128), tf())
            }

            // ------------------------------------------------------------ FRI folding
            function ifft4(src, dst, rootInv) {
                // src = [y0, y2, y1, y3]
                let s1 := add(src, 160)
                let s2 := add(src, 320)
                let s3 := add(src, 480)
                eadd(SLOT(16), src, s1) // a0
                esub(SLOT(17), src, s1) // a1
                eadd(SLOT(18), s2, s3) // a2
                esub(SLOT(19), s2, s3)
                emulb(SLOT(19), SLOT(19), rootInv) // a3
                eadd(dst, SLOT(16), SLOT(18))
                eadd(add(dst, 160), SLOT(17), SLOT(19))
                esub(add(dst, 320), SLOT(16), SLOT(18))
                esub(add(dst, 480), SLOT(17), SLOT(19))
            }
            // fold the arity-(1<<la) row at EV() into SLOT(32)
            function foldrow(idx, lh, la, beta) {
                let g := gen(add(lh, la))
                let power := revb(idx, lh)
                if eq(la, 1) {
                    let start := bexp(g, power)
                    eadd(SLOT(16), EV(), add(EV(), 160))
                    emulb(SLOT(16), SLOT(16), 1065353217)
                    esub(SLOT(17), EV(), add(EV(), 160))
                    emul(SLOT(17), SLOT(17), beta)
                    emulb(SLOT(17), SLOT(17), binv(addmod(start, start, P())))
                    eadd(SLOT(32), SLOT(16), SLOT(17))
                    leave
                }
                let sinv := bexp(g, sub(shl(add(lh, la), 1), power))
                emulb(SLOT(33), beta, sinv)
                if eq(la, 2) {
                    ifft4(EV(), IFT(), sub(P(), gen(2)))
                    eset(SLOT(32), add(IFT(), 480))
                    for { let k := 3 } k {} {
                        k := sub(k, 1)
                        emul(SLOT(32), SLOT(32), SLOT(33))
                        eadd(SLOT(32), SLOT(32), add(IFT(), mul(160, k)))
                    }
                    emulb(SLOT(32), SLOT(32), 1598029825) // 1/4
                    leave
                }
                // la == 3: ifft8 on [y0,y4,y2,y6,y1,y5,y3,y7]
                let root := gen(3)
                let rs := mulmod(root, root, P())
                let fri := sub(P(), rs)
                ifft4(EV(), IFT(), fri)
                ifft4(add(EV(), 640), add(IFT(), 640), fri)
                let b2 := add(IFT(), 640)
                emulb(add(b2, 160), add(b2, 160), sub(P(), mulmod(rs, root, P()))) // t1
                emulb(add(b2, 320), add(b2, 320), fri) // t2
                emulb(add(b2, 480), add(b2, 480), sub(P(), root)) // t3
                // c_k = b_k + t_k (k < 4), c_{k+4} = b_k - t_k; reuse EV() as c
                for { let k := 0 } lt(k, 4) { k := add(k, 1) } {
                    eadd(add(EV(), mul(160, k)), add(IFT(), mul(160, k)), add(b2, mul(160, k)))
                    esub(add(EV(), mul(160, add(k, 4))), add(IFT(), mul(160, k)), add(b2, mul(160, k)))
                }
                eset(SLOT(32), add(EV(), 1120))
                for { let k := 7 } k {} {
                    k := sub(k, 1)
                    emul(SLOT(32), SLOT(32), SLOT(33))
                    eadd(SLOT(32), SLOT(32), add(EV(), mul(160, k)))
                }
                emulb(SLOT(32), SLOT(32), 1864368129) // 1/8
            }

            // ------------------------------------------------------------ Merkle multiproof
            function h2(a, b) -> h {
                mstore(0, a)
                mstore(32, b)
                h := keccak256(0, 64)
            }
            // leaves: 28 (index, digest) pairs at L; siblings at calldata sOff (count at sOff, u16 BE)
            function merkle(L, depth, sOff, root) -> next {
                let cnt := shr(240, calldataload(sOff))
                let sp := add(sOff, 2)
                next := add(sp, shl(5, cnt))
                // insertion sort by index
                for { let i := 1 } lt(i, 28) { i := add(i, 1) } {
                    let ki := mload(add(L, shl(6, i)))
                    let hi := mload(add(L, add(shl(6, i), 32)))
                    let j := i
                    for {} j {} {
                        let pj := add(L, shl(6, sub(j, 1)))
                        if iszero(gt(mload(pj), ki)) { break }
                        mstore(add(pj, 64), mload(pj))
                        mstore(add(pj, 96), mload(add(pj, 32)))
                        j := sub(j, 1)
                    }
                    mstore(add(L, shl(6, j)), ki)
                    mstore(add(L, add(shl(6, j), 32)), hi)
                }
                // dedup (equal indices must carry equal digests)
                let n := 1
                for { let i := 1 } lt(i, 28) { i := add(i, 1) } {
                    let pi := add(L, shl(6, i))
                    let pl := add(L, shl(6, sub(n, 1)))
                    switch eq(mload(pi), mload(pl))
                    case 1 { if iszero(eq(mload(add(pi, 32)), mload(add(pl, 32)))) { fail(40) } }
                    default {
                        let pn := add(L, shl(6, n))
                        mstore(pn, mload(pi))
                        mstore(add(pn, 32), mload(add(pi, 32)))
                        n := add(n, 1)
                    }
                }
                let used := 0
                for { let lvl := 0 } lt(lvl, depth) { lvl := add(lvl, 1) } {
                    let w := 0
                    for { let i := 0 } lt(i, n) {} {
                        let pi := add(L, shl(6, i))
                        let idx := mload(pi)
                        let parent := 0
                        let paired := 0
                        if iszero(and(idx, 1)) {
                            if lt(add(i, 1), n) { paired := eq(mload(add(pi, 64)), add(idx, 1)) }
                        }
                        switch paired
                        case 1 {
                            parent := h2(mload(add(pi, 32)), mload(add(pi, 96)))
                            i := add(i, 2)
                        }
                        default {
                            if iszero(lt(used, cnt)) { fail(41) }
                            let sib := calldataload(add(sp, shl(5, used)))
                            used := add(used, 1)
                            switch and(idx, 1)
                            case 0 { parent := h2(mload(add(pi, 32)), sib) }
                            default { parent := h2(sib, mload(add(pi, 32))) }
                            i := add(i, 1)
                        }
                        let pw := add(L, shl(6, w))
                        mstore(pw, shr(1, idx))
                        mstore(add(pw, 32), parent)
                        w := add(w, 1)
                    }
                    n := w
                }
                if iszero(eq(used, cnt)) { fail(42) }
                if iszero(and(eq(n, 1), eq(mload(add(L, 32)), root))) { fail(43) }
            }

            // ------------------------------------------------------------ setup and layout
            let pOff := proof.offset
            let logN := byte(0, calldataload(pOff))
            if or(lt(logN, 10), gt(logN, 15)) { fail(2) }
            let logH := add(logN, 6)
            let rounds := div(add(logN, 2), 3)
            mstore(M(0), logN)
            mstore(M(1), logH)
            mstore(M(2), rounds)
            extcodecopy(prog, PROG(), 1, progLen)
            extcodecopy(tab, TAB(), 1, tabLen)
            let open := add(pOff, 65)
            let friRoots := add(open, 8920)
            let finalOff := add(friRoots, shl(5, rounds))
            let powOff := add(finalOff, 20)
            let qdata := add(powOff, 4)
            // per query: trace row, quotient row, siblings of every round (arity 8 except the last)
            let lastLa := sub(logN, mul(3, sub(rounds, 1)))
            let qs := add(add(mul(4, regsWidth), 40), mul(20, add(mul(7, sub(rounds, 1)), sub(shl(lastLa, 1), 1))))
            mstore(M(6), open)
            mstore(M(10), qdata)
            mstore(M(11), qs)
            mstore(M(12), add(qdata, mul(28, qs)))
            mstore(M(13), add(pOff, proof.length))
            if gt(add(qdata, mul(28, qs)), add(pOff, proof.length)) { fail(3) }

            // ------------------------------------------------------------ transcript
            mstore(M(3), 0)
            mstore(M(4), 0)
            tobs(add(TAB(), and(sepPack, 0xffffffff)), and(shr(32, sepPack), 0xffffffff))
            tobscd(add(pOff, 1), 32)
            for { let i := 0 } lt(i, 25) { i := add(i, 1) } {
                let x := calldataload(add(pvOff, shl(5, i)))
                if iszero(lt(x, P())) { fail(4) }
                tobs4(montle(x))
            }
            tef(SLOT(0))
            tobscd(add(pOff, 33), 32)
            tef(SLOT(1))
            tobs(add(TAB(), and(shr(64, sepPack), 0xffffffff)), and(shr(96, sepPack), 0xffffffff))
            tobscd(open, 8920)
            tef(SLOT(2))
            tobs(add(TAB(), and(shr(128, sepPack), 0xffffffff)), and(shr(160, sepPack), 0xffffffff))
            for { let r := 0 } lt(r, rounds) { r := add(r, 1) } {
                tobscd(add(friRoots, shl(5, r)), 32)
                tef(SLOT(add(36, r)))
            }
            tobscd(finalOff, 20)
            pop(tbyte())
            if iszero(lt(cdw(powOff), P())) { fail(5) }
            tobscd(powOff, 4)
            if and(tu32(), 0xfffff) { fail(6) }
            for { let q := 0 } lt(q, 28) { q := add(q, 1) } {
                mstore(add(IDX(), shl(5, q)), and(tu32(), sub(shl(logH, 1), 1)))
            }
            ecd(SLOT(4), finalOff)

            // ------------------------------------------------------------ periodic selector values at zeta
            {
                eset(SLOT(6), SLOT(1))
                for { let i := 10 } lt(i, logN) { i := add(i, 1) } { emul(SLOT(6), SLOT(6), SLOT(6)) }
                eset(SLOT(5), SLOT(6))
                for { let i := 0 } lt(i, 10) { i := add(i, 1) } { emul(SLOT(5), SLOT(5), SLOT(5)) }
                esubb(SLOT(5), SLOT(5), 1)
                emulb(SLOT(5), SLOT(5), 2128625665) // (y^1024 - 1) / 1024
                let h := gen(10)
                // prefix products of d_i = y - h^i
                let hp := 1
                for { let i := 0 } lt(i, 1024) { i := add(i, 1) } {
                    let pi := add(BIG(), mul(160, i))
                    esubb(SLOT(9), SLOT(6), hp)
                    switch i
                    case 0 { eset(pi, SLOT(9)) }
                    default { emul(pi, sub(pi, 160), SLOT(9)) }
                    hp := mulmod(hp, h, P())
                }
                einv(SLOT(8), add(BIG(), mul(160, 1023)))
                for { let c := 0 } lt(c, 39) { c := add(c, 1) } { ebase(add(PER(), mul(160, c)), 0) }
                let hinv := binv(h)
                hp := hinv // h^1023
                let e := 0
                let eb := add(TAB(), entriesOff)
                for { let i := 1024 } i {} {
                    i := sub(i, 1)
                    esubb(SLOT(9), SLOT(6), hp)
                    switch i
                    case 0 { eset(SLOT(7), SLOT(8)) }
                    default {
                        emul(SLOT(7), SLOT(8), add(BIG(), mul(160, sub(i, 1))))
                        emul(SLOT(8), SLOT(8), SLOT(9))
                    }
                    emulb(SLOT(7), SLOT(7), hp) // h^i / (y - h^i)
                    for {} lt(e, nEntries) {} {
                        let ent := shr(232, mload(add(eb, mul(3, e))))
                        if iszero(eq(shr(11, ent), i)) { break }
                        let col := and(shr(5, ent), 63)
                        emulb(SLOT(10), SLOT(7), shl(and(ent, 31), 1))
                        let pcol := add(PER(), mul(160, col))
                        eadd(pcol, pcol, SLOT(10))
                        e := add(e, 1)
                    }
                    hp := mulmod(hp, hinv, P())
                }
                for { let c := 0 } lt(c, 39) { c := add(c, 1) } {
                    let pcol := add(PER(), mul(160, c))
                    emul(pcol, pcol, SLOT(5))
                }
            }

            // ------------------------------------------------------------ selectors, register file, program
            {
                let ginv := binv(gen(logN))
                eset(SLOT(3), SLOT(1))
                for { let i := 0 } lt(i, logN) { i := add(i, 1) } { emul(SLOT(3), SLOT(3), SLOT(3)) }
                esubb(SLOT(24), SLOT(3), 1) // z_h
                esubb(SLOT(22), SLOT(1), 1) // zeta - 1
                esubb(SLOT(23), SLOT(1), ginv) // zeta - g^-1
                eset(SLOT(27), SLOT(23)) // is_transition
                eset(SLOT(31), SLOT(24)) // keep z_h
                ebatchinv(SLOT(22), 3, QSCR())
                emul(SLOT(25), SLOT(31), SLOT(22)) // is_first_row
                emul(SLOT(26), SLOT(31), SLOT(23)) // is_last_row
                // SLOT(24) now holds 1/z_h
                let reg := BIG()
                for { let k := 0 } lt(k, mul(2, regsWidth)) { k := add(k, 1) } {
                    ecd(add(reg, mul(160, k)), add(open, mul(20, k)))
                }
                for { let i := 0 } lt(i, 25) { i := add(i, 1) } {
                    ebase(add(reg, mul(160, add(rPv, i))), calldataload(add(pvOff, shl(5, i))))
                }
                for { let i := 0 } lt(i, 39) { i := add(i, 1) } {
                    eset(add(reg, mul(160, add(rPer, i))), add(PER(), mul(160, i)))
                }
                eset(add(reg, mul(160, rSel)), SLOT(25))
                eset(add(reg, mul(160, add(rSel, 1))), SLOT(26))
                eset(add(reg, mul(160, add(rSel, 2))), SLOT(27))
                for { let i := 0 } lt(i, nConsts) { i := add(i, 1) } {
                    ebase(add(reg, mul(160, add(rConst, i))), shr(224, mload(add(TAB(), shl(2, i)))))
                }
                ebase(SLOT(11), 0)
                let pp := PROG()
                for { let t := 0 } lt(t, nOps) { t := add(t, 1) } {
                    let w := shr(216, mload(add(pp, mul(5, t))))
                    let op := shr(36, w)
                    let a := add(reg, mul(160, and(shr(12, w), 0xfff)))
                    switch op
                    case 5 {
                        emul(SLOT(11), SLOT(11), SLOT(0))
                        eadd(SLOT(11), SLOT(11), a)
                    }
                    default {
                        let d := add(reg, mul(160, and(shr(24, w), 0xfff)))
                        let b := add(reg, mul(160, and(w, 0xfff)))
                        switch op
                        case 0 { eadd(d, a, b) }
                        case 1 { esub(d, a, b) }
                        case 2 { emul(d, a, b) }
                        case 3 { emulb(d, a, mload(b)) }
                        case 4 { eneg(d, a) }
                        default { fail(7) }
                    }
                }
                // quotient from the two chunks: zps0 = (u + 1) / 2, zps1 = (1 - u) / 2, u = (zeta / 3)^n
                emulb(SLOT(28), SLOT(1), 710235478) // zeta / 3
                for { let i := 0 } lt(i, logN) { i := add(i, 1) } { emul(SLOT(28), SLOT(28), SLOT(28)) }
                for { let ch := 0 } lt(ch, 2) { ch := add(ch, 1) } {
                    let dst := SLOT(add(29, ch))
                    let base := add(open, mul(20, add(mul(2, regsWidth), mul(5, ch))))
                    ecd(dst, add(base, 80))
                    for { let k := 4 } k {} {
                        k := sub(k, 1)
                        emulx(dst, dst)
                        ecd(SLOT(16), add(base, mul(20, k)))
                        eadd(dst, dst, SLOT(16))
                    }
                }
                ebase(SLOT(17), 1)
                eadd(SLOT(18), SLOT(28), SLOT(17))
                emulb(SLOT(18), SLOT(18), 1065353217)
                esub(SLOT(19), SLOT(17), SLOT(28))
                emulb(SLOT(19), SLOT(19), 1065353217)
                emul(SLOT(29), SLOT(29), SLOT(18))
                emul(SLOT(30), SLOT(30), SLOT(19))
                eadd(SLOT(31), SLOT(29), SLOT(30))
                emul(SLOT(16), SLOT(11), SLOT(24))
                if iszero(eeq(SLOT(16), SLOT(31))) { fail(8) }
            }

            // ------------------------------------------------------------ FRI
            {
                // alpha powers (reuse the register area)
                let ap := BIG()
                ebase(ap, 1)
                for { let k := 1 } lt(k, 446) { k := add(k, 1) } {
                    emul(add(ap, mul(160, k)), add(ap, mul(160, sub(k, 1))), SLOT(2))
                }
                eset(SLOT(15), add(ap, mul(160, regsWidth)))
                ebase(SLOT(12), 0)
                ebase(SLOT(13), 0)
                ebase(SLOT(14), 0)
                for { let k := 0 } lt(k, regsWidth) { k := add(k, 1) } {
                    ecd(SLOT(16), add(open, mul(20, k)))
                    emul(SLOT(16), SLOT(16), add(ap, mul(160, k)))
                    eadd(SLOT(12), SLOT(12), SLOT(16))
                    ecd(SLOT(16), add(open, mul(20, add(regsWidth, k))))
                    emul(SLOT(16), SLOT(16), add(ap, mul(160, add(regsWidth, k))))
                    eadd(SLOT(13), SLOT(13), SLOT(16))
                }
                for { let k := 0 } lt(k, 10) { k := add(k, 1) } {
                    let j := add(mul(2, regsWidth), k)
                    ecd(SLOT(16), add(open, mul(20, j)))
                    emul(SLOT(16), SLOT(16), add(ap, mul(160, j)))
                    eadd(SLOT(14), SLOT(14), SLOT(16))
                }
                emulb(SLOT(3), SLOT(1), gen(logN)) // zeta_next
                let gh := gen(logH)
                for { let q := 0 } lt(q, 28) { q := add(q, 1) } {
                    let x := mulmod(3, bexp(gh, revb(mload(add(IDX(), shl(5, q))), logH)), P())
                    mstore(add(QX(), shl(5, q)), x)
                    esubb(SLOT(16), SLOT(1), x)
                    esubb(SLOT(17), SLOT(3), x)
                    emul(add(QD(), mul(160, q)), SLOT(16), SLOT(17))
                }
                ebatchinv(QD(), 28, QSCR())
                for { let q := 0 } lt(q, 28) { q := add(q, 1) } {
                    let idx := mload(add(IDX(), shl(5, q)))
                    let x := mload(add(QX(), shl(5, q)))
                    let row := add(qdata, mul(q, qs))
                    // sx_t = sum alpha^k row[k] (Montgomery words, one R^-1 at the end)
                    {
                        let s0 := 0
                        let s1 := 0
                        let s2 := 0
                        let s3 := 0
                        let s4 := 0
                        for { let k := 0 } lt(k, regsWidth) { k := add(k, 1) } {
                            let m := cdw(add(row, shl(2, k)))
                            let a := add(ap, mul(160, k))
                            s0 := add(s0, mul(m, mload(a)))
                            s1 := add(s1, mul(m, mload(add(a, 32))))
                            s2 := add(s2, mul(m, mload(add(a, 64))))
                            s3 := add(s3, mul(m, mload(add(a, 96))))
                            s4 := add(s4, mul(m, mload(add(a, 128))))
                        }
                        mstore(SLOT(18), mulmod(mod(s0, P()), RINV(), P()))
                        mstore(add(SLOT(18), 32), mulmod(mod(s1, P()), RINV(), P()))
                        mstore(add(SLOT(18), 64), mulmod(mod(s2, P()), RINV(), P()))
                        mstore(add(SLOT(18), 96), mulmod(mod(s3, P()), RINV(), P()))
                        mstore(add(SLOT(18), 128), mulmod(mod(s4, P()), RINV(), P()))
                    }
                    {
                        let s0 := 0
                        let s1 := 0
                        let s2 := 0
                        let s3 := 0
                        let s4 := 0
                        let qrow := add(row, shl(2, regsWidth))
                        for { let k := 0 } lt(k, 10) { k := add(k, 1) } {
                            let m := cdw(add(qrow, shl(2, k)))
                            let a := add(ap, mul(160, add(mul(2, regsWidth), k)))
                            s0 := add(s0, mul(m, mload(a)))
                            s1 := add(s1, mul(m, mload(add(a, 32))))
                            s2 := add(s2, mul(m, mload(add(a, 64))))
                            s3 := add(s3, mul(m, mload(add(a, 96))))
                            s4 := add(s4, mul(m, mload(add(a, 128))))
                        }
                        mstore(SLOT(19), mulmod(mod(s0, P()), RINV(), P()))
                        mstore(add(SLOT(19), 32), mulmod(mod(s1, P()), RINV(), P()))
                        mstore(add(SLOT(19), 64), mulmod(mod(s2, P()), RINV(), P()))
                        mstore(add(SLOT(19), 96), mulmod(mod(s3, P()), RINV(), P()))
                        mstore(add(SLOT(19), 128), mulmod(mod(s4, P()), RINV(), P()))
                        calldatacopy(ROWSCR(), qrow, 40)
                        let l1 := add(LEAVES(1), shl(6, q))
                        mstore(l1, idx)
                        mstore(add(l1, 32), keccak256(ROWSCR(), 40))
                    }
                    calldatacopy(ROWSCR(), row, shl(2, regsWidth))
                    let l0 := add(LEAVES(0), shl(6, q))
                    mstore(l0, idx)
                    mstore(add(l0, 32), keccak256(ROWSCR(), shl(2, regsWidth)))
                    // ro = (A (zeta_next - x) + B (zeta - x)) / ((zeta - x)(zeta_next - x))
                    esub(SLOT(16), SLOT(12), SLOT(18))
                    eadd(SLOT(16), SLOT(16), SLOT(14))
                    esub(SLOT(16), SLOT(16), SLOT(19)) // A
                    emul(SLOT(17), SLOT(18), SLOT(15))
                    esub(SLOT(17), SLOT(13), SLOT(17)) // B
                    esubb(SLOT(34), SLOT(3), x)
                    emul(SLOT(16), SLOT(16), SLOT(34))
                    esubb(SLOT(35), SLOT(1), x)
                    emul(SLOT(17), SLOT(17), SLOT(35))
                    eadd(SLOT(32), SLOT(16), SLOT(17))
                    emul(SLOT(32), SLOT(32), add(QD(), mul(160, q)))
                    // folding rounds
                    let sib := add(row, add(shl(2, regsWidth), 40))
                    let i := idx
                    let lh := logH
                    for { let r := 0 } lt(r, rounds) { r := add(r, 1) } {
                        let la := 3
                        if eq(r, sub(rounds, 1)) { la := lastLa }
                        let ar := shl(la, 1)
                        let pos := and(i, sub(ar, 1))
                        for { let j := 0 } lt(j, ar) { j := add(j, 1) } {
                            let ej := add(EV(), mul(160, j))
                            switch eq(j, pos)
                            case 1 {
                                eset(ej, SLOT(32))
                                let lb := add(LB(), mul(20, j))
                                mstore(lb, shl(224, montle(mload(ej))))
                                mstore(add(lb, 4), shl(224, montle(mload(add(ej, 32)))))
                                mstore(add(lb, 8), shl(224, montle(mload(add(ej, 64)))))
                                mstore(add(lb, 12), shl(224, montle(mload(add(ej, 96)))))
                                mstore(add(lb, 16), shl(224, montle(mload(add(ej, 128)))))
                            }
                            default {
                                ecd(ej, sib)
                                calldatacopy(add(LB(), mul(20, j)), sib, 20)
                                sib := add(sib, 20)
                            }
                        }
                        let lf := add(LEAVES(add(2, r)), shl(6, q))
                        i := shr(la, i)
                        lh := sub(lh, la)
                        mstore(lf, i)
                        mstore(add(lf, 32), keccak256(LB(), mul(20, ar)))
                        foldrow(i, lh, la, SLOT(add(36, r)))
                    }
                    if iszero(eeq(SLOT(32), SLOT(4))) { fail(9) }
                }
                // Merkle multiproofs: trace, quotient, then every FRI round
                let sp := mload(M(12))
                sp := merkle(LEAVES(0), logH, sp, calldataload(add(pOff, 1)))
                sp := merkle(LEAVES(1), logH, sp, calldataload(add(pOff, 33)))
                let lh := logH
                for { let r := 0 } lt(r, rounds) { r := add(r, 1) } {
                    let la := 3
                    if eq(r, sub(rounds, 1)) { la := lastLa }
                    lh := sub(lh, la)
                    sp := merkle(LEAVES(add(2, r)), lh, sp, calldataload(add(friRoots, shl(5, r))))
                }
                if iszero(eq(sp, mload(M(13)))) { fail(10) }
            }
        }
    }
}
