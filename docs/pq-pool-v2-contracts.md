# Pool v2 contracts (milestone 3): Solidity STARK verifier, record chain, ShadePoolV2

Sources: contracts/evm/src/pq/pool/ (PoolStarkVerifier.sol, PoolStarkConsts.sol [generated], PoolPoseidon2.sol
[generated], PoolRecordHasher.sol, ShadePoolV2.sol). Tests: contracts/evm/test/pq/{PoolStarkVerifier,
PoolPoseidon2,ShadePoolV2}.t.sol with fixtures in contracts/evm/test/fixtures/pq-pool/.
Generators (provers/pq-pool-circuit/examples): gen_evm (program/tables blobs, consts, verifier fixtures),
gen_p2 (Poseidon2 library and vectors), pool_e2e (pool batches bound to a chain id and pool address).
Testnet script: scripts/pq/deploy-pq-pool-v2.mjs (loads the key in-process from the wallet folder, never prints it,
stops if a transaction could leave the deployer under 0.001 ETH).

## PoolStarkVerifier

verifyBatch(bytes proof, uint256[25] pv) returns true or reverts with a numeric code (1 non-canonical word,
2 size, 3 short, 4 pv >= p, 5/6 PoW, 7 bad op, 8 OOD mismatch, 9 FRI final mismatch, 10 trailing bytes,
40-43 Merkle, 90-92 zero inverse). It re-runs the Plonky3 Keccak transcript, evaluates the 502 AIR constraints
from a compiled register program (3,459 ops) at zeta, checks the quotient, and runs FRI (28 queries, arity 8,
pow 20). The constraint program and tables (constants, periodic selector entries, Fiat-Shamir separators for
log_n 10..15) live in two code-only data contracts; the constructor checks their codehashes, so the verifier
binds to exactly this AIR. Runtime size 18,850 bytes.

## ShadePoolV2

Testnet only, unaudited.

Asset scope is the deployment. The constructor takes `asset`: `address(0)` custodies native ETH, and any other
address is the only ERC-20 that pool custodies. Testnet USDC and SHADR are two pools, not two limbs in one
proof. This is the shape that was chosen over a unified `assetId` inside the STARK:

- The withdrawal record chain already commits `keccak(chainid, pool, recipient, relayer, fee)`. A proof that
  pays one pool cannot verify against another pool, so it cannot withdraw that pool's asset. Deposit records
  use a zero ext and do not pay; they only open a queue entry that pool already funded in its own asset.
  Putting `assetId` into the commitment would rebuild the AIR, the 25 public inputs, the Solidity verifier and
  every fixture. An under-constrained asset limb would be a cross-asset theft bug. Binding the asset to the
  pool address does not add a witness.
- A withdrawal reveals the token, because the contract pays a specific asset. The anonymity set of a USDC
  withdrawal is the USDC deposits. Mixing ETH and USDC in one tree does not enlarge it, and it couples roots:
  a USDC deposit would change the root an ETH spend must use. Separate pools keep each asset's set and its
  root updates apart.
- Proof size and verifier gas stay the ones measured below. The extra cost of an ERC-20 is the token transfer
  and the exact balance-delta checks, not a larger STARK.

The December 2026 testnet addresses below are the native-ETH pool from the previous bytecode. A USDC or SHADR
pool is a new `ShadePoolV2` with that token, its own `unit`, and its own caps. The deploy script's ETH path
passes `address(0)`.

- `unit` scales a circuit amount (below 2^28) into the asset's base units. ETH keeps `unit = 1 gwei`. A
  6-decimal token and an 18-decimal token get their own unit, so a 1,000 USDC cap and a SHADR cap are not the
  same integer. Epoch and TVL caps are in those base units. The exit bond and the deposit-queue bond stay
  native ETH on every pool, including a token pool, and are not part of token liability. `depositToken` reverts
  `EthNotAccepted` unless `msg.value` is exactly `depositBond`.
- Token pulls and payouts accept a missing return or a `true` bool, reject a `false` bool, a short return, or
  a revert, and require the pool balance to move by exactly the declared amount and the recipient balance to
  rise by that amount. A fee-on-transfer token reverts the batch. `tokenLiability` counts queued deposits,
  notes still in the tree, and claimable token payouts. If the token balance drops below that, token deposits
  and payouts freeze instead of paying one note with another's tokens. A failed payout is claimable with
  `claim()`. A failed exit-bond refund on a token pool is claimable with `claimEth()` and cannot be claimed
  as the shielded token.
- Native ETH, unit = 1 gwei per circuit unit (values < 2^28 units). `deposit` is the ETH entrypoint.
  `depositToken` is the ERC-20 entrypoint. Each reverts on the other kind of pool.
- deposit(cm[8]) queues keccak(cm, amount) with the depositor and the time. `msg.value` is the note plus
  `depositBond` (floor `MIN_DEPOSIT_BOND`, 0.00001 ether; `setDepositBond` is timelock-only and cannot go under
  the floor). The constructor sets the floor, so the argument list is unchanged. Batches insert non-padding
  deposits in queue order. The circuit sets the inserted commitment to Poseidon2(TAG_CM, value, rho, own).
  deposit() publishes the commitment and not the opening, so a commitment nobody can open can never be proved.
  The owner can cancelDeposit and take the note and the bond back before insertion. That address cannot queue
  again until the deposit's original TTL, so a cancel cannot refresh the same slot. Once a queued deposit is
  DEPOSIT_TTL old (1 day), submitBatch refunds the note when the next deposit record does not match and tries
  the record against the following entry. The bond stays in the pool. A deposit the proof does open is still
  inserted, including one older than the TTL, and its bond is returned. clearExpiredDeposits refunds an expired
  note prefix from the head and stops at the first deposit still inside the TTL. The bond is not returned, and
  that address cannot queue again for another TTL. The note refund goes to the address that queued it (or to
  owed, then claim(), if that call fails). At most 64 deposits may sit ahead of the head, so one transaction
  can skip a full junk prefix. A fresh address can still buy a slot. It cannot do it with the refunded dust,
  and the same address cannot refill until the cooldown. An honest deposit that waited out the TTL is inserted
  if the batch opens it, and otherwise the note comes back.
- submitBatch(proof, newRoot[8], records, withdrawData) is permissionless. Checks: item count a power of two and
  <= maxBatchItems (<= 32), proof <= 120,000 bytes and proof log_n == 10 + log2(n), tree capacity, new root
  canonical, record chain recomputed (PoolRecordHasher, which also derives each withdrawal's ext from
  keccak(chainid, pool, recipient, relayer, fee)), pv = (root, newRoot, leafCount, chain), verifier accepts;
  then nullifiers unused (marks them), deposit queue order, fee <= value, per-epoch withdrawal cap. Payouts use
  a 50k-gas call and fall back to a claimable balance (claim()).
- Verifier slot: setVerifier is onlyGoverned. The deploy-time initializer wires it, then lockInit() leaves it
  to ShadrTimelock alone (14-day delay).
- Caps (timelock): maxBatchItems (power of two, <= 32), epochWithdrawCap (per day), tvlCap, exitBond.
  exitBond cannot be set below MIN_EXIT_BOND (0.00001 ether). The constructor sets that floor, which is the
  value the testnet deploy already passes to setCaps.
- Solo escape hatch: anyone can submit a batch, including a batch of one with their own proof. requestExit(nf)
  bonds a nullifier. The nullifier has to be the integer form of four canonical KoalaBear limbs (each below
  2130706433), which is the 16 bytes a spend record stores. A wider integer, or a limb >= P, can never be marked
  used: recordChain rejects it before the pool writes nullifierUsed. The wei paid is stored on that request, and
  a fulfilled request refunds that amount, so a later setCaps cannot pay the refund out of other people's
  deposits. Once a request is 1 hour old, batches that do not spend it revert for the next hour, then an
  unfulfilled request expires and its bond stays in the pool. A second requestExit is rejected while one
  request is still inside its inclusion or solo window (`ExitPending`), and for `EXIT_REQUEST_COOLDOWN`
  (12 hours) after that solo window ends (`ExitCooldown`). The cooldown is measured from the end of the window,
  not from the moment someone notices it. A fulfilled request clears it. submitBatch is not gated by the
  cooldown, so a user can still submit their own batch in that gap. Solo windows cannot be placed back to back.
  One unfulfilled request can still pause other batches for its single solo hour. That hour costs at least
  0.00001 ether, and the bond is forfeited if the request expires. Governance can raise the exit bond; it
  cannot set it back to zero.

Forge: 8 verifier tests, 1 Poseidon2 vector test, 23 native-ETH pool tests (end to end with real proofs, solo
batch, double spend stopped only by the nullifier set, replay, deposit queue, recipient/fee binding, shape
checks, value checks, timelock-only verifier swap, caps, epoch cap, claimable payouts, escape hatch, chain
matches the circuit, owner-cancel and TTL refund of a junk deposit, a deposit older than the TTL still inserts
when the proof opens it, queue cap, exit-bond floor, impossible nullifiers rejected, posted bond is what a
fulfilled exit refunds, token entrypoints rejected, junk refresh rejected and the deposit bond forfeited on
expiry). 10 ERC-20 proof tests reuse those fixtures at the same
pool address with a 6-decimal token: deposit and withdraw pay the token, a withdrawal proof funded on a second
pool cannot drain it, a deposit proof inserts on a second pool only after that pool was paid in its own asset,
solo batch, owner cancel, TTL refund, epoch and TVL caps in token units, claimable failed payout, fee-on-transfer
withdraw reverts, and the exit bond stays ETH (`claimEth` when the refund call fails). 11 adversarial tests
cover fee-on-transfer deposits, missing and trailing and short returns, a false return that does and does not
move tokens, reentrancy into `depositToken` and `requestExit`, independent 6-decimal and 18-decimal caps, queue
cap, TTL prefix refund, exit-bond floor, donations versus liability, a rebase that freezes payouts, and native
ETH rejecting `depositToken`.

## Testnet run (Robinhood testnet, chain 46630, 2026-12-15, gas price 0.01 gwei)

| contract | address | deploy tx | gas |
|---|---|---|---|
| program data | 0xe7d725219De3866645DEe409EEa7aB02BA3e9EBD | 0xf91fbf31e0c69b0518b3453b96caffd65f3d72473e2af718f8555ab8df0f56cd | 3,780,449 |
| tables data | 0xE1bFF40F42ec4bD3Daa30b94795C47a1a7b9aC9b | 0xb31d3f27d765ae34d2f1b6ecdfe0db5196c51406d9281a7ddb3925dea6e39612 | 3,335,480 |
| PoolStarkVerifier | 0xa44b5424E6435665a10073d2a6EE955B073cC908 | 0x4e7cd6fb71c4d2d984d3cd64636c6241ed4e59dbfcd63d0d43d76d13d38a2840 | 4,128,920 |
| PoolRecordHasher | 0x97Bb550B369537fE8FC5f483fDBfF60b3378eA46 | 0xf3c35e0f6422cb2706b2d9af588f828cd171a37786a71349ef2cdfd8abc9864f | 904,745 |
| ShadePoolV2 | 0xFf577cd64d543dD06A9A53fecb2231525A1fE8bF | 0x387946a617758a5f49e33dd63b6f74e61afc2788d62efc3ed9e4db4d0ece0688 | 1,469,164 |

Timelock 0x66b1B1A92b474AA5c02cea4728ADD1675c439a01; setVerifier, setCaps (32 items, 0.001 ETH per epoch,
0.001 ETH TVL, 0.00001 ETH exit bond) and lockInit done; initializer is now zero.

End-to-end: two deposits (50,000 and 60,000 gwei), a 2-deposit batch, then a 2-withdrawal batch paying the
deployer (fee 1,000 gwei each to the relayer = deployer). Pool balance after: 0, leafCount 4.

| tx | hash | gas used (total) | calldata |
|---|---|---|---|
| deposit 0 | 0xf4f6320829d6639be0809560fd5d75ccdc787eff6f3468683d91545f6b4d4fbe | 72,413 | |
| deposit 1 | 0x48e441d871b86624e99c83f6b4d75f341972607e07a087b16288acb4616f57a1 | 55,301 | |
| batch 1 (2 deposits) | 0xbda5313415f9a9b7ab7c8fdd506d3bcde12f7dcaa36efc92d4062385f87ef89e | 21,066,656 | 84,452 B |
| batch 2 (2 withdrawals) | 0xbeb730ad8d0c79bbe33d5d08eea6ea0110b1194dab8433ee951066ff11d703fd | 21,086,289 | 84,132 B |

Calldata is about 1.33M of each batch's gas (16/4 gas per byte). Record chain alone (eth_estimateGas of
PoolRecordHasher.recordChain, 2 records): about 550k including the 21k base, so about 260k per record (one
Poseidon2 permutation is about 87k gas in the current looped Yul). Local forge, execution only: verify 19.04M
(1 item), 19.34M (2), 21.48M (32).

## Gas optimisation run (2026-12-15, Robinhood testnet 46630, gas price 0.01 gwei)

Changes: raw-bytecode Poseidon2 (29.9k gas per permutation, was about 87k), Yul record chain, verifier hot paths
(unrolled extension arithmetic, halving-inversion periodic columns, packed alpha powers, per-round fold tables,
Horner opened sums), 64-coefficient final FRI polynomial, and smaller proofs: blowup 128, 22 queries, 28-bit query
grinding (about 105 proven-style bits, was 104 with blowup 64 / 28 queries / 20 bits).

Why proofs had to shrink: the testnet sequencer silently drops transactions larger than about 95 KB (a 90 KB and a
93 KB calldata transaction landed; a 100 KB one was accepted by the RPC and never mined). The 32-item proof was
101 KB, so a full batch could not be submitted. Now it is 84-86 KB (whole batch call about 90 KB).

Forge, execution only: verify 19.04M -> 8.88M (1 item), 21.48M -> 10.18M (32 items).

A fresh ShadePoolV2 was deployed. The original pool's setup is locked, and swapping its verifier through the
timelock takes 14 days. Its hasher is also immutable.

| contract | address |
|---|---|
| program data (reused) | 0xe7d725219De3866645DEe409EEa7aB02BA3e9EBD |
| tables data | 0x137Aa61750Ba76f17600A3b2FeeD285E4753B578 |
| PoolStarkVerifier | 0x4d460aFf9fFA66604eDdC47E6D037160fEc12dc9 |
| Poseidon2 code | 0xA84C5ee1F7715DC2d2B2316FE3A3162601f796b7 |
| PoolRecordHasher | 0xF58c2C5460C794EC0A6C722144f5f34E9359FB69 |
| ShadePoolV2 | 0x4467b74051CBbD1B721D6c9031f72f54E0705Ba8 |

32-item end to end: 32 deposits of 20,000 gwei, then a 32-deposit batch, then a 32-withdrawal batch. Pool balance
afterwards was 0, and leafCount was 64.

| tx | hash | gas used | calldata |
|---|---|---|---|
| batch 1 (32 deposits) | 0xfa49518657a60547940d87f4871ded7c4a700942a67caef04912c8398d348ad5 | 14,677,953 | 88,516 B |
| batch 2 (32 withdrawals) | 0x8f6a2183c09aa97579df42c8b955ea868cbf7f3a336873c2765d326b77111d17 | 15,720,951 | 89,988 B |

Per withdrawal at 32: about 491k gas, against about 10.5M per withdrawal in the first run (21.09M for a 2-item
batch). The record chain for 32 records (eth_estimateGas) is about 3.08M.

## Stylus verifier vs Solidity (local Nitro dev node, 2026-12-15)

provers/pq-pool-stylus is a no_std Rust port of the reference verifier (evm::verify). It takes the same calldata,
verifyBatch(bytes,uint256[25]), and the same proof encoding as PoolStarkVerifier.sol. It embeds the same
program.hex / tables.hex blobs and reads its layout constants from PoolStarkConsts.sol at build time. Host tests
accept the forge fixtures and reject tampering. The wasm is 97 KB (33 KB brotli). wasm-opt lowers bulk memory
because Stylus rejects the DataCount section.

Node: Docker offchainlabs/nitro-node:v3.13.0-b72783f --dev (scripts/pq/run-nitro-devnode.sh), with L1 pricing set to 0.
Scripts: scripts/pq/stylus-devnode-bench.mjs; results in provers/pq-pool-stylus/results/.

| items | proof | Solidity verify (inner call) | Stylus verify (inner call) | Solidity tx | Stylus tx |
|---|---|---|---|---|---|
| 1 | 60,613 B | 8,764,520 | 600,162 | 9,724,624 | 1,560,266 |
| 2 | 65,653 B | 8,946,232 | 609,799 | 9,992,804 | 1,656,371 |
| 32 | 84,447 B | 9,955,997 | 659,415 | 11,293,585 | 1,997,003 |

Full ShadePoolV2 on the dev node, 32 items:

| verifier | deposit batch | withdrawal batch | per withdrawal |
|---|---|---|---|
| Solidity | 14,656,816 | 15,747,581 | about 492k |
| Stylus | 5,342,412 | 6,479,881 | about 202k |

With Stylus, calldata (about 1.3M at 16 gas per byte) and the record chain (about 3.1M) now dominate.
Stylus deploy: 7.17M gas plus activation (4.73M gas plus a data fee). Init gas: 48k, or 26k when cached.

Robinhood testnet: activation still reverts on 2026-12-15 (static call on the milestone-1 program), so the Stylus
verifier is not deployed there.

## Stylus path

Stylus activations are paused chain-wide (ArbWasm.activationGas = 2^64-1). The milestone-1 Stylus program at
0x2CA829c501f13D41fA041f91C6dCF12D99243452 verifies the spike AIR. Once activations reopen:
1. rebuild the Stylus verifier for this AIR (same encoding as evm.rs; expose verifyBatch(bytes,uint256[25]) so it
   is ABI-compatible with IPoolProofVerifier), deploy and activate it (ArbWasm.activateProgram);
2. run the forge fixtures and the testnet batch proofs against it (eth_call);
3. queue ShadePoolV2.setVerifier(stylus) on ShadrTimelock, wait 14 days, execute. The pool does not change.
