# Dec 29 ShaderPQGuard hand-off

Testnet only, unaudited. No token is offered and there is no token sale.

This is the runbook for the queued `ShadrTimelock.setProposer` that points the live timelock at the EIP-712 `ShaderPQGuard`. The script next to it is read-only. It does not sign and it does not send a transaction.

## Addresses (Robinhood Chain testnet, chain id 46630)

| Item | Value |
| --- | --- |
| RPC | `https://rpc.testnet.chain.robinhood.com` |
| ShadrTimelock | `0x66b1B1A92b474AA5c02cea4728ADD1675c439a01` |
| ShaderPQGuard (EIP-712, version "2") | `0x592a2a2f2C868eccf7A3641E30A018Ee3e130348` |
| ShaderPQStatus | `0xb1521c3729626015FeCCEd11bf437a0BBcAA665f` |
| SlhDsaVerifier (reused from the demo) | `0x8aAa7f7600daA38fD586fE9e3eed6b7bE0612b53` |
| Queue tx | `0x5a3785b8c8896662df31c07fc3bacc2ebbe044966ebea477eee84f0fdeec4790` |
| Salt preimage | `shader-pq-guard-handoff-1` |
| Salt | `keccak256` of that utf8 string |
| Operation id | `0xfe78a879341dc546a251ccd4a6818d98dde0576d915335108df80cbd7d666096` |

The call queued on the timelock, against itself, is `setProposer(address)` with the guard address. The calldata is

```text
0x1fb4a228000000000000000000000000592a2a2f2c868eccf7a3641e30a018ee3e130348
```

## Window

`eta` is 2026-12-29 07:51:55 UTC, which is 29 Dec 2026 5:51:55 PM AEST (Australia/Brisbane, UTC+10). Unix `1798530715`.

`ShadrTimelock.GRACE_PERIOD` is 14 days. `execute` reverts `NotReady` before `eta` and `Stale` when `block.timestamp > eta + 14 days`. The last valid second is 2027-01-12 07:51:55 UTC, which is 12 Jan 2027 5:51:55 PM AEST. Unix `1799740315`.

Until someone executes, the deployer EOA stays proposer and can still `cancel`. After the grace period the operation is stale and has to be queued again. That new queue waits another 14 days.

## What to check before executing

Run the read-only script. It recomputes the salt and the operation id, then `eth_call`s the timelock, the guard, and `ShaderPQStatus.report()`.

```bash
node --experimental-strip-types scripts/pq/verify-governance-handoff.ts
```

`--offline` recomputes the ids and prints the checklist without an RPC. Exit 0 means the observation matches one documented phase. Exit 1 means the chain disagrees with this note (wrong chain, wrong `eta`, status struct disagrees with `proposer`, or the RPC failed).

Expected phases:

| Phase | What the chain should show |
| --- | --- |
| `queued` | `now < eta`, `eta` is `1798530715`, `proposer` is not the guard, `isGovernancePQLocked()` is false, `verifierApproved` is true, the guard's timelock is the live timelock, the PQ public key is 32 bytes. |
| `executable` | `eta <= now <= eta + 14 days`, and the same links. `proposer` is still not the guard. |
| `executed` | `proposer` is the guard, `eta` for this id is 0, `isGovernancePQLocked()` is true. |
| `stale` | `now > eta + 14 days`, `eta` is still set, `proposer` is still not the guard. The hand-off did not happen. Queue it again. Do not treat this as locked. |

`ShaderPQStatus.proofSystemPQ` and `operatorSignaturesPQ` stay false. The status contract says so on purpose. Pool proofs and operator bonds are not what this hand-off changes.

## The one transaction

Anyone can send it during the window. This runbook does not broadcast it. The script will not either.

```bash
cast send 0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 \
  "execute(address,bytes,bytes32)" \
  0x66b1B1A92b474AA5c02cea4728ADD1675c439a01 \
  0x1fb4a228000000000000000000000000592a2a2f2c868eccf7a3641e30a018ee3e130348 \
  0xda95bfff12d5c399d2cd312b1830d2243bf61587c0d9122fe1f07143818620ee \
  --rpc-url https://rpc.testnet.chain.robinhood.com
```

The salt word above is `keccak256("shader-pq-guard-handoff-1")`. Confirm it with the script before sending. A mismatch means this note and the queued operation are not the same id.

## What to check after executing

Run the script again. Phase `executed` is the pass: `proposer == guard`, the operation id is no longer queued, and `ShaderPQStatus.isGovernancePQLocked()` is true.

That flag means the timelock proposer is the guard, the guard points back at this timelock, the SLH-DSA verifier codehash is the one the status contract was constructed with, and the guard holds a 32-byte key. It does not mean the pool proofs are post-quantum, and it does not mean operator bonds are. Those two booleans in `report()` remain false.
