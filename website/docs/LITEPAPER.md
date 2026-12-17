# Shader Protocol litepaper

Version 3 (draft) · 15 December 2026

Status: Not audited. Testnet only, unaudited. No token offered. No mainnet.

This note describes the code as it stands and the work that is only planned. It is not an offer, and it does not promise a date. The designed version to read is [litepaper.html](litepaper.html) ([PDF](litepaper.pdf)). The technical [whitepaper](whitepaper.html) goes deeper.

## Changelog

| Version | Date | Changes |
| --- | --- | --- |
| v3 (draft), revision | 16 December 2026 | Ceremony phase labelled as applying only to the Groth16 pools on Solana/NEAR; the EVM pool v2 path is a hash-only STARK and needs no trusted setup. Linked the new whitepaper. |
| v3 (draft) | 15 December 2026 | Added the post-quantum plan and status (note format v3, ShaderPQGuard, pool v2), testnet contract addresses, the permanent relayer, the $SHADR testnet contracts, and the dark-pool custody fix and agent allowance v2. Updated chain deployment status. Corrected the dark-pool custody statement and the "no token contract" statement. |
| v2 (draft) | November 2026 | Notes v2 commitments, teleport design, applications, multi-chain adapters, disclosure, ceremony, security tooling. |

## What the code does now

Shader Protocol is a shielded pool. The current pools use Groth16 proofs.

A transfer spends one input note and creates two output notes plus a fee:

```
value in = value out 1 + value out 2 + fee
```

Commitments are Poseidon hashes. The nullifier is bound to the commitment and the leaf index, so the same note cannot be spent twice. `extDataHash` binds the recipient, the relayer, the fee, the chain, and the pool. The contract recomputes that hash from the values it actually uses, so a proof paid somewhere else does not match. Public inputs are canonical field elements. Pools keep a root history, and a proof has to cite a root that is still in that history.

Note delivery now uses note format v3 by default on testnet when the recipient has a v2 address: hybrid X-Wing encryption (ML-KEM-768 + X25519). Older v1 addresses still get format 1, which uses secp256k1 stealth delivery. A view key can recognize a note and decrypt it. It does not derive the spending key. Regulator keys are secp256k1 as well: an issuer-signed encryption key plus a scope.

The dark pool in this repository is an operator matcher. Orders are sealed to the operator, who opens them to match them, so the operator sees order details. Since the custody fix (December 2026), orders never carry the trader's spending key: each trader proves their own settlement leg, and the operator checks both legs and applies them together. Settlement is not atomic on a real chain yet. It is not a custody design for someone else's funds.

Zero-knowledge KYC proofs are not implemented. The client rejects `generateGroth16KycProof` on purpose. Treat that idea as planned at most.

## Post-quantum protection (testnet)

Agreed plan: hash-only commitments, hybrid ML-KEM note encryption, and a verifier that can be swapped through the timelock, moving to STARKs.

| Piece | Status |
| --- | --- |
| Note format v3 (X-Wing: ML-KEM-768 + X25519) | Live in the testnet client; default for v2 addresses |
| ShaderPQGuard `0x592a2a2f2C868eccf7A3641E30A018Ee3e130348` (ECDSA + SLH-DSA, EIP-712) | Deployed on Robinhood testnet (46630) |
| ShaderPQStatus `0xb1521c3729626015FeCCEd11bf437a0BBcAA665f` | Deployed on Robinhood testnet |
| Timelock hand-off to the guard | Queued; executable from 29 Dec 2026, 07:51 UTC (5:51 PM AEST) until 12 Jan 2027 |
| Pool v2: ShadePoolV2 `0x4467b74051CBbD1B721D6c9031f72f54E0705Ba8`, verifier `0x4d460aFf9fFA66604eDdC47E6D037160fEc12dc9` | Live on Robinhood testnet, Solidity verifier |
| 248-bit Lamport one-time custody signature | Live in pool v2 (about 124-bit post-quantum security) |
| Rust/Stylus pool v2 verifier (about 202k gas per withdrawal at 32 items, local Nitro node) | Planned: swap in through the timelock once Stylus activations reopen |
| Solana and NEAR proofs | Stay on Groth16 for now, labelled as not post-quantum |

Pool v2 uses hash-only commitments and batched Plonky3 STARK proofs, up to 32 items per batch, with about 105 bits of estimated security and per-pool caps set by the timelock. Each deployment custodies one asset, native ETH or one ERC-20 such as testnet USDC or SHADR. Testnet only, unaudited. A 32-item withdrawal batch cost about 491k gas per withdrawal on testnet, down from about 10.5M in the first run. Without recursion, the builder of a batch proof sees the spends in that batch; a user can submit a solo batch of one instead.

The SLH-DSA verifier is adapted from Mortise (MIT licence), with attribution kept.

Not post-quantum yet: the current Groth16 pools, notes sent to v1 addresses, and the operator-signature paths on the deployed testnet WorkBond.

## Relayer

The testnet relayer is at <https://relayer.shaderprotocol.xyz> through a Cloudflare named tunnel. It keeps its job log and note index in Neon Postgres. It accepts Robinhood Chain testnet (46630) and Elysium testnet (99801).

## Chains

Naming a chain here is an engineering target. Shader Protocol has no partnership with any of them.

| Chain | Status (15 Dec 2026) |
| --- | --- |
| Solana devnet | Groth16 pool deployed |
| Robinhood Chain testnet (46630) | Groth16 pool deployed; also pool v2, PQ guard and $SHADR testnet contracts |
| Kinetiq Elysium testnet (99801) | Groth16 pool deployed |
| NEAR testnet | Pool deployed (Groth16, not post-quantum) |
| HyperEVM testnet (998) | Not deployed; pool v2 and guard planned |
| Base Sepolia (84532) | Not deployed; pool v2 and guard planned |
| Canton | 2-of-N attestation, not a proof verifier |

Note v3 works on every chain. The guard and pool v2 are EVM contracts.

## Agents and allowances

Agent allowance v2 binds a spend to a payee and resource (`payeeHash`) and keeps the remainder as a change note. There is no on-chain allowance verifier yet. Agentic DeFi is a design only: nothing is built.

## In development or planned

- HyperEVM testnet and Base Sepolia pools
- Private cross-chain teleport, where two transports must agree, with per-epoch caps
- Disclosure receipts
- Private payroll
- Atomic on-chain dark-pool settlement
- An on-chain allowance verifier
- A multi-party trusted setup ceremony, only for the Groth16 pools on Solana/NEAR

## Security

The Groth16 keys are a single-party development setup. Anyone who kept the intermediate parameters can forge proofs. Do not protect real value with them. Pool v2 STARKs need no trusted setup.

Not audited. Testnet only. There is no mainnet deployment.

Planned path, with no dates: a multi-party ceremony (only for the Groth16 pools on Solana/NEAR; EVM pool v2 is a hash-only STARK and needs no trusted setup), then an independent audit, then a guarded beta with caps. A later step starts when the previous one is actually finished, not because a calendar says so.

Report a vulnerability in private: <https://github.com/Chenz0-13/shade-protocol/security/advisories/new>

Do not open a public issue for an unfixed security bug. The repository is still <https://github.com/Chenz0-13/shade-protocol> until it is renamed.

## Token

The $SHADR "Proof of Cover" contracts are deployed on Robinhood Chain testnet (46630) only, holding valueless test tokens:

| Contract | Address |
| --- | --- |
| ShadrToken | `0xd84eEE652dEE82e9BCE19bBAA18BAE5DA3C0fa9E` |
| ShadrTimelock | `0x66b1B1A92b474AA5c02cea4728ADD1675c439a01` |
| CoverLedger | `0x07B9a8db6f8cD9EE97b27d33F3Cf648f722F8674` |
| FeeRouter | `0x5262A9E096F206928ffd06BA988096b847b9A9Ca` |
| WorkBond | `0x622CB1860d8e9D1E7F90D5Bc550e5BC2cca9b133` |
| CoverNoteMinter | `0xef25fC3bfFb73a3f4BaC0a4e41321a06F26a4AE9` |

No token is offered and there is no token sale. Any launch would follow legal review.

## Roadmap

No dates are promised, except the queued timelock hand-off, which is on-chain.

1. **Now.** Testnet pools, app and relayer; post-quantum work live on Robinhood testnet.
2. **Next.** Guard hand-off (from 29 Dec 2026), Stylus verifier swap when activations reopen (planned), pool v2 and guard on HyperEVM and Base testnets (planned), atomic dark-pool settlement and on-chain allowance verifier (not built).
3. **Ceremony (Groth16 pools on Solana/NEAR only).** Multi-party trusted setup for the Groth16 pools that stay on Solana and NEAR. Not started. The EVM pool v2 path is a hash-only STARK and needs no trusted setup.
4. **Independent audit.** Not started. The code is not audited today.
5. **Guarded beta with caps.** Only after the audit (and, for the Groth16 pools on Solana/NEAR, the ceremony).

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

## More

HTML notes live under `docs/`. Source: <https://github.com/Chenz0-13/shade-protocol>
