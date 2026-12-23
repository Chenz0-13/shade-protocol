# Experimental shielded options

Testnet only, unaudited. Isolated from Core `ShadePoolV2`. Financial privacy with user-controlled disclosure.

This tree holds the experimental capped-spread stack for `BTC`, `ETH`, `SOL`, and `AVAX`.

| Job | Artifact |
| --- | --- |
| Registry | `src/OptionMarketRegistry.sol` |
| Vault | `src/ShadeOptionsVault.sol` |
| Pool and circuits | `src/ShadeOptionsPool.sol`, `circuits/` |

`ShadeOptionsPool` keeps one USDC note tree and one OptionNote tree. The OptionNote tree is shared across the four assets. Join-Split spends a shielded USDC note, collects premium into the vault, locks `maxPayout`, and inserts the OptionNote plus change note. After dual-oracle settlement, a claim pays the capped European spread into a shielded USDC note.

Public inputs are checked against the BN254 scalar field. Nullifiers are marked before vault or token transfers. `extDataHash` is recomputed from `marketId`, `isCall`, strikes, notional, premium, relayer, fee, chain id, pool address, expiry, and recipient.

A single-party development setup is devnet-only. Real funds require an MPC ceremony and an independent ZK audit. Foundry tests use a mock verifier.

```bash
cd experimental/options
forge test
```
