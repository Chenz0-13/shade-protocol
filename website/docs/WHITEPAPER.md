# Shader Protocol whitepaper

Version 1 (draft) · 16 December 2026

> **Testnet only, unaudited.** Shader Protocol is experimental software. It has not been independently audited. The Groth16 proving keys are a single-party development setup. No token is offered and there is no token sale. No mainnet deployment exists. Nothing here is financial, legal or tax advice.

The shorter overview is the [litepaper](litepaper.html). Source repository: <https://github.com/Chenz0-13/shade-protocol>.

## Abstract

Shader Protocol is a shielded-note system for private transfers and dark-pool experiments. Users hold value as commitments in a Merkle tree and spend notes by revealing a nullifier and proving, in zero knowledge, that the note exists and that value is conserved. The first generation of pools proves spends with Groth16 over BN254 and delivers notes with secp256k1 encryption.

This paper describes the post-quantum work that is live on testnet as of December 2026, and the parts that are only planned. The design goals agreed for that work are: hash-only commitments, hybrid ML-KEM note encryption, and a proof verifier that can be swapped through a timelock, moving to STARKs. On Robinhood Chain testnet (chain id 46630) three pieces are deployed: note format v3 (hybrid X-Wing encryption), the ShaderPQGuard governance guard (ECDSA plus SLH-DSA over EIP-712), and pool v2 (hash-only commitments with batched Plonky3 STARK proofs verified in Solidity). A full 32-withdrawal batch on pool v2 cost about 491k gas per withdrawal on testnet, against about 10.5M per withdrawal in the first pool v2 run. A Rust/Stylus verifier measured about 202k per withdrawal on a local Nitro node and is planned to be swapped in once Stylus activations reopen.

## 1. Motivation

Public ledgers make balances, counterparties, order flow and strategy visible to everyone, forever. Shielded pools hide amounts and links between deposits and withdrawals, but they rest on assumptions that a large enough quantum computer would break:

- **Groth16 over BN254** relies on pairing and discrete-log assumptions. A quantum attacker could forge proofs.
- **secp256k1 note encryption and stealth addresses** can be broken later. Anyone who stores encrypted notes today could read them once discrete logs fall ("harvest now, decrypt later").
- **ECDSA governance and operator keys** could be forged, letting an attacker change parameters or produce false evidence.

The post-quantum plan therefore replaces curve-based note delivery with a hybrid key encapsulation mechanism, replaces pairing-based proofs on EVM chains with hash-based STARK proofs, and protects governance with a hash-based signature alongside ECDSA.

## 2. System model

- **Notes.** A note is a commitment to a value, secret blinding factors, an owner, an asset and a home chain. The note opening is delivered off-chain to its recipient.
- **Pools.** A pool stores a Merkle tree of commitments, a root history and a set of spent nullifiers. A deposit adds a commitment. A spend proves membership of an unspent note and publishes its nullifier.
- **Clients.** Keys, note scanning and proving happen on the user's device.
- **Relayer.** An optional service that submits a withdrawal or private send so the payout is not tied to the user's wallet. It takes its fee from the shielded amount.
- **Governance.** On EVM testnet, parameter changes go through `ShadrTimelock` with a hard-coded 14-day delay.
- **Dark pool.** An operator matcher for sealed orders (Section 10).

## 3. Threat model

| Adversary | Capability | What protects against it |
| --- | --- | --- |
| Chain observer | Sees all transactions, commitments, nullifiers and ciphertexts | Commitments hide values; proofs reveal no witness; note encryption hides openings |
| Quantum attacker (future) | Breaks discrete logs and pairings; runs Grover search | Hybrid X-Wing note delivery; hash-based pool v2 proofs; SLH-DSA governance signatures; 248-bit Lamport messages |
| Setup holder (Groth16) | Anyone who kept the single-party development setup parameters can forge Groth16 proofs | Testnet only. A multi-party ceremony applies only to the Groth16 pools on Solana/NEAR. Pool v2 needs no trusted setup |
| Relayer or batch builder | Sees requests it relays; in pool v2, sees spends inside a batch it proves | Payout binding; solo batch escape hatch |
| Dark-pool operator | Opens sealed orders | Custody fix: orders carry no spending key; traders prove their own legs |
| Governance key holder | Can queue parameter changes | 14-day timelock; PQ guard requires two signature types |

Out of scope: network-level metadata (IP addresses, timing), endpoint compromise, and loss of a user's spending key.

## 4. Commitments and nullifiers

### 4.1 Groth16 pools (note format v2 openings)

```
assetTag   = Poseidon(7, assetId)
chainTag   = Poseidon(9, chainHome)
packed     = Poseidon(assetTag, chainTag)
commitment = Poseidon(1, value, blinding, rho, owner, packed)
nullifier  = Poseidon(2, spendingKey, commitment, leafIndex)
rhoOut     = Poseidon(6, nullifier, outputIndex)
```

The nullifier is bound to the commitment and the leaf index, so two notes that reuse `rho` do not share a nullifier. `extDataHash` binds recipient, relayer, fee, pool and chain; the contract recomputes it from the call it executes.

### 4.2 Pool v2 (hash-only)

Pool v2 uses Poseidon2 over the small field KoalaBear. A withdrawal note is `cm = P(TAG_CM, v_in, rho, own)`, with `own = C(npk, auth_pk)`, where `(npk, nf) = P(TAG_KEY, nk)`. The tree is depth 20. All commitments are hashes; no curve points are used.

## 5. Note format v3 and hybrid X-Wing encryption

Note format v3 changes only how a note opening is delivered. Commitments, nullifiers and circuits are unchanged, and no contract stores or parses the envelope, so v3 changes no gas cost and needs no redeploy.

Envelope layout:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 1 | version = 0x03 |
| 1 | 1 | scheme = 0x01 (X-Wing, HKDF-SHA-256, AES-256-GCM) |
| 2 | 16 | detection tag |
| 18 | 1120 | X-Wing ciphertext (ML-KEM-768 ciphertext 1088 bytes, X25519 ephemeral 32 bytes) |
| 1138 | 12 | AES-GCM IV |
| 1150 | 16 | AES-GCM tag |
| 1166 | n | encrypted note plaintext |

With `ss` the X-Wing shared secret and `ct` the X-Wing ciphertext:

```
salt = SHA-256("shade.note.v3.salt")
tag  = HKDF-SHA-256(ss, salt, "shade.note.v3.tag|" || ct, 16)
key  = HKDF-SHA-256(ss, salt, "shade.note.v3.key|" || ct, 32)
aad  = header (bytes 0..17) || noteAad(commitment)
```

- **Hybrid security.** A stored note stays private while either ML-KEM-768 or X25519 holds.
- **Recipient detection.** Format 3 drops the curve stealth point. The recipient decapsulates, recomputes the tag and compares it in constant time. Tags are fresh per note.
- **Key derivation.** The post-quantum viewing key is derived from the spending key (or a random seed), never from a curve secret whose public key is published.
- **Addresses.** Address v2 adds the 1,216-byte post-quantum public key. v1 addresses still parse.
- **Default and downgrade path.** With the default "auto" setting, recipients with a v2 address get v3, and older v1 addresses get format 1 (secp256k1 ECDH). A sender who needs post-quantum protection must require format 3, which errors rather than falling back.
- **Size.** A typical envelope grows from about 271 bytes to about 1,376 bytes. Scanning a note not addressed to you took 1.8–1.9 ms in v3 against 2.8–3.1 ms in format 1, in the repository's JavaScript measurement.
- **Not covered.** Regulator disclosures and dark-pool order sealing still use their existing schemes.
- **Testing.** ML-KEM-768 vectors from NIST ACVP and the X-Wing draft vectors are checked in tests.

## 6. Groth16 pools versus pool v2

| | Groth16 pools | Pool v2 |
| --- | --- | --- |
| Proof system | Groth16 over BN254 | Plonky3 STARK, hash-based |
| Trusted setup | Yes; single-party development setup today | None |
| Commitments | Poseidon | Poseidon2 over KoalaBear |
| Quantum resistance of proofs | No | Hash-based |
| Batching | One proof per spend | Up to 32 items per proof |
| Chains | Solana devnet, Robinhood testnet, Elysium testnet, NEAR testnet | Robinhood testnet (EVM); HyperEVM and Base planned |

The current Groth16 pools remain the pools used by the testnet app. Pool v2 is a separate deployment.

## 7. Pool v2

Pool v2 is live on Robinhood Chain testnet (46630):

| Contract | Address |
| --- | --- |
| ShadePoolV2 | `0x4467b74051CBbD1B721D6c9031f72f54E0705Ba8` |
| PoolStarkVerifier (Solidity) | `0x4d460aFf9fFA66604eDdC47E6D037160fEc12dc9` |

### 7.1 What a batch proves

Each item is a withdrawal or a deposit, in a power-of-two number of items.

- **Withdrawal.** The input note is a leaf under the old root; a Lamport one-time signature under the note's key signs the payout details and the change note; `v_in = v_out + amount` with all values below 2^28 units; the change note is appended.
- **Deposit.** The amount is appended as a new note; zero-amount deposits are padding.
- **Record chain.** Each item extends a hash chain over its record. Public values (25): old root, new root, starting leaf index, final chain.

### 7.2 Contract checks

`submitBatch` is permissionless. It checks the item count (power of two, at most `maxBatchItems` ≤ 32), proof size (at most 120,000 bytes) and shape, recomputes the record chain, and checks the old root and leaf count. It then checks the STARK proof, rejects reused nullifiers, enforces deposit queue order, checks fee ≤ value and the per-epoch withdrawal cap, and pays out. Payouts use a 50k-gas call and fall back to a claimable balance.

Each withdrawal's external data (recipient, relayer, fee, chain id, pool) is bound through `keccak256(chainid, pool, recipient, relayer, fee)`.

### 7.3 STARK parameters and security

The Solidity verifier re-runs the Plonky3 Keccak transcript, evaluates 502 AIR constraints from a compiled register program at the out-of-domain point, checks the quotient, and runs FRI.

| Parameter | Value |
| --- | --- |
| Field | KoalaBear, degree-5 extension for challenges |
| log_blowup | 7 (blowup 128) |
| Queries | 22 |
| Query proof-of-work (grinding) | 28 bits |
| FRI arity | 8 |
| Estimated security | about 105 bits (proven-style) |

The earlier setting (blowup 64, 28 queries, 20 bits) gave about 104 bits. Proofs were made smaller because the testnet sequencer silently drops transactions larger than about 95 KB: the 32-item proof was about 101 KB and is now 84–86 KB, so a whole batch call is about 90 KB.

### 7.4 Batching, caps and the solo escape hatch

- **Batch cap.** 32 items (`ShadePoolV2.MAX_BATCH`). 64 items would leave no margin under the 128 KiB transaction limit.
- **Caps set by the timelock.** Maximum batch size, per-epoch (daily) withdrawal cap, TVL cap and exit bond. Testnet caps are tiny.
- **Verifier slot.** Only governance can change the verifier, through the 14-day timelock, after initialisation is locked.
- **Solo escape hatch.** Anyone can submit a batch, including a batch of one with their own proof. A bonded exit request gives a requester's own batch priority for a limited window; an unfulfilled request expires and its bond stays in the pool.

**Privacy tradeoff.** Without recursion, whoever builds a batch proof sees the spend witnesses in that batch. The owner's signature stops the builder from redirecting the payout, changing the fee or stealing the change note, but the builder learns which note is spent and its value. Privacy holds against the chain but not against the batch builder; the solo batch avoids that. A recursive aggregator is a later upgrade.

### 7.5 Measured gas

| Run | Batch | Gas | Per withdrawal |
| --- | --- | --- | --- |
| First testnet run | 2 withdrawals | 21,086,289 | about 10.5M |
| Optimised testnet run, Solidity verifier | 32 withdrawals | 15,720,951 | about 491k |
| Optimised testnet run, Solidity verifier | 32 deposits | 14,677,953 | — |
| Local Nitro node, full pool, Solidity verifier | 32 withdrawals | 15,747,581 | about 492k |
| Local Nitro node, full pool, Stylus verifier | 32 withdrawals | 6,479,881 | about 202k |

Optimisations included a raw-bytecode Poseidon2 permutation, a Yul record chain, verifier hot-path rewrites and a 64-coefficient final FRI polynomial. With Stylus, calldata (about 1.3M) and the record chain (about 3.1M for 32 records) dominate.

### 7.6 One pool per asset

Testnet only, unaudited. A ShadePoolV2 deployment custodies one asset. `address(0)` is native ETH. Any other
address is the only ERC-20 that pool holds, so testnet USDC and SHADR are separate pools. The STARK circuit is
unchanged. A withdrawal proof commits the pool address inside `keccak(chainid, pool, recipient, relayer, fee)`,
so a proof that pays the USDC pool cannot pay the ETH pool. Deposit records do not pay; they only open a queue
entry that pool already funded in its own asset. Caps are in that asset's base units. `unit` turns a circuit
amount below 2^28 into those units, which is how a 6-decimal token and an 18-decimal token stay apart. The
exit bond stays native ETH on every pool. Token transfers must move the exact declared amount. A shortfall
against the pool's accounted liability freezes token flows instead of paying one note with another's tokens.

### 7.7 Stylus path (planned)

`provers/pq-pool-stylus` is a no_std Rust port of the reference verifier with the same `verifyBatch(bytes,uint256[25])` interface and proof encoding. Stylus activations are paused chain-wide (ArbWasm activation gas set to 2^64−1), and activation still reverted on Robinhood testnet on 15 Dec 2026. Planned once activations reopen: deploy and activate the Stylus verifier, test it against the fixtures and testnet proofs, then queue the verifier swap on the timelock and wait 14 days. The pool does not change.

## 8. Lamport 248-bit custody signature

Each pool v2 note carries a one-time key, and the circuit verifies the owner's Lamport one-time signature over the payout details and the change commitment. The signed message is 248 bits (8 limbs of 31 bits). Second-preimage security on the message hash is about 248-bit classical and about 124-bit against a quantum attacker (Grover), above the 100-bit post-quantum target. The earlier 124-bit message (about 62-bit post-quantum) is retired. Each key signs once, and a note is spent once, so keys are never reused.

## 9. Post-quantum governance guard

| Contract | Address (Robinhood testnet, 46630) |
| --- | --- |
| ShaderPQGuard (EIP-712, version "2") | `0x592a2a2f2C868eccf7A3641E30A018Ee3e130348` |
| ShaderPQStatus | `0xb1521c3729626015FeCCEd11bf437a0BBcAA665f` |
| ShadrTimelock | `0x66b1B1A92b474AA5c02cea4728ADD1675c439a01` |

- **Hybrid authorisation.** The guard is meant to hold the timelock's proposer role. Every queue, cancel or renounce needs an ECDSA signature and an SLH-DSA-SHA2-128s (FIPS 205) signature over one EIP-712 digest. Because the digest is EIP-712, the ECDSA half can come from a hardware wallet that shows the target, call data, nonce and deadline.
- **Scope.** The guard's only target is the timelock. Keys and verifier change only through the 14-day timelock, need proof of possession, and a post-quantum key is never reinstalled.
- **Status.** `ShaderPQStatus` lets anyone read the posture. Today `isGovernancePQLocked()` reads false for the live timelock.
- **Cost.** An SLH-DSA verify costs about 1M gas; the signature is 7,856 bytes. A guard execution including the timelock queue used 1,266,118 gas on testnet.
- **Hand-off (queued).** `setProposer(guard)` was queued on the live testnet timelock. It is executable by anyone from 29 Dec 2026, 07:51 UTC (5:51 PM AEST) until 12 Jan 2027, 07:51 UTC; after that it goes stale and must be queued again. Until it executes, the deployer account remains proposer and can cancel it.
- **Attribution.** The SLH-DSA verifier is adapted from Mortise (MIT licence); see Section 16.
- **No quantum canary.** A pause switch triggered by quantum-computer reports was rejected, because it would add pause powers that could freeze funds. Responses go through the timelock, and users can always withdraw.

**WorkBond operator evidence.** Hybrid (ECDSA plus SLH-DSA) attestor statements and on-chain relay commitments exist in source, but the deployed testnet WorkBond predates them and needs a redeploy. Bond custody is still ECDSA.

## 10. Relayer

The testnet relayer submits a shielded withdrawal or private send so the user does not pay gas from their own wallet. The fee comes out of the shielded amount, and the pool pays that fee to the relayer address bound in the proof.

- **Permanent address.** <https://relayer.shaderprotocol.xyz>, served through a Cloudflare named tunnel.
- **Storage.** Neon Postgres keeps the job log (`relay_jobs`) and the note index (`note_index`). Database logging fails open: if the database is unavailable, relaying continues.
- **Checks.** The service verifies the proof with the pinned verification key, simulates the pool call, refuses when gas is above the fee or the gas-price cap, and limits body size and relays per minute. It does not log note secrets, proofs or IP addresses.
- **API.** `GET /v1/info`, `POST /v1/relay`, `GET /v1/status/:id`.
- **Chains.** Accepting on Robinhood Chain testnet (46630) and Elysium testnet (99801). HyperEVM testnet and Base Sepolia are turned off.

The relayer improves unlinkability between a payout and the user's wallet, but it sees the requests it relays. It is not a mixer for network metadata.

## 11. Dark pool and agent allowances

### 11.1 Dark pool and the custody fix

The dark pool is an operator matcher. Orders are sealed to the operator, who opens them to match buys against sells.

**Before the fix,** orders sealed to the operator carried the trader's spending key, and the operator proved both settlement spends, so it could spend any escrow.

**After the fix:**
- Orders never carry the spending key. Sealing or opening an order that carries one is refused.
- Matching returns one settlement leg per side. Each trader checks the leg against their own order (fill within size, price within range, correct payment and change) and proves their own spend.
- The operator checks both legs' proofs and output openings and applies both legs together. A match whose other side never answers can be cancelled.

**Remaining limits:**
- The operator still sees order details: price, size and counterparties.
- Settlement is not atomic on a real chain. A published honest leg could pay without being paid, so both legs need one pair-settlement verifier call (or an escrow that releases only on both). Not built.
- Anyone who learns an escrow opening can reserve the order until the match is cancelled, but cannot spend it.

### 11.2 Agent allowance v2

- **New public inputs:** `payeeHash` and `changeCommitment`.
- **Payee binding.** `payeeHash = Poseidon(11, payeeLo, payeeHi, resourceHash)`, recomputed in-circuit. A verifier computes it from its own address and the resource it charges for, so an intercepted proof cannot be redeemed by anyone else.
- **Change note.** The new note holds `value - amount` and `cap - amount` with the same expiry, owner, asset and chain. Version 1 burned the remainder.
- **Constraints.** 16,348 to 19,780.
- **Checks.** Unit tests, 51 malicious-prover mutations rejected, circomspect clean, and a one-off Groth16 check where swapping the payee or tampering with the change commitment fails.
- **Open.** No on-chain allowance verifier or contract exists yet.

### 11.3 Agentic DeFi (design only)

The design lets an agent act for a user within limits without holding the spending key: the agent holds a delegated allowance note, each action is a payee- and resource-bound spend, and policy can include an allowed-payee set and per-epoch cap. Nothing is built: no agent vault, no on-chain allowance verifier, no pair-settlement verifier, no post-quantum versions.

## 12. $SHADR testnet contracts

The $SHADR "Proof of Cover" contracts are deployed on Robinhood Chain testnet (46630) only, holding valueless test tokens. **No token is offered, there is no token sale, and nothing here is an offer of a security.**

| Contract | Role | Address |
| --- | --- | --- |
| ShadrToken | Fixed 1,000,000,000 supply minted once; no mint, owner, pause or upgrade | `0xd84eEE652dEE82e9BCE19bBAA18BAE5DA3C0fa9E` |
| ShadrTimelock | Only way to change parameters; 14-day delay | `0x66b1B1A92b474AA5c02cea4728ADD1675c439a01` |
| CoverLedger | Per-pool cover accounting without an oracle | `0x07B9a8db6f8cD9EE97b27d33F3Cf648f722F8674` |
| FeeRouter | Holds fee parameters and splits pool fees | `0x5262A9E096F206928ffd06BA988096b847b9A9Ca` |
| WorkBond | Bonds for relayers, attestors and curators; slashed on proven faults | `0x622CB1860d8e9D1E7F90D5Bc550e5BC2cca9b133` |
| CoverNoteMinter | Contract side of cover accrual and redemption | `0xef25fC3bfFb73a3f4BaC0a4e41321a06F26a4AE9` |

The cover verifiers reject everything until the cover circuits exist, so nothing can be minted from the cover rails yet.

## 13. Cross-chain status

| Chain | Status (December 2026) |
| --- | --- |
| Robinhood Chain testnet (46630) | Groth16 pool, pool v2, PQ guard and $SHADR contracts deployed |
| Kinetiq Elysium testnet (99801) | Groth16 pool deployed |
| Solana devnet | Groth16 pool deployed; stays on Groth16, labelled not post-quantum |
| NEAR testnet | Pool deployed; stays on Groth16, labelled not post-quantum |
| HyperEVM testnet (998) | Not deployed; pool v2 and guard planned |
| Base Sepolia (84532) | Not deployed; pool v2 and guard planned |
| Canton | 2-of-N attestation, not a proof verifier |

Note format v3 is off-chain delivery and works on every chain. The guard and pool v2 are EVM contracts. Stylus is specific to Arbitrum-based chains such as Robinhood. Private cross-chain teleport (two transports must agree, with per-epoch caps) is in development; message transports are stubs.

Naming a chain is an engineering target. Shader Protocol has no partnership with any of them.

## 14. Known limitations

- Not audited. Testnet only.
- Groth16 keys come from a single-party development setup. Anyone who kept the intermediate parameters can forge Groth16 proofs.
- The current Groth16 pools are not post-quantum. Solana and NEAR stay on Groth16 for now.
- Notes sent to v1 addresses use format 1 and are not post-quantum protected.
- Governance is not yet post-quantum locked: the hand-off is queued, not executed.
- Pool v2 batch builders see the spends in their batch, unless a user submits a solo batch.
- Pool v2 security is estimated (about 105 bits); the verifier is unaudited.
- The dark-pool operator sees order details, and on-chain settlement is not atomic.
- No on-chain allowance verifier exists.
- The deployed testnet WorkBond lacks the hybrid operator-evidence paths; bond custody is ECDSA.
- Zero-knowledge KYC proofs are not implemented.

## 15. Roadmap

No dates are promised, except the queued timelock hand-off, which is on-chain.

1. **Now.** Testnet pools, app and permanent relayer; note v3, PQ guard and pool v2 live on Robinhood testnet.
2. **Next.** Execute the guard hand-off (from 29 Dec 2026). Swap in the Stylus verifier once activations reopen (planned). Extend pool v2 and the guard to HyperEVM and Base testnets (planned). Atomic dark-pool settlement and an on-chain allowance verifier (not built). Recursive aggregation for pool v2 (research).
3. **Ceremony (Groth16 pools on Solana/NEAR only).** Multi-party trusted setup for the Groth16 pools that stay on Solana and NEAR. Not started. The EVM pool v2 path is a hash-only STARK and needs no trusted setup.
4. **Independent audit.** Not started.
5. **Guarded beta with caps.** Only after the audit (and, for the Groth16 pools on Solana/NEAR, the ceremony). Not promised.

### Track: SHADR as private money (long-term direction)

> Testnet only, unaudited. No token is offered and there is no token sale.

The long-term direction is to make SHADR itself private money: held as shielded notes and shielded by default, so a SHADR payment hides the sender, the recipient and the amount. This track builds on the shielded-note system above. It does not replace the phases above, and it adds no dates. Each step starts only when its listed dependency is finished. Running our own chain is out of scope.

**PM-1. Close the remaining pool v2 items (testnet).** Target: alongside "Next".
- Raise the pool v2 exit bond with a ShadrTimelock proposal (14-day delay), so a fake exit request that pauses batches for an hour costs real value. Raising the bond makes the pause expensive; it does not remove the pause.
- Decide how to handle the junk-deposit delay: after a refund, the same sender can queue junk again, and each wave can delay later deposits by up to one day. The deposited value is refunded; the cost is gas. Options include a shorter TTL, a per-address queue limit, or accepting the delay on testnet and documenting it.
- Swap in the Rust/Stylus verifier once Stylus activations reopen (already in "Next").
- *Exit criteria:* exit-bond decision executed or recorded; junk-deposit decision recorded and documented in `docs/pq-pool-v2-contracts.md`; pool v2 tests, Slither, Aderyn and Medusa still pass.

**PM-2. Smooth private transfers of existing assets on an L2 testnet.** Target: after PM-1.
- Private send and receive of ETH and USDC on the L2 testnet, submitted through the relayer so users need no gas wallet.
- Encrypted memos and note discovery that work without the user scanning by hand; note format v3 (hybrid X-Wing) delivery for every recipient that supports it.
- Pool v2 custodies one asset per deployment. Native ETH is `address(0)`. Testnet USDC and SHADR are separate pools, each with its own `unit` and caps. The live Robinhood pool is still the ETH deployment; a token pool is a new deploy. The app and relayer are not wired to those pools yet.
- ERC-5564 stealth-address withdrawals, with stealth meta-addresses registered under ERC-6538, so ETH and USDC can move into and out of the pool without linking the on-chain withdrawal address to a known wallet. This sits alongside the ERC-20 support above. It does not replace the shielded note.
- *Exit criteria:* a testnet user can shield, privately send and withdraw ETH and USDC from the app end to end, paying the relayer fee from the note; receive works from a shielded address alone; no manual scanning step; a withdrawal can land on an ERC-5564 stealth address resolved through ERC-6538.

**PM-3. SHADR inside the pool, shielded by default.** Target: after PM-2.
- SHADR becomes a native asset of the shielded pool on testnet. A user shields SHADR once; after that, every SHADR send is a private transfer between notes.
- Private send and receive for SHADR, with encrypted memos so the recipient learns the amount and a note to claim it.
- Pool accounting keeps each asset separate, so SHADR notes cannot be spent as another asset or withdrawn for more than was shielded.
- The $SHADR contracts that need public balances (WorkBond, CoverLedger, FeeRouter) keep working with public SHADR. Users can unshield when they need it.
- *Exit criteria:* SHADR shield, private send, private receive and unshield work end to end on testnet; invariant tests show SHADR value is conserved per asset; double-spend is rejected.

**PM-4. Wallet UX and anonymity set.** Target: after PM-3, can start alongside it.
- A wallet flow as easy as a normal wallet: one shielded address to share, a balance that updates by itself, send by address, and fees paid through the relayer, with no separate gas wallet.
- Relayer fees payable in SHADR, so a user holding only shielded SHADR can still send.
- Grow the shielded set on testnet and measure it (number of shielded notes, deposits and transfers over time). Larger sets give stronger privacy; the measurement is published as a testnet figure, not a promise.
- Any incentive for shielding is a design question for later and would need legal review. Nothing here describes rewards.
- *Exit criteria:* a first-time tester can receive and send shielded SHADR without help; wallet scan time measured on a phone-class device; testnet anonymity-set figures published.

**PM-5. User-controlled disclosure.** Target: alongside PM-3 and PM-4.
- Viewing keys and scoped disclosure bundles (already described in the compliance docs): a user can choose to show an auditor or counterparty a time range, an asset or specific notes, without giving up the ability to keep the rest private.
- Optional association set / proof of innocence: a user can prove a note came from deposits in a chosen set, without revealing which one. Off by default.
- Legal review of the design before any mainnet plan.
- *Exit criteria:* scoped disclosure works on testnet for SHADR notes; the association-set design is written down and, if built, tested on testnet; legal review done.

**PM-6. Post-quantum readiness, independent audit, guarded rollout.** Target: after PM-3 to PM-5.
- Carry pool v2's post-quantum design over to SHADR transfers: hash-only commitments, note format v3 hybrid X-Wing delivery, STARK batch proofs, and governance through the PQ guard and timelock.
- A paid independent audit of the SHADR shielded path, pool v2 and the wallet, before any mainnet funds. Tool reviews and AI reviews are not this audit.
- A guarded beta with caps, only after the audit and only after the existing Guarded beta conditions are met. Not promised.
- *Exit criteria:* PQ properties of pool v2 hold for SHADR notes and are documented; audit report received and findings fixed or accepted in writing; guarded beta only if all earlier exits are met.

## 16. Attribution

The SLH-DSA verifier (`contracts/evm/src/pq/SlhDsaVerifier.sol`) is adapted from Mortise (<https://github.com/mortiseagentvault/mortise>), MIT License, Copyright (c) 2026 Mortise. The notice is kept in the source file. It was re-tested against NIST ACVP vectors and independent signatures. The repository's original code is MIT licensed; `circomlib` and `snarkjs` are GPL-3.0.

## 17. References

Repository documents (development branches): `docs/note-format-v2.md`, `docs/note-format-v3.md`, `docs/shader-pq-guard.md`, `docs/pq-pool-v2-circuit.md`, `docs/pq-pool-v2-contracts.md`, `docs/pq-pool-v2-m1-stylus.md`, `docs/pq-ws4-ws5.md`, `docs/shadr-contracts.md`, `docs/ceremony.md`, `relayer/README.md`.

Standards and external projects:
- NIST FIPS 203, Module-Lattice-Based Key-Encapsulation Mechanism Standard (ML-KEM).
- NIST FIPS 205, Stateless Hash-Based Digital Signature Standard (SLH-DSA).
- X-Wing: general-purpose hybrid post-quantum KEM (draft-connolly-cfrg-xwing-kem).
- EIP-712, typed structured data hashing and signing; EIP-5267, retrieval of EIP-712 domain.
- Plonky3, <https://github.com/Plonky3/Plonky3>.
- Mortise, <https://github.com/mortiseagentvault/mortise> (MIT).

## Changelog

| Version | Date | Changes |
| --- | --- | --- |
| v1 (draft) | 16 December 2026 | First whitepaper: post-quantum plan and testnet status, pool v2, PQ guard, relayer, dark pool and allowances, $SHADR testnet contracts. |
