# $SHADR contracts (Proof of Cover v2), testnet

Source: contracts/evm/src/shadr. Tests: contracts/evm/test/shadr. Deploy: contracts/evm/script/DeployShadr.s.sol.
Design: "$SHADR Tokenomics: Design Exploration, Version 2 · Proof of Cover" (Nov 2026).

TESTNET ONLY. Not audited. The cover verifiers are RejectAllCoverVerifier until the v2 circuits and the
trusted-setup ceremony exist, so nothing can be minted from the cover rails yet.

## Contracts

| Contract | What it does |
| --- | --- |
| ShadrToken | Fixed 1,000,000,000 SHADR minted once in the constructor. No mint, owner, pause or upgrade. burn/burnFrom track totalBurned. |
| ShadrTimelock | The only way to change parameters. One proposer (no multisig), hard-coded 14-day delay, 14-day grace, fixed ossification time (at most 3 years out, design says 24 months after mainnet). Proposer can renounce early. |
| Governed | Shared access: timelock only, plus a deploy-time initializer that can wire contracts and register first pools until lockInit(). |
| CoverLedger | Per-pool epoch accounting with no oracle: cover units, mature cover H (minimum over W epochs, using each epoch's low point), need, the fee-rail accumulator AccF, the emission rail (high-water-marked, lambda per unit, yearly caps, streamed over V epochs) and AccE. Holds the 220M growth reserve. Appends (epoch, AccF, AccE) leaves to a Poseidon epoch tree for the circuits. Enforces that redemptions never exceed what each rail released; credit expires after 26 epochs and is burned. Burns each year's unused emission cap. |
| FeeRouter | Holds every fee parameter so pools stay immutable. Splits each pool's fees in its own asset: Cover rho(1+kappa·need), Work w, Security s, Burn the rest. Teleport tolls are 100% burn. Consumption-priced exit fee quote with launch discount. Permissionless sliced buyback-and-burn through a timelocked swapper. Hard-coded bounds including the wash bound rho(1+kappa)+w < 1. |
| WorkBond | Relayers, attestors and curators bond SHADR and are paid per unit of measured work (pool work share plus 15M SHADR/year bootstrap for 4 years). A bond alone earns nothing. Provable faults only: relayer missed its signed deadline (checked against the pool's nullifier set), attestor equivocation. Slashed SHADR is burned minus a bounded challenger reward. 14-day unbonding stays slashable. |
| CoverNoteMinter | Contract side of cover_accrue and cover_redeem: root and nullifier checks, field canonicalisation, Cover-account Poseidon tree, k <= 8 notes of one fixed denomination per redeem, weekly batches settled into ShadePool v2 via IShieldedNoteMint. Verifiers are immutable. |

## Default parameters (launch values from the design)

| Parameter | Value | Bound |
| --- | --- | --- |
| rho / kappa | 30% / 1.0 | 10–35% / 0–1.0 |
| Work / security share | 15% / 10% | 5–20% / 5–15% |
| Shield fee | 0.10% | 0–0.15% |
| Exit fee fmin / fmax | 0.10% / 0.50% | fmin 0.05–0.15%, fmax <= 0.50% |
| Launch discount | 26 epochs or h >= 50%, delta 0.25 → 1 | fixed |
| W / M / V | 4 / 4 / 12 epochs | constructor, W <= 12, M <= 26, V <= 52 |
| Yearly emission caps | 30M ×5, 25M ×2, 20M (220M total) | can only go down |
| lambda, H*, vcap | per pool at registration | lambda only down; H*, vcap ±50% per change, once per 90 days |
| Credit expiry | 26 epochs | fixed |
| Accrue switch-on | 50 mature units | fixed |
| Min bond | 100k SHADR per role | 1 wei – 10M |
| Slash | relay 10%, equivocation 50%, challenger 20% | <= 50% each |

## Circuit-dependent pieces (must land before the ceremony)

- ShadePool v2 calls CoverLedger.onDeposit/onWithdraw (reporter), FeeRouter.collect for shield and exit fees,
  FeeRouter.checkExitFee against the new protocolFee public signal, WorkBond.recordWork for relayers, and
  implements IShieldedNoteMint.mintCoverNotes. The v1 ShadePool cannot do any of this.
- cover_accrue public signals: [chainId, pool, epochRoot, accountRoot, blockNullifier, oldAccountNullifier, newAccountCommitment].
  oldAccountNullifier = 0 opens an account; the circuit must force its starting credit to 0.
- cover_redeem public signals: [chainId, pool, rail, denomination, k, week, accountRoot, oldAccountNullifier, newAccountCommitment, notesHash],
  notesHash = Poseidon chain seeded with 13 over the k commitments. Each commitment must open to (D, asset tag, since = week).
- Epoch leaf = Poseidon6(11, epoch, AccF, AccE, 0, 0). AccF and AccE are WAD-scaled per unit of pool value.
- Note-age (since), shielded_transfer v2 protocolFee and teleport_out v2 toll are circuit work, not in this change.

## Robinhood Chain testnet (46630)

Deployed with the testnet deployer 0xF476e0D4936163102C3eaDBd44082DB943dC9F6f, linked to the existing PoseidonT3/T7
libraries. Init is NOT locked (testnet convenience, so pools can be registered without a 14-day wait). No pools registered.

| Contract | Address |
| --- | --- |
| ShadrToken | 0xd84eEE652dEE82e9BCE19bBAA18BAE5DA3C0fa9E |
| ShadrTimelock | 0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 |
| CoverLedger (220M reserve funded) | 0x07B9a8db6f8cD9EE97b27d33F3Cf648f722F8674 |
| FeeRouter | 0x5262A9E096F206928ffd06BA988096b847b9A9Ca |
| WorkBond (60M bootstrap funded) | 0x622CB1860d8e9D1E7F90D5Bc550e5BC2cca9b133 |
| RejectAllCoverVerifier | 0x4698cD31Eb9C75E7a09c6EFa6268FC6a1E208a5e |
| CoverNoteMinter | 0xef25fC3bfFb73a3f4BaC0a4e41321a06F26a4AE9 |

## Security tooling

Slither 0.11.6 with the repo config reports no medium or high findings on these contracts. Aderyn 0.6.8
findings on this change are the rule ids added to `contracts/evm/aderyn-accept.txt`. The reasons are in
`docs/security-tooling.md`. Medusa still fuzzes `CryticShade` only.
