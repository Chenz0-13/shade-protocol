<p align="center">
  <img src="assets/shader-logo.png" alt="Shader Protocol" width="112" />
</p>

<h1 align="center">Shader Protocol</h1>

<p align="center"><strong>Financial privacy with user-controlled disclosure.</strong></p>

<p align="center">
  Post-quantum shielded pools, hash-only Plonky3 STARK proofs, and hybrid X-Wing note delivery.<br />
  Built for Ethereum and Robinhood Chain Testnet.
</p>

<p align="center">
  <a href="https://shaderprotocol.xyz">Website</a> ·
  <a href="website/docs/WHITEPAPER.md">Whitepaper</a> ·
  <a href="website/docs/LITEPAPER.md">Litepaper</a> ·
  <a href="https://x.com/ShaderProtocol">X (@ShaderProtocol)</a>
</p>
<p align="center">
  <a href="docs/architecture-tiers.md">Architecture</a> ·
  <a href="docs/threat-model-scorecard.md">Threat Model</a> ·
  <a href="contracts/evm/src/pq/pool/ShadePoolV2.sol">Contracts</a> ·
  <a href="SECURITY.md">Security</a>
</p>

The product name is Shader Protocol. Repository paths, the npm package `shade-protocol`, contract names such as `ShadePool`, and the `ShadeClient` SDK class are unchanged.

> **Testnet only, unaudited.** Shader Protocol is experimental software for devnet and testnet only. It has not been audited. The Groth16 proving keys are a single-party development setup. No token is offered and there is no token sale. Do not point this software at mainnet.

What a reviewer should read first is [docs/architecture-tiers.md](docs/architecture-tiers.md). Tier 1 is the post-quantum shielded core (`ShadePoolV2`, the Plonky3 verifier, note format v3, `ShaderPQGuard`). Tier 2 is experimental off-chain code (dark pool, payroll, agent allowances) and is not part of that audit. Tier 3 is the legacy Groth16 pools, also listed in [LEGACY.md](LEGACY.md). The public scorecard is [docs/threat-model-scorecard.md](docs/threat-model-scorecard.md).

## Experimental R&D: Shielded Crypto Options (`BTC`, `ETH`, `SOL`, `AVAX`)

Testnet only, unaudited. This track studies financial privacy for fully collateralized, cash-settled European capped call and put spreads on `BTC`, `ETH`, `SOL`, and `AVAX`. Planned settlement is shielded `USDC` in `ShadePoolV2`, with user-controlled disclosure through viewing keys. The work lives under `experimental/options/` and [docs/experimental/shielded-options-spec.md](docs/experimental/shielded-options-spec.md). It is not part of the Core `ShadePoolV2` audit scope. No token is offered and there is no token sale.

Job 1 (spec), Job 2 (`OptionMarketRegistry`), and Job 3 (`ShadeOptionsVault`) are in this tree. Later jobs cover the shielded options pool and ZK circuit, relayer batching, and the dApp options console.

<p align="center"><img src="assets/shader-demo-infographic.png" alt="Shader Protocol end-to-end shielded transfer demo" width="100%" /></p>

TypeScript SDK and Circom circuit for a shielded-note pool: Poseidon
commitments, nullifiers, hybrid post-quantum note delivery (note format v3),
Groth16 transfers, an operator dark pool, and a signed compliance layer.
Post-quantum work on Robinhood Chain testnet adds the ShaderPQGuard
governance guard and pool v2, a hash-only pool with batched Plonky3 STARK
proofs (Rust crates under `provers/`).

## Papers and docs

- Litepaper v3 (draft, 15 December 2026): [HTML](website/docs/litepaper.html) · [PDF](website/docs/litepaper.pdf) · [Markdown](website/docs/LITEPAPER.md)
- Whitepaper v1 (draft, 16 December 2026): [HTML](website/docs/whitepaper.html) · [PDF](website/docs/whitepaper.pdf) · [Markdown](website/docs/WHITEPAPER.md)
- Technical docs index: [website/docs/index.html](website/docs/index.html)
- Design notes: [docs/](docs/)
- Architecture tiers: [docs/architecture-tiers.md](docs/architecture-tiers.md)
- Shielded Crypto Options spec (Experimental R&D): [docs/experimental/shielded-options-spec.md](docs/experimental/shielded-options-spec.md)
- Threat-model scorecard: [docs/threat-model-scorecard.md](docs/threat-model-scorecard.md)
- PQ governance hand-off (29 Dec 2026): [docs/pq-governance-handoff.md](docs/pq-governance-handoff.md)
- Reproducible builds: [docs/reproducible-builds.md](docs/reproducible-builds.md)

## Testnet status (December 2026)

| Item | Status |
| --- | --- |
| Groth16 pools | Deployed on Solana devnet, Robinhood Chain testnet (46630), Elysium testnet (99801) and NEAR testnet |
| Relayer | <https://relayer.shaderprotocol.xyz> (Cloudflare named tunnel); Neon Postgres job log and note index; accepting 46630 and 99801 |
| Note format v3 | Hybrid X-Wing (ML-KEM-768 + X25519) note delivery; default on testnet for recipients with a v2 address |
| ShaderPQGuard | `0x592a2a2f2C868eccf7A3641E30A018Ee3e130348` on 46630; timelock hand-off queued, executable from 29 Dec 2026 |
| Pool v2 | ShadePoolV2 `0x4467b74051CBbD1B721D6c9031f72f54E0705Ba8` on 46630 is the native-ETH deployment. ERC-20 assets (testnet USDC, SHADR) are further pools, one token each. 32-item batches at about 491k gas per withdrawal. Testnet only, unaudited. |
| $SHADR testnet contracts | Deployed on 46630 (see table below). No token offered, no sale |

The post-quantum contracts, circuits and docs are on `main` (merged in
pull request #38). Testnet only, unaudited.

## Layout

```text
src/core/crypto       commitments, nullifiers, ECDH stealth, AES-GCM, regulator keys
src/core/merkle       fixed-depth Poseidon tree
src/core/proof        Groth16 witness builder, prove, verify
src/core/pool         operator dark pool
src/core/compliance   credential store, issuer signatures, sanctions hook
src/core/chain        Solana, NEAR, and Robinhood devnet adapters; Canton attestation only
src/sdk               ShadeClient
src/app               testnet app config, note vault, and flow builders
app/                  browser app source, built to website/app
circuits/             shielded transfer circuit
tests/                unit and adversarial tests
```

## Testnet app

`app/` is the Shader testnet app: shield, private send, and withdraw. It is static and is published with the website. `npm run dev:app` serves it locally. `npm run build:app` writes `website/app/`. The Pages workflow also runs the dev-only circuit setup and copies the wasm and zkey into that build. Those keys are not a ceremony. A pool accepts a browser proof only when it was deployed from the same setup.

The Shader Agent widget ships as `website/shader-agent-widget.js` on the marketing site and the dApp. It can be turned off with `VITE_SHADER_AGENT_ENABLED=false` or `?agent=off`. Live answers use the Cloudflare Worker in `workers/shader-agent/`. Without that proxy, the widget stays in local guide mode.

## Cryptography

Notes are hash commitments:

```text
ownerPub   = Poseidon(3, spendingKey)
commitment = Poseidon(1, value, blinding, rho, ownerPub, assetId)
nullifier  = Poseidon(2, spendingKey, rho)
```

`rho` is a fresh field element, so a spending key has a distinct nullifier
for every note. The blinding factor hides the value. The Merkle tree is a
depth-8 Poseidon tree, the same depth the circuit checks. A forged sibling
does not verify.

Incoming notes are encrypted with AES-256-GCM. The key is
`HKDF-SHA256(ECDH shared secret)`, not the raw spending key. The published
address is a dual-key stealth point `spendPub + H(ECDH(ephemeral, viewPub))·G`.
The view key recognizes that point and decrypts the payload. It cannot derive
the ZK spending key. The one-time curve scalar also requires the curve spend
key; that curve key is separate from the ZK spending key because Poseidon is
not homomorphic.

A regulator capability is an issuer-signed secp256k1 encryption key plus a
scope. Notes sealed to it use a scope-bound AES-GCM associated data. A
capability that cannot see amounts is given a redacted plaintext. An expired
or re-scoped capability fails verification or authentication.

The circuit enforces Merkle membership, the commitment and nullifier
derivations above, 64-bit range checks, asset equality, and
`valueIn = valueOut1 + valueOut2 + fee`.

## Dark pool

`DarkPool` is an operator matcher. Orders are sealed to the operator view
key. The operator opens them, checks the escrow note, and produces two
shielded-transfer proofs (payment plus change for each side). Buys match
only sells, price ranges must overlap, and each order is used once.
Nullifiers are marked spent only after both proofs verify. Settlement
inserts the output notes.

Since the custody fix (December 2026), orders never carry the trader's
spending key. Each trader checks and proves their own settlement leg, and the
operator checks both legs' proofs and output openings and applies both legs
together. A match whose other side never answers can be cancelled.

Remaining limits: the operator still sees order details (price, size,
counterparties); settlement is not atomic on a real chain, because both legs
need one pair-settlement verifier call that is not built; and anyone who
learns an escrow opening can reserve the order until the match is cancelled,
but cannot spend it. Do not use this class as custody for anyone else's
funds. See `docs/pq-ws4-ws5.md` on the development branch.

Agent allowance v2 binds each spend to a payee and resource (`payeeHash`) and
keeps the remainder as a change note. No on-chain allowance verifier exists
yet. Agentic DeFi is a design only.

Execution price is the low end of the overlapping range. A sell escrows its
base amount. A buy escrows `amount * maxPrice` of the quote asset.

## Compliance

Credentials are stored behind a `CredentialStore` and hashed with Poseidon
over every field. The issuer signs that hash with Ed25519. Verification
loads the stored credential, checks the signature, and applies policy to the
stored record. A presenter who claims a higher KYC level than the store is
rejected. `SanctionsScreen` is called with the wallet address before success.
`DevnetPermissiveScreen` does not screen anyone.

`generateGroth16KycProof()` throws `NotImplementedError`. There is no fake
Groth16 KYC proof.

## Chains

Every adapter defaults to a devnet or testnet. Mainnet is refused by chain id or genesis hash, not by the URL string. The deploy scripts refuse mainnet, read keys from the
environment, and do not broadcast unless `SHADE_BROADCAST=1`.

| Chain | What is implemented | How it was tested | Live deploy |
| --- | --- | --- | --- |
| Robinhood Chain testnet (chain id 46630, Arbitrum Orbit) | `contracts/evm` ShadePool: depth-20 Poseidon frontier, nullifier map, Groth16, and an `extDataHash` that binds recipient, relayer, withdraw amount, relayer fee, pool address, and `block.chainid`. TS adapter in `src/core/chain/robinhood.ts`. | `forge test` deposits, pays the recipient and relayer separately, rejects a second spend, rejects the same proof on another pool, and rejects the same proof paid to a different recipient. | Groth16 pool deployed at `0xd752b0950DD4ad662CFb451Dea2d07b53B047559`, plus pool v2, the PQ guard and the $SHADR contracts. `node scripts/deploy-robinhood.mjs` reads `ROBINHOOD_PRIVATE_KEY` from the environment and refuses any chain id other than 46630 or anvil. |
| Kinetiq Elysium testnet (chain id 99801, Arbitrum Orbit settling to HyperEVM testnet) | The same ShadePool bytecode. Gas token is HYPE (18 decimals). The viem chain is `defineChain` in `src/core/chain/elysium.ts`. viem's `elysiumTestnet` export is chain id 1338 and is not used. | The EVM pool tests cover the bytecode. The adapter test checks chain id 99801. | Groth16 pool deployed at `0xd752b0950DD4ad662CFb451Dea2d07b53B047559`. `node scripts/deploy-elysium.mjs` accepts only chain id 99801 and reads `ELYSIUM_PRIVATE_KEY` from the environment. Mainnet is pre-launch and is not configured. RPC `https://testnet-rpc.elysium.kinetiq.xyz`, explorer `https://elysium.kinetiq.xyz/testnet-explorer`, faucet `https://elysium.kinetiq.xyz/testnet-faucet`, Blockscout verify API `https://elysium.kinetiq.xyz/api`. |
| HyperEVM testnet (chain id 998) | The same ShadePool bytecode. | The EVM pool tests cover the bytecode. The deploy script accepts only chain id 998. | Not deployed. `node scripts/deploy-hyperevm.mjs` reads `HYPEREVM_PRIVATE_KEY`. RPC `https://rpc.hyperliquid-testnet.xyz/evm`. |
| Base Sepolia (chain id 84532) | The same ShadePool bytecode. | The EVM pool tests cover the bytecode. The deploy script accepts only chain id 84532. | Not deployed. `node scripts/deploy-base.mjs` reads `BASE_PRIVATE_KEY`. RPC `https://sepolia.base.org`. |
| NEAR testnet | `contracts/near` (near-sdk 5.11): depth-20 frontier, canonical nullifier and root keys, Groth16, the same `extDataHash`, and a payout callback. A failed transfer records a refundable claim and leaves the nullifier spent. The verification key is set in `#[init]` and a later set fails. Minimum deposit is set at init. | `cargo test` rejects `n+r`, `+n`, and `-(r-n)` for nullifiers and roots, rejects a second key write and a non-owner write, rejects a real proof paid to a different account, and records a claim when the payout promise fails. | Pool deployed at `shader-deployer-blie3d.testnet` (Groth16, not post-quantum). `scripts/deploy-near.sh` reads the RPC `status.chain_id` and refuses `mainnet`. |
| Solana devnet | `programs/shade-solana` is a pool: depth-20 Poseidon frontier and root history, nullifier PDAs created with allocate, assign, and transfer, a SOL vault, and an `extDataHash` check over the recipient, fee payer, and pool. | LiteSVM: deposit, real proof, withdraw that pays the recipient and the relayer separately, prefunded nullifier PDA, reused nullifier, unknown root, minimum deposit, and the same proof with a different recipient. | Groth16 pool deployed (program `4VnXvKR2pwUio27hG8Q2VHxFj6gFENG6qa4AdqtvobSj`). `scripts/deploy-solana.sh` needs `SOLANA_KEYPAIR` with devnet SOL and refuses the mainnet genesis hash. |
| Canton | Not a verifier. `contracts/canton` records a result only when two named attestors authorize it, with a contract key on `(sourceChain, nullifier)`. There is no proof field. The trust assumption is the attestors, who are expected to report a Groth16 result already accepted by the Robinhood pool. The TS adapter still throws. | `dpm test` in `contracts/canton` (Daml SDK 3.6.4). See `docs/canton-attestation.md`. | No. DevNet needs a Super Validator sponsor and an IP allowlist. This environment has no participant. |

`ROBINHOOD_API_KEY` is gone. Robinhood configuration is `ROBINHOOD_RPC_URL` (default `https://rpc.testnet.chain.robinhood.com`) and `ROBINHOOD_CHAIN_ID` (default `46630`). Chain id `4663` is mainnet and is rejected.

Base Sepolia, HyperEVM testnet, and Elysium testnet reject runtime bytecode of 24576 bytes or more (EIP-170) and initcode of 49152 bytes or more (EIP-3860). Robinhood Chain testnet's own cap is 98304 bytes, so the EIP-170 cap is the one that binds. `PoseidonT3` and `PoseidonT7` store the circomlib matrix and round constants once and hash in a loop. The hash is still circomlib Poseidon. NEAR testnet rejects a transaction of about 1.5 MiB. The NEAR wasm ships Poseidon parameters only for 2, 3, 4, and 6 inputs (Merkle nodes, output rhos, nullifiers, and commitments / `extDataHash`).

## Post-quantum work (development branches)

The plan: hash-only commitments, hybrid ML-KEM note encryption, and a verifier
that can be swapped through the timelock, moving to STARKs.

- **Note format v3.** X-Wing (ML-KEM-768 + X25519), HKDF-SHA-256, AES-256-GCM, with a detection tag instead of a curve stealth point. Older v1 addresses still get format 1.
- **ShaderPQGuard.** Requires an ECDSA and an SLH-DSA-SHA2-128s signature over one EIP-712 digest. The SLH-DSA verifier is adapted from Mortise (MIT), with attribution kept. Status view: `0xb1521c3729626015FeCCEd11bf437a0BBcAA665f`.
- **Pool v2.** Hash-only Poseidon2 commitments over KoalaBear, batched Plonky3 STARK (blowup 128, 22 queries, 28-bit grinding, about 105 bits estimated security), batch cap 32, per-pool caps, timelock-only verifier slot, solo-batch escape hatch. 248-bit Lamport one-time signatures (about 124-bit post-quantum). A queue slot costs an ETH deposit bond (kept if the deposit expires unopened). One `requestExit` is live at a time, and an unfulfilled solo window is followed by a 12-hour cooldown. `submitBatch` is not inside that cooldown. See `docs/pq-pool-v2-contracts.md`.
- **Stylus verifier (planned).** About 202k gas per withdrawal at 32 items on a local Nitro node, against about 492k for Solidity. To be swapped in through the timelock once Stylus activations reopen.
- **Ceremony.** A multi-party trusted-setup ceremony applies only to the Groth16 pools on Solana/NEAR. EVM pool v2 is a hash-only STARK and needs no trusted setup.
- Solana and NEAR stay on Groth16 for now, labelled as not post-quantum.

## $SHADR testnet contracts (Robinhood Chain testnet, 46630)

| Contract | Address |
| --- | --- |
| ShadrToken | `0xd84eEE652dEE82e9BCE19bBAA18BAE5DA3C0fa9E` |
| ShadrTimelock | `0x66b1B1A92b474AA5c02cea4728ADD1675c439a01` |
| CoverLedger | `0x07B9a8db6f8cD9EE97b27d33F3Cf648f722F8674` |
| FeeRouter | `0x5262A9E096F206928ffd06BA988096b847b9A9Ca` |
| WorkBond | `0x622CB1860d8e9D1E7F90D5Bc550e5BC2cca9b133` |
| CoverNoteMinter | `0xef25fC3bfFb73a3f4BaC0a4e41321a06F26a4AE9` |

Testnet only. No token is offered and there is no token sale.

## Develop

```bash
npm install
npm run build
npm run lint
npm run circuit:setup   # compiles the circuit and runs a dev-only setup
npm test
npm run audit
```

`npm run circuit:setup` needs the `circom` 2.2.x binary on `PATH`. It also
writes `contracts/evm/src/Verifier.sol`. The setup is single-party. Re-run it
with `--force` after changing the circuit. Artifacts under `circuits/build/`
are not committed.

```bash
cd contracts/evm && forge install foundry-rs/forge-std --no-git && forge test
cd experimental/options && forge test
cargo test --manifest-path contracts/shade-crypto/Cargo.toml
cargo test --manifest-path contracts/near/Cargo.toml
cd programs/shade-solana && cargo-build-sbf --features insecure-test-setup && cargo test --features insecure-test-setup
cd contracts/canton && dpm build && cd test && dpm test
```

Copy `.env.example` if you want a local Solana key. Never commit a real key.
`SOLANA_KEYPAIR` is a JSON array from `solana-keygen` or 128 hex characters.

Logging goes through `src/core/log/logger.ts`, which redacts secret fields
and does not print raw key bytes. Do not put secrets in the log message string.

## Not production-ready

- The development setup is not a trusted ceremony. Forged proofs are possible
  for anyone who sees the intermediate parameters.
- Tree depth 20 is still a devnet parameter. The keys are a single-party setup.
- No external cryptographic audit has been done.
- The EVM verifier, NEAR wasm, and Solana SBF program have not been broadcast.
  The Solana verifying key is the insecure test setup. The generated key file
  says not to deploy it; this repository still builds it for devnet tests and
  the deploy script refuses mainnet.
- Canton records attestor signatures, not proofs. Two colluding attestors can
  insert a spend the EVM pool never accepted.
- The dark pool is operator-visible: the operator sees order details. Since the custody fix it does not receive spending keys, but on-chain settlement is not atomic yet.
- The current Groth16 pools are not post-quantum.
- Sanctions screening and Groth16 KYC proofs are not implemented.
- `circomlib` and `snarkjs` are GPL-3.0. `LICENSE` is MIT for this
  repository's original code; confirm that combination before you distribute
  a combined work.

Do not point this software at mainnet.
