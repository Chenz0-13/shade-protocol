# Threat-model scorecard

Testnet only, unaudited. No token is offered and there is no token sale.

This is a description of what is hidden and what is visible in the tree as it is, not a promise about a later design. "Financial privacy" here means the note opening is not published by `ShadePoolV2`. Disclosure is user-controlled: a viewing key or a regulator capability is created in the client, and the pool contract does not store one.

Stylus on Robinhood Chain testnet (46630) is paused. `ArbWasm.activationGas` is `2^64-1`. The live pool verifier is `PoolStarkVerifier.sol`. The Stylus port under `provers/pq-pool-stylus/` is built and not activated. See `docs/pq-pool-v2-m1-stylus.md`.

## Who sees what

| Adversary | Hidden today | Visible today |
| --- | --- | --- |
| On-chain observer | Note value, owner, blinding, rho, and the spending key, for a deposit that is only a commitment in the queue. The STARK witness. The X-Wing note envelope, which is not an on-chain field. | The commitment queued, the amount that funded it, the depositor address, and the queue time. Each withdrawal's recipient, relayer, value, and fee. The nullifier once it is spent. The new root, the leaf count, and the fact of a batch. Exit requests: nullifier, requester, bond, time. Pool pauses do not exist; there is no pause flag to read. `tokenLiability` on an ERC-20 pool. |
| Batch builder / relayer | A user's solo batch is built and submitted by that user. The builder does not see that witness. Lamport spend auth is what stops a builder who does see a witness from spending the note as their own. | A batched withdrawal is proved by whoever assembles the batch. That builder receives the spend witnesses for the notes in the batch, including the Lamport signature that opens the note. The contract still checks the proof, the nullifier set, and the ext binding (`keccak(chainid, pool, recipient, relayer, fee)`). The builder can read the witness. The builder cannot redirect the payment without a new proof the note owner signed. Prefer a solo batch when the witness must not be shown to a builder. |
| Public RPC provider | The note opening, unless the user or a relayer sent it to that provider in some other call. | `eth_getLogs` on the pool returns `Deposited` (owner, amount, commitment), `Withdrawn` (nullifier, recipient, value, relayer, fee), `ExitRequested`, and the queue-lifecycle events. Mempool transactions show the same calldata a builder sees. This log metadata is the leak targeted by a later phase. It is not fixed here. |
| Future quantum attacker | Hash-only commitments, the Plonky3 STARK (hash-based, no trusted setup), 248-bit Lamport spend auth, X-Wing note delivery for a recipient who published a v2 address, and SLH-DSA on the guard once the hand-off below is executed. | Groth16 legacy pools (Tier 3). Note format 1, which is secp256k1 ECDH, for a recipient who still has a v1 address. Regulator capabilities, which are secp256k1 encryption keys in the client (`src/core/crypto/regulator.ts`), not a post-quantum key. The timelock proposer, until the 29 Dec 2026 hand-off is executed: today that proposer is an ECDSA account. `ShaderPQStatus.proofSystemPQ` and `operatorSignaturesPQ` are hard-coded false. WorkBond custody on the deployed testnet contract is still the operator's ECDSA account. |

## What is post-quantum today, and what is not

Post-quantum in this tree, for the core pool:

- The pool-v2 statement is a hash-only Plonky3 STARK. It does not use a Groth16 trusted setup.
- Spend authorisation inside that statement is a 248-bit Lamport one-time signature.
- Note format v3 uses X-Wing. A stored format-3 envelope is not opened by a discrete-log break alone.
- `SlhDsaVerifier` checks SLH-DSA-SHA2-128s. `ShaderPQGuard` requires that signature and an ECDSA signature on the same EIP-712 digest. The guard does not hold the proposer role until the hand-off in `docs/pq-governance-handoff.md` is executed (window 29 Dec 2026 5:51 PM AEST through 12 Jan 2027 5:51 PM AEST).

Not post-quantum:

- Tier 3 Groth16 pools (`ShadePool`, NEAR, Solana). See `LEGACY.md`.
- Format 1 notes.
- Regulator keys and any ECDSA-only governance action taken before the hand-off, including `cancel` on the queued operation.
- The deployed WorkBond at `0x622CB1860d8e9D1E7F90D5Bc550e5BC2cca9b133`, which predates the hybrid paths in source.

## Viewing keys and disclosure

Optional viewing keys and disclosure bundles live in the client and in the compliance types (`src/core/crypto/pqKeys.ts`, `src/core/crypto/noteV3.ts`, `src/core/crypto/regulator.ts`, `src/core/compliance/`). `ShadePoolV2.sol` has no viewing-key argument, no disclosure bundle, and no regulator public key. A user discloses a note by giving someone the opening or a capability. The contract cannot do that for them, and it cannot stop them.

## Builder witness, restated

A withdrawal batch is a single STARK. Whoever builds it holds every spend witness in that batch. Lamport stops that party from authorising a different spend. It does not stop them from reading the witness. A solo batch (`submitBatch` with the user's own one-item proof) does not hand the witness to a third-party builder. `requestExit` is the forced-inclusion path when aggregators are ignoring a nullifier. It is not required for a user who can land their own transaction. The liveness rules on that function are in `docs/pq-pool-v2-contracts.md`.
