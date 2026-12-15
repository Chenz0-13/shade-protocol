# Shader PQ Guard (testnet prototype, unaudited)

Post-quantum hardening for Shader, inspired by Mortise (MIT) but cut down to what Shader needs.

## What is in this branch

| Piece | File | What it does |
|---|---|---|
| SLH-DSA-SHA2-128s verifier | `contracts/evm/src/pq/SlhDsaVerifier.sol` | FIPS 205 stateless hash-based signature check. Adapted from Mortise (MIT, notice kept). Re-tested here against NIST ACVP vectors pulled directly from usnistgov/ACVP-Server and against independent noble-post-quantum signatures. |
| PQ governance root | `contracts/evm/src/pq/ShaderPQGuard.sol` | Meant to hold ShadrTimelock's proposer role. Every queue/cancel/renounce needs ECDSA **and** SLH-DSA over one EIP-712 digest (domain: name, version, chain, guard; message: timelock, data, nonce, deadline). Only target: the timelock. Keys/verifier change only through the 14-day timelock, need proof of possession, and a PQ key is never reinstalled. |
| PQ status view | `contracts/evm/src/pq/ShaderPQStatus.sol` | `isGovernancePQLocked()` and `report()`: anyone can check the posture. Proof system and operator signatures honestly report `false` today. |
| Hybrid note encryption | `src/core/crypto/noteV3.ts`, `src/core/crypto/pqKeys.ts` | Note format v3 (see [note-format-v3.md](note-format-v3.md)): X-Wing (ML-KEM-768 + X25519) -> HKDF-SHA-256 -> AES-256-GCM with version and scheme bytes and a detection tag. The PQ viewing key comes from the ZK spending key (or a random seed), never from a curve secret. `pqEncryption.ts` keeps the undelivered 0x02 prototype. |
| Fixture tools | `tools/pq/` | `acvp_fixtures.py` (NIST vectors), `gen_guard_fixtures.mjs` (noble signatures, public test seeds only). |

## EIP-712 signing (hardware wallets)

Both keys sign one EIP-712 digest, so the ECDSA half can come from `eth_signTypedData_v4` on a hardware wallet,
which shows the target, call data, nonce and deadline instead of an opaque hash.

- Domain: `EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)` with name
  `ShaderPQGuard`, version `2`, the chain id and the guard address. `eip712Domain()` (EIP-5267) returns it.
- Action: `PQGuardAction(address target,bytes data,uint256 nonce,uint256 deadline)`; target is always the timelock.
- Key proof (SLH-DSA only): `PQGuardKeyProof(address ecdsaKey,bytes pqPublicKey,address verifier)`.
- The SLH-DSA key signs the same 32-byte digest with context `shader/pq-guard/action/v1` (or `.../key-proof/v1`).
- Client helper: `src/core/pq/guardTypedData.ts`. Tests check the Solidity digest against viem's `hashTypedData`
  and accept a signature made with viem `signTypedData` unchanged.
- The first testnet demo guard (0x8f7e…7F76) predates this change and uses the v1 (non-typed) digest. The EIP-712 guard
  is deployed separately (see below). Original note: redeploy before
  handing it the live timelock.

## Measured gas (forge, execution only)

- SLH-DSA-SHA2-128s verify: ~1,000,000 gas; signature 7,856 bytes.
- `ShaderPQGuard.execute` including `ShadrTimelock.queue`: ~1,219,000 gas (testnet receipt: 1266118).
- Groth16 verifyProof (current pool): 227,978 gas.

## Robinhood Chain testnet (46630) demo

Deployed with the testnet deployer. The demo timelock is separate from the live SHADR ShadrTimelock (0x66b1B1A92b474AA5c02cea4728ADD1675c439a01), whose proposer is unchanged.

| Contract | Address |
|---|---|
| SlhDsaVerifier | 0x8aAa7f7600daA38fD586fE9e3eed6b7bE0612b53 |
| DemoShadrTimelock (proposer = guard) | 0xBaF2aB7Bc7a6550BB761aA8b2c80DF2A717b29d6 |
| ShaderPQGuard | 0x8f7eC619F3a90Afd02945f30DA4CBF2D620a7F76 |
| ShaderPQStatus | 0x88e875504acC0d50b1E74767BA9BbCe6e5971715 |

Hybrid-signed (ECDSA + SLH-DSA) queue transaction: 0xebb86699185006d4768b9abbde34b3c60330941f3dd46373e9e24ef61cd82b54. `ShaderPQStatus.isGovernancePQLocked()` returns true for the demo.

## Robinhood Chain testnet (46630): EIP-712 guard in front of the live timelock

Deployed 2026-12-15 with `tools/pq/deploy-guard-eip712.mjs` (dry-run first on an anvil fork, where the 14-day
hand-off was also executed and `isGovernancePQLocked()` returned true). The SLH-DSA verifier from the demo is reused.

| Contract / action | Address or tx | Gas |
| --- | --- | --- |
| ShaderPQGuard (EIP-712, version "2") | 0x592a2a2f2C868eccf7A3641E30A018Ee3e130348 (tx 0x8e442954f8ddbd5ef77f3f3f92b066d308095260d3913c370044f5cb279272e9) | 2,221,018 |
| ShaderPQStatus (live timelock + new guard) | 0xb1521c3729626015FeCCEd11bf437a0BBcAA665f (tx 0xe98ff4c15654768202c46c0828035efded14a1221519a312ee873f1ec5a14538) | 380,329 |
| Wallet-style `signTypedData` + SLH-DSA probe through the guard (nonce 0, harmless `eta(0)` read) | 0x07bee03359a544fd6f8249d605e6f8193d07b9e9e5f22da5ac6ff29b3fdb452c | 1,180,239 |
| `ShadrTimelock.queue(setProposer(guard))` on 0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 | 0x5a3785b8c8896662df31c07fc3bacc2ebbe044966ebea477eee84f0fdeec4790 | 51,311 |

Hand-off: operation id 0xfe78a879341dc546a251ccd4a6818d98dde0576d915335108df80cbd7d666096, salt
`keccak256("shader-pq-guard-handoff-1")`. Executable by anyone from 2026-12-29 07:51:55 UTC until 2027-01-12 07:51:55
UTC (grace period); after that it goes stale and must be queued again. Until then the deployer EOA stays proposer
and can still cancel. To finish it:

```
cast send 0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 "execute(address,bytes,bytes32)" \
  0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 \
  0x1fb4a228000000000000000000000000592a2a2f2c868eccf7a3641e30a018ee3e130348 \
  0xda95bfff12d5c399d2cd312b1830d2243bf61587c0d9122fe1f07143818620ee --rpc-url https://rpc.testnet.chain.robinhood.com ...
```

Then `ShaderPQStatus(0xb152…665f).isGovernancePQLocked()` should read true. Today it reads false
(`guardIsProposer=false`, `verifierApproved=true`).

## WorkBond operator evidence (hybrid signatures and on-chain faults)

Quantum risk: a forged ECDSA relay promise or attestor verdict could slash an honest operator. Two paths now avoid
that, both in `contracts/evm/src/shadr/WorkBond.sol`:

- **On-chain relay commitments (no signature).** A relayer calls `commitRelay(pool, nullifier, maxFee, deadline)`.
  If the deadline passes and the pool shows the nullifier unspent, anyone can call
  `challengeRelayCommitment(relayer, pool, nullifier)`. The evidence is contract state, so nothing can be forged.
  It shares the fault id with the signed path, so one nullifier is slashed at most once.
- **Hybrid attestor statements.** An operator registers one SLH-DSA key with `registerPqKey(pk, proof)`. The proof is
  an SLH-DSA signature over the EIP-712 `OperatorPqKey(operator, pqPublicKey, verifier)` digest, with context
  `shader/workbond/key-proof/v1`. Equivocation is then proven with `challengeAttestorHybrid`. Each verdict needs the
  ECDSA signature and an SLH-DSA signature over the same EIP-712 digest (context `shader/workbond/attest/v1`).
- Once an operator has a PQ key, ECDSA-only evidence against it is refused (`PqKeyRequired`). A relayer with a PQ
  key can only be slashed through on-chain commitments.
- The verifier is set by governance (`setPqVerifier`) and recorded per operator at registration, so a later change
  cannot make a registered operator slashable or unslashable.
- One key per operator, never reused, no rotation. A rotation authorised by the ECDSA account alone would let a
  quantum attacker swap the key; a hybrid-authorised rotation is future work.

Gas (forge): `registerPqKey` ~1.27M, a successful `challengeAttestorHybrid` ~2.5M (two SLH-DSA verifies),
`commitRelay` ~54k, `challengeRelayCommitment` ~154k when it slashes. The PQ cost sits on registration and the
challenge path only.

Limits, stated plainly:
- The bond itself is still controlled by the operator's ECDSA account: `requestUnbond` and `withdraw` use
  `msg.sender`. Someone who breaks that key can unbond and, after 14 days, withdraw. PQ-safe custody of bonds needs
  a PQ-authorised withdraw path or smart accounts.
- Legacy operators without a PQ key keep the ECDSA paths unchanged.
- The WorkBond on Robinhood testnet (0x622C…b133) is immutable and predates this change. It needs a redeploy (with
  the SHADR suite) to get these paths. `ShaderPQStatus.operatorSignaturesPQ` stays `false`.
- Tests: `contracts/evm/test/shadr/WorkBondPq.t.sol` (14). Fixtures come from `tools/pq/gen_workbond_fixtures.mjs`
  (noble SLH-DSA, public test seeds, digests cross-checked with viem).

## Decision: no quantum canary (decision 7, cut)

We are not building a "quantum canary", that is a switch that pauses pools when someone reports a quantum computer.
- Shader pools have no pause hook (ShadePool has no admin). A canary would need new pause powers in every pool.
- Whoever can fire it (an oracle, a reporter set, a multisig) could freeze funds, grief users or force a rushed
  migration. That is a classical attack surface that exists today, added to cover a threat the 14-day timelock and
  per-pool caps already bound.
- Response plan instead: governance (PQ-guarded timelock) moves verifiers or pools through the normal 14-day path.
  Users can always withdraw.
- If this is ever revisited, the only acceptable shape is trigger = timelock only, effect = stop new deposits only,
  never block withdrawals. Recorded so it is not rebuilt by accident.

## Not post-quantum yet

- Groth16 over BN254 (pool proofs): a large quantum computer could forge proofs. Needs a hash-based verifier swap before this changes.
- WorkBond relayer/attestor statements: hybrid and on-chain paths exist in source (see above), but are opt-in per
  operator and not on the deployed testnet WorkBond. Bond custody is still ECDSA.
- Note delivery uses note format v3 for recipients that publish a PQ viewing key (address v2). Recipients with a v1 address still get format 1 (secp256k1 ECDH), so a sender who wants PQ protection must check the recipient's address version or pass `format: 3`.
