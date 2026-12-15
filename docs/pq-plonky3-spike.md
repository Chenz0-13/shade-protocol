# PQ step 4 — Plonky3 (FRI) spike for pool v2 withdrawals

Branch: pq/s4-plonky3 (on pq/s3-timelock). Status: **spike**. Testnet 46630 read-only calls only, nothing was deployed.
Code: provers/plonky3-spike (a standalone crate with path deps on Plonky3 main 0d803737, v0.8.0). Raw results: provers/plonky3-spike/results/.

## What was proven

- Field and stack: KoalaBear base field, quintic extension (ext5) as the challenge field, TwoAdicFriPcs, max FRI arity 2^3, cap height 0.
- Hashing: hash-only, Keccak-256 Merkle trees and a Keccak Fiat–Shamir challenger. These are the EVM-native choice, so a Stylus verifier can use the keccak host I/O.
- Statement (a **proxy**): 64 Poseidon2 (width 16) permutations per withdrawal. That covers a depth-20 Merkle path plus the commitment, nullifier, rho, binder and extData hashes at 8-element digests. Proved with Plonky3's VectorizedPoseidon2Air (164 columns, V=1). It does **not** constrain the wiring between permutations, the range checks, or the value balance. A real withdraw AIR will be somewhat wider, so expect proofs that are about 10–30% larger.
- Batch: N withdrawals are packed into one trace (height = next power of two of 64·N).

## Security actually achieved

These are Plonky3's own p3-uni-stark proven_security figures, for the list-decoding (Johnson-bound) regime, with the grinding bits included. Conjectured figures are shown too.

| config | proven (LDR) | conjectured |
|---|---|---|
| ext5, log_blowup 4, 44 queries, 16 pow bits | **103** | 128 |
| ext5, lb5, 36 q, 20 pow | **108–109** | 128 |
| ext5, lb6, 28 q, 20 pow | **103** | 125–128 |

- The ext4 challenge field could not reach 100 proven bits at any query count tried (up to 72 queries at lb4 with 20 pow bits). It is limited by the field size, so **ext5 is required** for decision 3.
- The unique-decoding-regime figure is about 56 bits. We rely on the Johnson-bound LDR analysis, which is what Plonky3 reports as "proven".

## Prover (this box: 8 cores, CPU only, no GPU)

| N | config | prove | peak RSS | proof bytes |
|---|---|---|---|---|
| 16 | lb4 q44 | 0.03 s | 19 MiB | 85,957 |
| 64 | lb4 q44 | 0.09 s | 60 MiB | 104,198 |
| 256 | lb4 q44 | 0.30 s | 228 MiB | 118,953 |
| 1024 | lb4 q44 | 1.3 s | 902 MiB | ~139,500 (**over the 128 KiB txpool limit**) |
| 64 | lb5 q36 | 0.17 s | 116 MiB | 93,270 |
| 256 | lb5 q36 | 0.66 s | 452 MiB | 107,090 |
| 64 | lb6 q28 | 0.40 s | 228 MiB | 77,606 |
| 256 | lb6 q28 | 1.3 s | 899 MiB | 90,330 |
| 1024 | lb6 q28 | 4.8 s | 3.5 GiB | 109,198 |

Native verify takes about 10–11 ms. Proving is not a bottleneck.

## On-chain cost on 46630

What was measured:

1. **Calldata.** This is a read-only eth_estimateGas on 46630 for a tx carrying only the proof bytes to a code-less address.
   - The results match the EIP-7623 calldata floor (21000 + 40 gas per non-zero byte).
   - ArbGasInfo reports an L1 calldata price of 0 on this chain, so L2 gas is the whole cost.
2. **Verifier execution.** We counted wasm instructions with the real Plonky3 verifier compiled to wasm32-wasip1 and run under wasmtime with fuel metering. The verify run needs 2 MiB of memory, within Stylus's 128-page limit.
   - The generic p3-uni-stark verifier spends about 145M of its 173–195M instructions on a **symbolic evaluation of the AIR**, which sizes the quotient and checks next-row reads. That step is identical for every proof of a fixed AIR, so an on-chain verifier would hardcode its result.
   - The remaining "core verify" (deserialize, OOD constraint check, FRI queries, software Keccak) is 28–42M instructions.
3. **Stylus parameters**, read live from ArbWasm (0x71): stylusVersion 3, ink price 10,000 per gas, 2 free pages, page limit 128.

What is modelled:

- Stylus execution gas = core instructions × 200–400 ink per instruction (Arbitrum's published opcode table: ALU ops 70–160, loads and stores 670–950, branches 765, calls 3,800) ÷ 10,000, plus read_args (0.504 gas per byte) plus about 30k for memory pages.
- This uses software Keccak. Host Keccak would be cheaper: about 34k gas for the 1,868 calls at N=64.

| N | config | proof B | measured calldata-only tx gas | core verify instr. | Stylus exec (modelled) | **total tx gas** | **per withdrawal** | generic p3 verifier, unmodified |
|---|---|---|---|---|---|---|---|---|
| 16 | lb4 q44 | 85,957 | 3,474,506 | 29.3M | 0.66–1.25M | 3.45M | 215k | 6.7M |
| 64 | lb4 q44 | 104,198 | 4,208,183 | 35.9M | 0.80–1.52M | 4.17M | **65k** | 7.2M |
| 256 | lb4 q44 | 118,953 | 4,801,556 | 42.2M | 0.93–1.78M | 4.76M | **18.6k** | 7.6M |
| 64 | lb6 q28 | 77,606 | 3,140,325 | 28.1M | 0.63–1.19M | 3.11M | **48.7k** | 6.5M |
| 256 | lb6 q28 | 90,330 | 3,651,147 | 33.4M | 0.74–1.41M | 3.62M | **14.1k** | 6.9M |
| 1024 | lb6 q28 | 109,198 | 4,410,103 | 41.7M | 0.92–1.75M | 4.37M | **4.3k** | 7.5M |

- The total = max(calldata floor, standard calldata gas + execution).
- With a fixed-AIR Stylus verifier, **the EIP-7623 floor binds in every row**. The total is therefore the measured calldata-only figure, and verification execution is effectively "free" underneath the floor.
- **Proof bytes are the cost driver**, at about 40 gas per byte.
- Per-withdrawal state work (nullifier SSTORE, commitment insert, token transfer, roughly 50–70k) is *not* included above.
- A Solidity FRI verifier (Stage A estimate: 6–7M exec) would not sit under the floor. It would cost about 7.7–8.5M per batch, which is about 120k per withdrawal at N=64 and about 33k at N=256.

## Stylus deployability (risk)

- The spike wasm, which includes prover code, std and WASI, is 1.6 MB (274 KB brotli).
- Arbitrum's current documented limits are 128 KB uncompressed and 24 KB compressed.
- A no_std verifier for one fixed AIR (Keccak via host, hardcoded quotient degree, no serde) is plausible at well under 128 KB. Hitting 24 KB compressed may still need a split into two contracts, for example FRI/Merkle in one and the OOD constraint evaluation in another.
- This is unproven. It is the first thing the next step must measure.

## Verdict

- **GO (conditional) for batched pool v2** with a Plonky3 KoalaBear/ext5 FRI proof and a Stylus verifier, at N ≥ 64. The cost is about 50–65k gas per withdrawal at N=64 and 14–19k at N=256, plus state work. That is comparable to or cheaper than today's per-withdrawal Groth16 path. At 0.01 gwei on 46630, a whole N=256 batch costs about 0.00004 ETH.
- **NO-GO for unbatched (per-withdrawal) PQ proofs.** Even at N=1 a proof is about 55–60 KB, so each tx costs about 2.4M gas.
- **NO-GO on running the unmodified generic verifier on-chain.** It costs about 6.5–7.6M and spends most of that re-deriving AIR facts.

## Recommended next step (pool v2)

1. Write a fixed-AIR, no_std **Stylus verifier** for this exact config.
   - Hardcode the quotient chunk count and constraint folding, and use host Keccak.
   - Deploy it on 46630 and measure real gas and code size against the 24 KB compressed limit. Split it if needed.
2. Write the **real withdraw AIR**: wiring and Merkle-path selection, the nullifier/commitment/binder relations, range checks and value balance. Re-measure width and proof size.
3. **Shrink the proof**, since calldata dominates.
   - Sweep cap_height (4–8), more grinding (pow 20→24 with fewer queries), higher blowup for large batches, and FRI arity.
   - Choose lb4/q44 for N ≤ 256 and lb5–lb6 for N up to 1024, which keeps proofs under the 128 KiB txpool limit.
4. Set the **per-pool batch cap** (decision 2) so that the proof stays under 128 KiB at the chosen config, for example N ≤ 256 at lb4 or N ≤ 1024 at lb6.

## Reproduce

- Build: CARGO_TARGET_DIR=<dir> cargo +1.99.1 build --release (add --no-default-features --target wasm32-wasip1 for wasm).
- Prove: plonky3-spike <N> <log_blowup> <queries> <pow> <arity> 5 <cap> 1. This writes /tmp/p3proof_<N>_<lb>_<q>.bin.
- Verify from stdin: plonky3-spike verify <lb> <q> <pow> <arity> <cap> < proof. P3_STOP=air|deser|sym stops early, for the fuel split.
- Fuel: wasmtime run -W fuel=<n> <wasm> verify ..., binary-searched for the smallest passing n.

Note: the AIR round constants come from a seeded StdRng. SmallRng differs between 32-bit and 64-bit targets, which broke the wasm verification of native proofs during the spike.
