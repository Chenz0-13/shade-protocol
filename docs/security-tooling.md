# Shader Protocol security tooling

These scanners run on the devnet and testnet tree. A green run is not an audit, a ceremony, or a mainnet clearance. The pool keys are still a single-party development setup.

Every job in `.github/workflows/security.yml` sets `permissions: contents: read`. The EVM job also sets `security-events: write` because `github/codeql-action/upload-sarif` needs that permission to publish Slither output. The CodeQL workflow uses the same extra permission for the same reason. No job can push to the repository.

## Circuits

| Tool | Pin | What it does |
| --- | --- | --- |
| circom | 2.2.3 | Compiles the circuits. Installer sha256 `85342c7ff332d948df7c0c50ecf201e6129349aef550ce873f3c811b79fe53a3`. |
| circomspect | 0.9.0 | Fails on warnings. `circuits/circomspect-allowlist.txt` allows `CS0010` only. |
| constraint snapshot | snarkjs r1cs info | `circuits/constraint-snapshot.json` fails if a count changes. |
| malicious prover | `scripts/malicious-prover.mjs` | Builds an honest witness, then adds 1 to every private signal. The witness calculator must reject each mutation. |
| Picus | commit `138b151d3a388e5b6c040c163e0a1db04f2ceda6` | Under-constraint search. Racket 8.18 (installer sha256 `72dfa7602edfe5bd2761af246709ebe93e0fd7f3a0fe98e39bd00418ab7abc70`) and Z3 4.13.4 (zip sha256 `93f91f9c6f4a00a041c19fc7a74adc1f441c8244ce70d486e19abcd89c6a014b`). |
| fast-check | 4.5.3 | Property tests in `tests/properties.test.ts` for value splits, the 64-bit range, nullifier separation, and extDataHash binding. |

`CS0010` is `non-strict-binary-conversion` inside `Num2Bits`, which `AssertRange` uses for 64-bit values. The bits are checked against the input, so a field-sized alias does not pass the range. `Num2Bits_strict` would add a 254-bit alias check and push the largest circuit past the pinned Powers of Tau. Info-level notes from circomspect are not failures. The default level is warning, and the job fails if a warning is not on the allowlist.

Constraint counts at the time of this note:

| Circuit | Constraints |
| --- | --- |
| `shielded_transfer.circom` | 23017 |
| `transfer.circom` | 32428 |
| `teleport_out.circom` | 19768 |
| `allowance_spend.circom` | 19780 |

`transfer.circom` is the largest and still fits the Hermez pot16 file (65536 constraints). `allowance_spend.circom` is not part of `npm run circuit:setup`. Tests check it with the witness calculator. The pool does not verify an allowance proof.

The malicious-prover run on this tree rejected 63 private mutations of `shielded_transfer`, 103 of `transfer`, 54 of `teleport_out`, and 51 of `allowance_spend` (v2: payee binder and change note).

Picus calls `circom` with no library flag, so the job links `circuits/circomlib` and `circuits/lib/circomlib` at `node_modules/circomlib` after `npm ci`. Exit 8 is safe and passes. Exit 9 is unsafe and fails the job. Exit 0 is unknown and is not a safety proof. A per-circuit limit of 600 seconds (exit 124) is recorded the same way: the solver stopped, it did not report an under-constrained output. Compile errors and any other exit code fail the job. The log is always uploaded. zkFuzz (`Koukyosyumei/zkFuzz`) has no GitHub release, so it is not pinned. `safe` means Picus did not find an under-constrained output. It is not a completeness proof.

## EVM

Foundry 1.9.0 (tar sha256 `8d17599b42e3139f1a9c171be3798c4ed8e743ae17b84cc3435e57bf2a51ae99`) runs the unit tests and `ShadePoolInvariant.t.sol` (16 runs, depth 4) in the main CI workflow. That invariant checks tracked deposits against the pool balance and checks that the current root is known. Garbage proofs must not move funds.

Slither 0.11.6 with crytic-compile 0.4.2 reads `contracts/evm/slither.config.json`. Generated `Verifier.sol`, `PoseidonT3.sol`, and `PoseidonT7.sol` are filtered. The job fails on a medium or high finding that is not in `detectors_to_exclude`. The excluded detectors, and why they stay excluded:

- `arbitrary-send-eth` and `low-level-calls`: `_pay` sends the proven withdraw amount and relayer fee with a low-level call. The recipient comes from the proof's extDataHash, which also binds the pool address. A pull-payment change would be a different protocol.
- `reentrancy-benign`: `deposit`, `depositToken`, `mintAttested`, and `shieldedTransfer` use a `nonReentrant` lock. `depositToken` still writes the tree after `transferFrom`, because a note must not exist if the token pull fails. The lock is what stops the callback. `testReenteringTokenCannotOpenASecondDeposit` is the regression. Slither does not treat this lock as a guard, so the detector is excluded rather than silenced inside the function.
- `incorrect-equality`: `CryticShade.property_balance` compares the pool balance to tracked deposits. That is the Medusa property. A `selfdestruct` donation can change a native balance. Donated coins do not create a note, and a spend still needs a proof.
- `unused-return`: the Medusa harness ignores the commitment returned by `deposit`. The property checks the balance, not the commitment.
- `naming-convention`: Medusa looks for `property_` prefixes. Those names are not mixedCase.

Aderyn 0.6.8 is built from the retained source archive (sha256 `2d4afdb52bae30f8488e5d9470a281d284c0b286455b61b474e6c2e7dafe343a`). Cyfrin withdrew the prebuilt binaries on 2026-11-13. Rust 1.99 rejects the leftover `#![feature(result_option_map_or_default)]` because that feature has been stable since 1.98, so the install deletes that one line before `cargo install --locked`. It writes SARIF. `scripts/security/aderyn-check.mjs` fails if a rule id is missing from `contracts/evm/aderyn-accept.txt`. Accepted rules:

- `reentrancy-state-change`: same lock and regression test as the Slither note above. `mintAttested` sets the nullifier before `consume`.
- `unsafe-erc20-operation`: `transfer` and `transferFrom` must return `bool`, and the pool checks that bool. A token that returns no value does not match the interface and is not supported.
- `costly-loop` and `literal-instead-of-constant`: the depth-20 frontier stores one node per level, and the domain tags are already named constants where the circuit and the contract share them. The remaining literals are the loop bounds and the zero padding in the extData hash.
- `state-variable-could-be-immutable`: the frontier arrays are filled in the constructor. A storage array cannot be `immutable`.
- `push-zero-opcode` and `unspecific-solidity-pragma`: `foundry.toml` pins solc 0.8.28. The source pragma is `^0.8.24` so the same files compile on that pin. Target testnets are post-Shanghai.
- `contract-locks-ether`, `strict-equality-contract-balance`, `state-change-without-event`, `unused-public-function`: these are on `CryticShade`, the Medusa harness, not on the pool.
- `ecrecover`: `WorkBond._recover` rejects an EIP-2 malleable `s`, a `v` other than 27 or 28, and a zero signer. The fault id is the signed message, so a second encoding of the same signature cannot slash twice.
- `large-numeric-literal`: the `10_000` basis-point denominators are named constants. `1e4` is the same value.
- `missing-inheritance`: `ShadrToken` matches `IERC20` and `IShadrToken` without inheriting them. `ShadePool` already exposes `nullifiers(uint256)`. `INullifierView` is the read interface work-bond challenges use. The v1 pool is not rewritten to inherit it.
- `require-revert-in-loop`: an epoch-leaf commit and a note hash revert the whole call when one item is bad. A partial commit would publish a root the circuit cannot open.
- `return-bomb`: `ShadrTimelock.execute` forwards the queued call with the remaining gas. The target is chosen by the proposer and waits 14 days. A gas cap would fail governance calls that need the rest of the gas.
- `state-no-address-check`: address zero is a real state. A zero proposer ossifies the timelock, and `renounce` writes it on purpose. A zero buyback swapper makes `sweepBurn` revert `NoSwapper`. `setSecurityFund` still rejects zero.
- `todo`: `WorkBond.challengeCurator` reverts `NotImplemented`. The comment marks the compliance-layer fault path, which is reserved and covered by a test.
- `unchecked-return`: `sync` ignores `poke`'s caught-up flag; keepers call `poke` when they need that flag. Account-tree inserts store the root. `sweepBurn` burns the SHADR balance that arrived and checks `minShadrOut`, rather than the swapper's return value. The allowance reset to zero after a checked `approve` is cleanup.
- `uninitialized-local-variable`: `_sync`'s counter `n` starts at zero and is only the per-call epoch cap.
- `eth-send-unchecked-address`: the detector flags an entrypoint that sends ETH anywhere in its call graph and whose AST has no binary comparison on an `address`. It does not treat "the call target is `msg.sender`" as a check, and one address comparison anywhere in the function silences it. On the `1c1bba7` SARIF the two nodes were the `submitBatch` and `claim` identifiers in `ShadePoolV2.sol` (byte offsets 6747 and 12099). After the queue fix the same rule's nodes are `clearExpiredDeposits`, `submitBatch`, and `claim`. `cancelDeposit` is not one of them: it compares the queued owner to `msg.sender` and then pays that owner. `submitBatch` pays the withdrawal recipient and relayer. Those addresses come from the withdraw data, and the record chain binds them with `keccak(chain id, pool, recipient, relayer, fee)` inside the proof the note owner signed. It also refunds an exit bond to the address that posted that bond, and refunds an expired unmatched deposit to the address that queued it. `claim` pays `msg.sender` and only after `owed[msg.sender]` is set to zero; a failed call reverts, so the write is discarded. `clearExpiredDeposits` pays the stored depositor, not the caller who cleared the queue. Requiring the recipient to be `msg.sender` would pay the aggregator or the keeper. This is the same payout the Slither `arbitrary-send-eth` exclusion already describes. `ShadePool._pay` and `FeeRouter._send` are not in the finding: those functions already compare addresses (`asset == address(0)` and the ext-data preimage), which is enough for this detector to stay quiet.
- `internal-function-used-once`: the only node is `PoolPoseidon2.permute`, the generated permutation. `compress` is its only caller in the contract, and `PoolPoseidon2.t.sol` calls `permute` directly. The file is generated and says not to edit it. Inlining the permutation into `compress` would drop the test entry point.
- `unused-error`: `PoolRecordHasher.BadWithdrawData` is reverted from the record-chain Yul as the selector immediate `0x5b3742b7`. The Solidity error keeps that selector in the ABI so tests can name `BadWithdrawData.selector`. Aderyn does not read an assembly immediate as a use of the error.
- `unused-state-variable`: `PoolRecordHasher.MAX_VALUE` is the `gt(amount, MAX_VALUE)` bound in the record-chain assembly. `ShadePoolV2.PAY_GAS` is the gas stipend on the payout, `call{value: value, gas: PAY_GAS}`. The detector's own text says it does not look at assembly, and it also misses an identifier that appears only inside a call's gas option. Both are used.
- `modifier-used-only-once`: `ShadeStealthWithdraw.nonReentrant` guards the single mutating entrypoint `withdrawStealth`. Inlining the lock made Slither report `reentrancy-no-eth` because `entered` is written after the vault delivery call. The modifier keeps that write inside the lock pattern Slither already accepts on `ShadePoolV2`.

The `1c1bba7` gate failed on `eth-send-unchecked-address` and stopped. The same SARIF already contained `internal-function-used-once`, `unused-error`, and `unused-state-variable`, so accepting only the first id would have failed the next run on the second.

### Local run on pool-v2 liveness hardening (18 Dec 2026)

Slither 0.11.6 with the repo config exited 0. No high or medium findings. New low and informational notes are the same classes already described: `timestamp` on the deposit TTL and exit windows, `calls-loop` on the existing payout loops (the deposit-bond refund uses the same stipend), and cyclomatic complexity on `_applyRecords`. Aderyn 0.6.8's gate passed with no new rule id. The deposit bond is stored as `uint256` and is not cast down.

### Local run on ERC-20 pool custody (17 Dec 2026)

Slither 0.11.6 with the repo config exited 0. No high or medium findings. The new low and informational notes are
the same classes already described: `return-bomb` on the 50k-gas ETH bond refund (the same stipend as `_pay`),
`timestamp` on the existing deposit TTL and exit windows, and a storage update inside `clearExpiredDeposits`
while it refunds a prefix. Token calls copy at most 32 bytes of returndata. Aderyn 0.6.8's gate passed with no
new rule id. The `uint96` queue store is checked against `MAX_VALUE` in the same function, which is what keeps
`unsafe-casting` quiet.

### Local run on the pool-v2 liveness fix (16 Dec 2026, branch pq/s5-pool-v2)

Slither 0.11.6 with the repo config (`fail_on` medium) exited 0. The run reported 55 findings, none high or medium. Aderyn 0.6.8's gate passed with the four ids above included; no other id appeared. Medusa 1.5.1 with `medusa.json` (2 workers, test limit 100) passed `property_balance`, `property_root_known`, and the deposit assertion: 135 calls, 0 failures. It stopped because the transaction limit was reached. The campaign fuzzes `CryticShade`, the v1 harness, so it does not generate pool-v2 proofs.

### Local run after the WorkBond PQ paths (15 Dec 2026, branch pq/s3-timelock)

- Slither 0.11.6: 31 findings (29 Low, 2 Informational), exit 0. The two new ones are `timestamp` on
  `WorkBond.commitRelay` and `challengeRelayCommitment`: deadline checks are the point of those functions, same as
  the existing `challengeRelayer`.
- Aderyn 0.6.8: 130 locations (was 129). The new one is `reentrancy-state-change` in `commitRelay`: the external
  call is `ledger.isPool`, a view on the immutable CoverLedger set at construction. No new rule ids; the gate passes.
- Medusa 1.5.1 (pinned release, checksum verified), `medusa.json` as in CI: 3 passed, 0 failed.
- Solana program: `cargo-build-sbf --features insecure-test-setup` and `cargo test` pass (2 tests). The box has
  Agave 4.5.0; CI pins 4.4.0.

### Local run on the SHADR + PQ guard tree (15 Dec 2026, branch pq/s1-hygiene)

Slither 0.11.6 / crytic-compile 0.4.2 (Python venv) and Aderyn 0.6.8 (built from the pinned source with Rust 1.99.1)
were run locally on `contracts/evm` with the same config and excludes as CI. Slither: 30 findings before, 29 after,
all Low or Informational, so the medium gate passes (exit 0). Aderyn: 132 locations before, 129 after; the gate needs
the rule ids below added, each reviewed.

Fixed:

- `unchecked-return` (real): `CoverNoteMinter.settle` reset approvals with `approve(x, 0)` without checking the
  bool, unlike the approve just above it. Both resets are now checked; the SHADR rail test asserts the allowance is 0.
- `state-no-address-check` (real misconfiguration): `ShadrTimelock` accepted a zero proposer at deployment, which
  ossifies it from birth by accident. The constructor now reverts with `BadProposer`
  (`testConstructorRejectsZeroProposer`). `setProposer(0)` through the timelock stays allowed: it is the same as
  `renounce()` and is public 14 days ahead.

Accepted, with reasons:

- `ecrecover`: `ShaderPQGuard._recover` and `WorkBond._recover` reject high-s (EIP-2) and v outside {27, 28} and
  check for address(0), which closes the malleability the rule describes. The guard also needs an SLH-DSA signature.
- `unchecked-return` (remaining 5): internal bookkeeping returns (`poke`/`_sync` "caught up" flags, `_expireState`)
  ignored on purpose, and `FeeRouter.sweepBurn` ignores the swapper's reported output because it measures the SHADR it
  actually received and enforces `minShadrOut` on that.
- `state-no-address-check` (remaining 2): `ShadrTimelock.setProposer` (see above) and `FeeRouter.setSwapper`, which is
  timelock-only; a zero swapper makes non-SHADR sweeps revert with `NoSwapper`, it cannot move funds.
- `return-bomb`: `ShadrTimelock.execute` calls a target that governance queued 14 days earlier in public; a hostile
  target could only waste the executor's gas.
- `require-revert-in-loop`: `CoverNoteMinter.notesHash` and `CoverLedger` leaf commits are all-or-nothing on purpose.
- `large-numeric-literal`, `missing-inheritance`, `uninitialized-local-variable` (a counter starting at 0), `todo`
  (the WorkBond curator-fault note for the compliance layer): style, no behaviour change.

Slither Low findings left as is: `timestamp` (14-day delays, epochs and deadlines are time-based by design),
`reentrancy-events` (events after calls to the SHADR token or the fixed timelock target), `missing-zero-check`
(same cases as above). Medusa was not run in this local pass.

Medusa 1.5.1 (tar.gz sha256 `ddfe1517ae9028ef9fc331b00f5a6a9d5406f3fcd11a715d60c6b6fb3e4546d3`) runs `contracts/evm/medusa.json` for 100 transactions or 120 seconds, two workers, sequence length 5. `useSlither` is false. Coverage stays on because 1.5.1 panics in the coverage tracer when coverage is disabled. The property prefix is `property_`. `transactionGasLimit` is 20_000_000 because a depth-20 Poseidon deposit is several million gas. The harness constructor is payable so Medusa can fund it. A local run passed `property_balance`, `property_root_known`, and the deposit assertion (445 calls, 0 failures). The campaign does not fuzz Groth16 witnesses. That is the malicious-prover script.

The SARIF upload step is `continue-on-error` so a repository without code scanning still finishes. The same files are uploaded as the `evm-sarif` artifact.

## Rust

Rust 1.99.1 via `dtolnay/rust-toolchain` commit `683b588c487a69d01f6c6ddf40f036ff682cc2c8`. Clippy is `cargo +1.99.1 clippy --all-targets -- -D warnings` on `contracts/shade-crypto`, `contracts/near`, and `programs/shade-solana` (feature `insecure-test-setup`). The security job sets `SHADE_CLIPPY_STUB_VKEY=1` so the Solana build script can typecheck without `circuits/build/verification_key.json`. That file is a zero key, not a verifier. The main CI job still runs `npm run circuit:setup` and then builds and tests the program with the devnet key. A missing key without the env var still fails the build. The Solana host build allows `dead_code` on the generated verifying-key module because that module is only used on the Solana target. `ext_data_hash` and the Solana PDA helper allow `too_many_arguments` because the argument list is the circuit preimage. The LiteSVM test helper allows `result_large_err` because the error type is the library's.

cargo-audit 0.22.2 and cargo-deny 0.20.2 read the three `Cargo.lock` files. `deny.toml` allows MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, MPL-2.0, Unicode-3.0, Zlib, CC0-1.0, Unlicense, and NCSA. NCSA is there because `libfuzzer-sys` is `(MIT OR Apache-2.0) AND NCSA`. The fuzz package is MIT and is its own workspace, so `cargo deny` is also run on `contracts/shade-crypto/fuzz/Cargo.toml`. Licenses, bans, and sources passed. cargo-deny 0.20 has no warn level for unmaintained or unsound crates, so those two checks are `none` and the crates are listed here instead. A new vulnerability that is not ignored still fails.

Ignored vulnerabilities:

- `RUSTSEC-2025-0055` (`GHSA-xwfj-jgwm-7wp5`), low. `tracing-subscriber` 0.2.25 comes from ark-ff 0.5. The fixed line is 0.3.20, which arkworks 0.5 does not use. This repository does not log user input through that subscriber.
- `RUSTSEC-2026-0620`, `curve25519-dalek` 4.1.3. The patched release is 5.1.0. `near-crypto` 0.29.2 (pulled by `near-sdk` 5.11) requires `^4.1.3`, and `ed25519-dalek` 2.2.0 (Solana) requires `^4`, so 5.1.0 does not resolve. The bug is in the AVX-512 backend, which 4.1.3 compiles only on nightly. CI uses stable Rust 1.99.1, and the NEAR contract target is `wasm32-unknown-unknown`, so that backend is not built.

Unmaintained or unsound transitive crates, not fixed in this tree:

- `RUSTSEC-2024-0388` derivative 2.2.0, via arkworks.
- `RUSTSEC-2024-0436` paste 1.0.15, via arkworks and Solana.
- `RUSTSEC-2024-0449` unsafe-libyaml 0.2.11, via near-sdk tests.
- `RUSTSEC-2022-0054` and `GHSA-rc23-xxgq-x27g` wee_alloc 0.4.5. The GitHub advisory is critical. near-sdk 5.11 depends on wee_alloc directly. Removing it means forking the SDK. The NEAR contract stays testnet-only.
- `RUSTSEC-2026-0002`, `RUSTSEC-2026-0253`, and `GHSA-rhfx-m35p-ff5j` lru 0.12.5, via near-sdk. This contract does not call `IterMut` or `pop`.
- `RUSTSEC-2021-0139` ansi_term 0.12.1, `RUSTSEC-2025-0141` bincode 1.3.3, and `RUSTSEC-2025-0161` libsecp256k1 0.7.2, via Solana crates. Proof checks use groth16-solana.
- `RUSTSEC-2026-0543` chrono 0.4.45, informational and unmaintained, via near-sdk. No release is marked patched. This contract does not parse dates with it.

cargo-fuzz 0.13.2 uses nightly `nightly-2026-10-14`. The targets live in `contracts/shade-crypto/fuzz` as their own workspace so `cargo test` does not build them. `parse_field` calls `parse_canonical_field`. `proof_input` calls `screen_proof_json`, which returns an error on bad JSON and on non-canonical field strings instead of panicking. CI runs each target for 20 seconds. A local run finished with no crashes: `parse_field` did 3,425,669 executions and `proof_input` did 1,762,884. The linker is `g++` with `LIBRARY_PATH` pointed at the GCC 13 libstdc++, because `rust-lld` does not find the unversioned `libstdc++.so` on its own.

## JavaScript

`npm audit --audit-level=high` passes. Four moderate findings remain, all through `@solana/web3.js` 1.99:

- `GHSA-528h-pc64-c93x`, `GHSA-hqr4-qq8f-hg3x`, `GHSA-mjw6-4jj6-33hc` stream-json, and `GHSA-w5hq-g745-h8pq` uuid. Clearing them means moving to web3.js 3, which is a client migration, not a lockfile bump. The SDK does not call uuid v3, v5, or v6 with a caller-supplied buffer.

`minimatch` 10.2.6 was overridden to 11.0.13. eslint 10 and typescript-eslint 8 still request `^10.2`, and 10.x has no release that fixes `GHSA-g3hv-75wg-m249` or `GHSA-c859-jr93-m5j4`. 11.0.10 also fixes `GHSA-3924-r96c-gp9w`, which 11.0.8 did not. The 11.0.13 build still exports `Minimatch`, which is what eslint calls.

`semver` 7.8.5 was overridden to 7.8.6. `@typescript-eslint/typescript-estree` requests `^7.7.3`, which includes 7.8.6. 7.8.6 fixes `GHSA-rfgr-cjwv-66j6`, a ReDoS in range parsing. The SDK does not parse untrusted ranges with it.

Semgrep 1.183.0 runs `.semgrep.yml`. The rules forbid `eval`, `new Function`, `tx.origin`, and `delegatecall`. The run on this tree reported no findings. The registry ruleset `p/javascript` is not the CI gate. It is large and the pinned local rules are the ones that match this repository.

OSV-Scanner 2.7.0 (linux amd64 sha256 `160c6253e2922e9e0a6a9771c5c4c40a4b3c6090b34a3cdd5e80c96cc2e4218b`) scans the npm lockfile and the three Cargo lockfiles. The command passes `--config osv-scanner.toml`. Without that flag, 2.7.0 applies the file only to `package-lock.json` and still reports the Cargo advisories. The ignore list is the ids above, each with a reason. A new id fails the job.

CodeQL for JavaScript and TypeScript uses `github/codeql-action` commit `33d7b85da1a04171e211befe2c739303b9a4c066` (tag v4.39.3, peeled). Dependabot is `.github/dependabot.yml` and opens weekly updates for npm, the three Cargo directories, and GitHub Actions. Dependabot does not scan inside a workflow run.

## Allowance and payroll

`circuits/allowance_spend.circom` checks `amount <= cap`, `amount <= value`, and `now <= expiry` with 64-bit range checks on the differences, so an underflow fails. The TypeScript helper is `src/core/agent/allowance.ts`. `x402Payment` builds the public payment object. It does not call a live x402 endpoint. Tests cover the helper and the witness calculator for an over-cap amount and an expired `now`.

`src/core/payroll/batch.ts` builds one stealth note per payee with `buildOutgoingNote`. `chainHome` is inside the commitment, so a note for one chain does not open on another. The ERC-20 test `testErc20DepositAndWithdrawPaysBothParties` binds a mock token, proves a spend for that token's address, deposits with `depositToken`, and checks that `shieldedTransfer` pays the recipient and the relayer in the token.
