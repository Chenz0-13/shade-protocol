# Shielded options circuits

Testnet only, unaudited. Isolated from Core `ShadePoolV2`. Financial privacy with user-controlled disclosure.

These Circom 2.x circuits prove the experimental options Join-Split, capped settlement, and dummy claim. They use audited circomlib `Poseidon`, `Num2Bits`, and comparators. Domain tags are distinct from the Core and legacy pool tags.

| Circuit | File | Public inputs |
| --- | --- | --- |
| Join-Split | `option_join_split.circom` | `usdcRoot`, `usdcNullifier`, `optionCommitment`, `changeCommitment`, `premium`, `fee`, `extDataHash` |
| Settlement | `option_settle.circom` | `optionRoot`, `optionNullifier`, `payoutCommitment`, `payout`, `settlementPrice`, `extDataHash` |
| Dummy claim | `option_dummy_claim.circom` | `optionRoot`, `optionNullifier`, `payoutCommitment`, `extDataHash` |

Join-Split conservation is `valueIn == premium + fee + changeAmount`. Settlement binds the capped European payoff in-circuit. Output `rho` is derived from the input nullifier. The nullifier is `Poseidon(tag, spendingKey, commitment, leafIndex)`.

`extDataHash` binds `marketId`, `isCall`, `longStrike`, `shortStrike`, `notional`, `premium`, `relayer`, `fee`, `chainId`, `poolAddress`, `expiry`, and `recipient`. The pool recomputes that hash from the call parameters.

Compiled constraint snapshot (circom 2.1.9, default optimization):

| Circuit | Constraints | Public inputs | Private inputs |
| --- | --- | --- | --- |
| `option_join_split.circom` | 11648 | 7 | 70 |
| `option_settle.circom` | 11027 | 6 | 66 |
| `option_dummy_claim.circom` | 10388 | 4 | 66 |

## Compile and check

From the repository root, with `circom` 2.x, `circomlib`, and optionally `circomspect`:

```bash
mkdir -p experimental/options/circuits/build
circom experimental/options/circuits/option_join_split.circom --r1cs --wasm --sym -l node_modules -l experimental/options/circuits -o experimental/options/circuits/build
circom experimental/options/circuits/option_settle.circom --r1cs --wasm --sym -l node_modules -l experimental/options/circuits -o experimental/options/circuits/build
circom experimental/options/circuits/option_dummy_claim.circom --r1cs --wasm --sym -l node_modules -l experimental/options/circuits -o experimental/options/circuits/build
snarkjs r1cs info experimental/options/circuits/build/option_join_split.r1cs
snarkjs r1cs info experimental/options/circuits/build/option_settle.r1cs
snarkjs r1cs info experimental/options/circuits/build/option_dummy_claim.r1cs
circomspect experimental/options/circuits/option_join_split.circom -L node_modules -L experimental/options/circuits --allow CS0010 --allow CS0014
circomspect experimental/options/circuits/option_settle.circom -L node_modules -L experimental/options/circuits --allow CS0010 --allow CS0014
circomspect experimental/options/circuits/option_dummy_claim.circom -L node_modules -L experimental/options/circuits --allow CS0010 --allow CS0014
```

CS0010 is the same Num2Bits non-strict conversion accepted by the repository Circomspect allowlist. `AssertRange` reconstructs the bits and checks them against the input. CS0014 is the LessThan non-negativity warning. Every comparator input is already range-checked with `AssertRange` to 64 bits, which is below `p/2`.

## Ceremony

Any single-party Groth16 setup produced from these circuits is **devnet-only**. Real funds require an MPC ceremony and an independent ZK audit. Do not treat a local `snarkjs groth16 setup` as a ceremony. Do not deploy development keys against real funds.

Foundry tests use a mock verifier so the pool checks field encoding, roots, nullifiers, and `extDataHash` without a development trusted setup.
