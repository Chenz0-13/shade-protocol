# Stealth withdrawals (Phase 2)

Testnet only, unaudited. Shader Protocol is financial privacy with user-controlled disclosure.

This note covers the additive stealth path around Core `ShadePoolV2`. It does not change `ShadePoolV2.sol`, `PoolRecordHasher.sol`, the Plonky3 AIR, or the 25 public inputs. Those stay the Tier 1 audit target in [architecture-tiers.md](architecture-tiers.md).

## What is in this tree

| Piece | Where | Role |
| --- | --- | --- |
| `ShadeStealthAnnouncer` | `contracts/evm/src/stealth/ShadeStealthAnnouncer.sol` | ERC-5564 announcer. Accepts `schemeId` 1 and ERC-8441 `schemeId` 3. |
| `ShadeStealthRegistry` | `contracts/evm/src/stealth/ShadeStealthRegistry.sol` | ERC-6538 registry with EIP-712 `registerKeysOnBehalf`. |
| `ShadeStealthWithdraw` | `contracts/evm/src/stealth/ShadeStealthWithdraw.sol` | Wrapper that submits a `ShadePoolV2` batch, pays a CREATE2 vault, forwards to the stealth address, and announces in the same transaction. |
| `ShadeStealthSweeper` | `contracts/evm/src/stealth/ShadeStealthSweeper.sol` | Gasless ERC-20 sweep from a stealth address that holds tokens and 0 ETH. |
| Client helpers | `src/sdk/stealthAnnounce.ts` | Meta-address encoding, metadata, view-tag filtering, chunked scanning. |

## Scheme lengths

- `schemeId` 1: compressed secp256k1 ephemeral key, 33 bytes. Meta-address 66 bytes.
- `schemeId` 3 (ERC-8441): `ephemeralPubKey` is 1121 bytes, the 33-byte secp256k1 key followed by the 1088-byte ML-KEM-768 ciphertext. Meta-address 1250 bytes (33 + 33 + 1184).
- Announcement `metadata` starts with a 1-byte view tag. An optional ERC-5564 asset and amount hint may follow.

Spending from a stealth address stays secp256k1. `schemeId` 3 protects announcement privacy if a later quantum computer breaks ECDH. It does not make the stealth EOA post-quantum.

## Proof binding

Core `ShadePoolV2` binds `keccak256(chainid, pool, recipient, relayer, fee)` into the withdrawal external data. The stealth wrapper sets `recipient` to a CREATE2 vault. The vault address commits to `stealthAddress`, `schemeId`, `keccak256(ephemeralPubKey)`, `keccak256(metadata)`, the pool, the relayer, the fee, and the nullifier.

A relayer who changes the stealth recipient, the ephemeral key, or the view-tag metadata changes the vault address. The Core proof then rejects the batch. After the pool pays the vault, the wrapper deploys the vault if needed, forwards ETH, USDC, or SHADR to the stealth address, and calls `announce` in the same transaction.

## Gasless ERC-20 sweep

A fresh stealth address can hold USDC or SHADR and 0 ETH. The stealth key signs an EIP-712 `StealthSweep` message with nonce, deadline, fee, and fee cap. A relayer submits the sweep. USDC-style tokens can use EIP-2612 `permit` in the same call. Testnet SHADR has no permit, so that path needs a prior allowance or a later permit-capable token. The signed payload can forward the remainder to a destination or re-shield it into the matching `ShadePoolV2`. Re-shielding needs the pool deposit bond in native ETH, which the relayer posts.

## Limits

- Testnet only, unaudited.
- The wrapper is not Core `ShadePoolV2`.
- A public funding transfer to a stealth address is still visible. Sweeping several stealth addresses into one wallet links them.
- Viewing keys can recognize announcements for that user. They cannot spend.
