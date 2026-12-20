# Legacy / deprecated

Testnet only, unaudited. These paths are the single-party Groth16 pools. They are not the core audit target. A quantum computer that can break BN254 Groth16 can forge spends here. Do not point this software at mainnet.

The files stay where the CI jobs already compile and test them. Moving them would break those paths. The banner on each entry point, and [docs/architecture-tiers.md](docs/architecture-tiers.md), are the quarantine.

| Path | What it is |
| --- | --- |
| `contracts/evm/src/ShadePool.sol` | EVM Groth16 pool. Depth-20 Poseidon. Deployed on Robinhood Chain testnet (46630) and Elysium testnet (99801). |
| `circuits/` | Circom shielded transfer, transfer, teleport, and allowance circuits. `npm run circuit:setup` is a single-party development setup, not a ceremony. |
| `contracts/near/` | NEAR testnet Groth16 pool. |
| `programs/shade-solana/` | Solana devnet Groth16 pool. The verifying key is the `insecure-test-setup` key. |

The post-quantum pool is `contracts/evm/src/pq/pool/ShadePoolV2.sol` with the Plonky3 verifier under `provers/`. That is Tier 1 in the architecture index.
