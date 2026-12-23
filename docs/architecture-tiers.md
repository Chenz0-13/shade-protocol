# Architecture tiers

Testnet only, unaudited. No token is offered and there is no token sale.

This index is the split an external reviewer should use. It does not move source trees. CI still builds `circuits/`, `contracts/near/`, `programs/shade-solana/`, and `contracts/evm/src/ShadePool.sol` where they already live. Banners on those entry points point here. The Groth16 list is also in [LEGACY.md](../LEGACY.md).

## Tier 1: Core audit target (post-quantum shielded core)

This is the system a reviewer is asked to read. It is deployed on Robinhood Chain testnet (chain id 46630) and is not mainnet software.

| Piece | Where | What a reviewer is looking at |
| --- | --- | --- |
| `ShadePoolV2` | `contracts/evm/src/pq/pool/ShadePoolV2.sol` | One pool per asset. `asset == address(0)` custodies native ETH. Any other address is the only ERC-20 that pool custodies. |
| Solidity STARK verifier | `contracts/evm/src/pq/pool/PoolStarkVerifier.sol` | The live verifier. Timelock-swappable after `lockInit`. |
| Stylus verifier | `provers/pq-pool-stylus/` | Rust port, built and measured on a local Nitro node. Activation on 46630 is paused (`ArbWasm.activationGas = 2^64-1`). It is not the verifier the testnet pool calls today. |
| Plonky3 AIR | `provers/pq-pool-circuit/` | Hash-only batch circuit. This repository does not change that circuit, `PoolRecordHasher`, or `PoolStarkVerifier` in the liveness patch. |
| Spend auth | pool circuit | 248-bit Lamport one-time signatures, about 124-bit post-quantum, as documented in `docs/pq-pool-v2-circuit.md`. |
| Note delivery v3 | `src/core/crypto/noteV3.ts`, `docs/note-format-v3.md` | X-Wing (ML-KEM-768 + X25519), HKDF-SHA-256, AES-256-GCM. Off-chain envelope. The pool contract does not parse it. |
| `ShaderPQGuard` / `SlhDsaVerifier` | `contracts/evm/src/pq/` | ECDSA plus SLH-DSA-SHA2-128s on one EIP-712 digest. The guard is not yet the timelock proposer. The hand-off window is in `docs/pq-governance-handoff.md`. |

Contract behaviour, gas, and the testnet addresses are in `docs/pq-pool-v2-contracts.md`.

## Tier 2: Experimental R&D (not part of the core audit)

These pieces are not custody for the shielded core, and they are not in `ShadePoolV2.sol`.

| Piece | Where | Limit, stated plainly |
| --- | --- | --- |
| Dark pool matcher | `src/core/pool/DarkPool.ts` | The operator sees order terms. Settlement is not one on-chain transaction. Do not use it as custody for anyone else's funds. |
| Payroll helper | `src/core/payroll/batch.ts` | Builds one stealth note per payee in the client. No payroll contract. |
| Agent allowances | `src/core/agent/allowance.ts` | Binds a spend to a payee hash and keeps the remainder as change. No on-chain allowance verifier. The on-chain verifier is later work, not this tree. |
| Stealth withdrawals | `contracts/evm/src/stealth/`, `src/sdk/stealthAnnounce.ts`, `docs/stealth-withdrawals.md` | ERC-5564 announcer, ERC-6538 registry, ERC-8441 `schemeId` 3, and a `ShadePoolV2` withdrawal wrapper. Testnet only, unaudited. Does not change Core `ShadePoolV2.sol`. |

### Shielded Crypto Options (`BTC`, `ETH`, `SOL`, `AVAX`)

Testnet only, unaudited. This Experimental R&D track studies financial privacy for fully collateralized, cash-settled crypto option spreads on `BTC`, `ETH`, `SOL`, and `AVAX`, with user-controlled disclosure. It is not part of the Core `ShadePoolV2` audit scope. Core `ShadePoolV2`, the Plonky3 verifier, note format v3, and `ShaderPQGuard` remain the Tier 1 audit target. Options contracts stay in `experimental/options/` and do not change `ShadePoolV2.sol`.

| Piece | Where | Limit, stated plainly |
| --- | --- | --- |
| Shielded Crypto Options spec | `docs/experimental/shielded-options-spec.md` | Design only. Testnet only, unaudited. |
| `OptionMarketRegistry` | `experimental/options/src/OptionMarketRegistry.sol` | Job 2 scaffold. Dual-oracle expiry settlement for `BTC`, `ETH`, `SOL`, and `AVAX`. Isolated from Core `ShadePoolV2`. |
| `ShadeOptionsVault` | `experimental/options/src/ShadeOptionsVault.sol` | Job 3 ERC-4626 shared LP collateral. Fully collateralized capped spreads. Isolated from Core `ShadePoolV2`. |
| Options interfaces | `experimental/options/src/interfaces/` | `IOptionMarketRegistry`, `IShadeOptionsVault`, `IShadeOptionsPool`. Pool, circuit, relayer, and console are later jobs. |

## Tier 3: Legacy / deprecated

Single-party Groth16 devnet and testnet pools. Not post-quantum. Listed in [LEGACY.md](../LEGACY.md).

Solana devnet, NEAR testnet, and the EVM `ShadePool` (not `ShadePoolV2`) are this tier. The Groth16 proving keys in this repository are a development setup. Forged proofs are possible for anyone who sees the intermediate parameters.
