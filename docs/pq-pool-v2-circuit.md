# Pool v2: the batched withdraw circuit (milestone 2, updated for milestone 3)

Crate: provers/pq-pool-circuit (Plonky3 at git rev 0d803737, portable git deps, no absolute paths).
Build/test: cargo +1.99.1 test --release (set CARGO_TARGET_DIR to keep build output outside the repo).
Measure: cargo run --release -- <n> <log_blowup> <queries> <pow> <arity> <cap>
Contracts, gas and the testnet run: docs/pq-pool-v2-contracts.md.

## What one batch proves

For each item j (a power-of-two number of items, one 1024-row block each, width 218):

- Withdraw (flag 0): the input note cm = P(TAG_CM, v_in, rho, own) is a leaf of the tree with root old_root
  (depth-20 Poseidon2 Merkle path); own = C(npk, auth_pk) where (npk, nf) = P(TAG_KEY, nk);
  a 248-bit Lamport one-time signature under auth_pk signs msg = P(TAG_MSG, C(ext[8], cm_out[8]))[0..8], taken
  as 8 limbs of 31 bits; v_in = v_out + amount, all three in [0, 2^28); the change note cm_out is appended.
- Deposit (flag 1): v_out = amount and cm_out is appended (no membership; padding = amount-0 deposits).
- Every item appends cm_out at leaf_start + j (append-only insertion inside the proof).
- Record chain: chain' = C(chain, P(TAG_REC, flag, amount, nf[4], C(ext, cm_out)[8], 0)[0..8]). Starts at 0.

Public values (25): old_root[8], new_root[8], leaf_start, chain_final[8].
Hash: Poseidon2 width 16 over KoalaBear with the standard Plonky3 constants. C(a, b) = P(a || b)[0..8].

## Asset scope

The AIR does not carry an asset id. Each ShadePoolV2 deployment custodies one asset (`address(0)` for native
ETH, otherwise that ERC-20). Withdrawal `ext` is `keccak(chainid, pool, recipient, relayer, fee)`, so the
public record chain binds the proof to one pool and therefore to one asset. Deposit records use a zero ext and
never pay; inserting one still requires a queued deposit that this pool funded in its own asset. A second pool
with the same hasher and verifier cannot redeem the first pool's withdrawal proof. The circuit, the 25 public
inputs and PoolRecordHasher are unchanged. Testnet only, unaudited.

## Contract obligations (implemented in ShadePoolV2, milestone 3)

- recompute chain_final from calldata records (3 Poseidon2 permutations per record, PoolRecordHasher);
- require old_root == current root, leaf_start == current leaf count, then store new_root;
- reject reused nullifiers (nf, 4 elements) and pay amount for flag-0 records;
- ext = 8 words of keccak256(chainid, pool, recipient, relayer, fee) mod p, recomputed on-chain;
- flag-1 records with amount > 0 consume the deposit queue in order; amount-0 deposits are padding.

## Trust model and the privacy tradeoff (choice made)

Without recursion the batch prover sees every spend witness. Each note carries a one-time key (nk + Lamport
key) and the circuit verifies the owner's signature over (ext, cm_out): the aggregator cannot redirect the
payout, change the fee or steal the change note. The aggregator learns which note is spent and its value, so
privacy holds against the chain but not against the aggregator; the solo escape hatch (a batch of one proved by
the user) avoids that. A recursive aggregator is the later upgrade.

Lamport message: 248 bits (two 4-element digests' worth, 8 x 31-bit limbs). Second-preimage security on the
message hash is about 248-bit classical / about 124-bit quantum (Grover), above the 100-bit PQ target. The
previous 124-bit message (about 62-bit PQ) is retired; its fixtures are in results/fixtures-m2-124bit.
Each key signs once; a note is spent once, so keys are never reused.

## Measurements at 248 bits (8-core box, lb6/q28/pow20, arity 8, Keccak MMCS and transcript)

| items | rows | prove | peak RSS | proof bytes (native) | EVM encoding |
|---|---|---|---|---|---|
| 1 | 1,024 | 83 ms | 75 MiB | 78,727 | 75,837 |
| 2 | 2,048 | | | | 83,133 |
| 16 | 16,384 | 1.1 s | 1.1 GiB | 101,564 | |
| 32 | 32,768 | 2.1 s | 2.3 GiB | 113,532 | 110,927 |
| 64 | 65,536 | 4.4 s | 4.5 GiB | 120,528 | |

Other settings: lb7/q24 gives 103,456 B at 32 items and 111,200 B at 64 items (9 GB RAM); lb4/q44 gives
134,955 B at 16 items. Raw rows: results/measure.jsonl (124-bit rows: results/measure-m2-124bit.jsonl).

Choice: batch cap 32 (ShadePoolV2.MAX_BATCH). A transaction must stay under the 128 KiB txpool limit: a 32-item
batch is about 111 KB of proof plus 53 bytes per record and 56 bytes per withdrawal (about 3.5 KB). 64 items
(about 118 KB plus 7 KB) leaves no margin. The pool also caps proofs at 120,000 bytes.

## Verifier slot and the Stylus path

See docs/pq-pool-v2-contracts.md.
