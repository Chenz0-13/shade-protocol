# WS4 / WS5: dark-pool custody fix, agent allowance v2, agentic DeFi (design)

This is Stage A plan step P4. The order is fixed: the dark-pool custody fix first (prerequisite #10), then
allowance v2 with recipient binding (#16). Agentic DeFi is a design section only. It overlaps the parked
Sherwood-style agent vault, so nothing is built for it here.

## 1. Dark-pool custody fix (src/core/pool)

Before: orders sealed to the operator carried the trader's spending key. The operator proved both settlement
spends, so it could spend any escrow.

Now:
- **No spending key in orders.** OrderDraft no longer has a spendingKey field. The AAD is "shade.order.v2".
  sealOrder refuses a draft that carries a spending key, and openOrder refuses a plaintext that does. The operator
  still checks the escrow commitment from its opening, and the order id is now the commitment.
- **Matching.** matchOrders() returns one SettlementLeg per side: root, Merkle path, price, fill, payment
  (value, asset, counterparty identity) and change.
- **Each trader proves its own leg.** proveSettlementLeg in trader.ts first runs checkLeg against the trader's
  own order: fill within size, price within range, payment and change follow from (fill, price), and the
  payment does not go to the trader itself. Then it proves the spend. The output rho values are derived from the
  nullifier, as the circuit requires. The trader returns the proof and the two output openings.
- **Operator checks and applies.** settle(matchId, {buy, sell}) checks each leg:
  - the root is the match root;
  - nothing is withdrawn and the ext binder is zero;
  - the nullifier is unspent;
  - both openings recompute to the proven output commitments, with the planned owner, value, asset and chain;
  - the Groth16 proof verifies.

  Only if both legs pass does it insert the four outputs (sealed by the operator from the openings, so
  ciphertexts are well-formed) and spend both nullifiers. cancelMatch releases a match whose other side never
  answers.
- **Tests.** tests/darkpool.test.ts keeps every earlier assertion and adds a custody test (no spending key in
  the sealed plaintext) and a bad-leg / bad-opening / cancel test.

Still trusted, and needing your decision before any on-chain dark pool:
- **Order flow is visible.** The operator sees price, size and counterparties.
- **Settlement is not atomic on a real chain.** In this in-process engine, legs are applied only in pairs. On a
  real chain, a published honest leg could pay without being paid, so both legs need one pair-settlement
  verifier call (or an escrow contract that releases only on both). That is not built.
- **Griefing is possible.** Anyone who learns an escrow opening can reserve the order until cancelMatch, but
  cannot spend it.

## 2. Agent allowance v2 (circuits/allowance_spend.circom, src/core/agent/allowance.ts)

- **New public inputs:** payeeHash and changeCommitment, after merkleRoot, nullifierHash, amount, now and expiry.
- **Payee binding.** payeeHash = Poseidon(11, payeeLo, payeeHi, resourceHash). It is recomputed in-circuit from
  private limbs, the same pattern as extDataHash. The verifier computes it from its own address and the resource
  it charges for, so an intercepted proof cannot be redeemed by anyone else (fix for #16).
- **Change note.** The new note holds value - amount and cap - amount, with the same expiry, owner, asset and
  chain. Its rho is Poseidon(6, nullifier, 1) and its blinding is private. v1 burned the remainder.
- **Constraints:** 16,348 -> 19,780, still under the pinned pot16. The circuit is not part of npm run
  circuit:setup (unchanged).
- **Checks:**
  - unit tests: over-cap, expiry, change value/cap/rho/blinding, payee and resource binding;
  - malicious-prover: 51 private mutations rejected;
  - circomspect: no issues;
  - a one-off real Groth16 check (throwaway single-party pot15 setup): the honest proof verifies; with
    payeeHash swapped to another payee it fails, and with changeCommitment tampered it fails.
- **Open:** no on-chain allowance verifier or contract exists yet. Wiring it to x402 needs a verifier that
  derives payeeHash itself.

## 3. Agentic DeFi (WS5): design only

Goal: an agent can act for a user (pay, rebalance, DCA, LP) within limits, without holding the spending key.

- **Primitives.** Allowance notes (cap, expiry, payee-bound proofs, change notes) are the budget object. The agent
  holds a delegated allowance note, not the master key. Each action is a payee/resource-bound spend.
- **Policy.** Extend the allowance policy hash from (cap, expiry) to (cap, expiry, allowed-payee-set root,
  per-epoch cap). The payee-set root is a Merkle root of allowed contracts or resources. An in-circuit membership
  proof keeps the set private.
- **DeFi actions** (swap, LP) go through the dark pool. The agent's leg is proven like a trader's leg (section 1),
  with the allowance note as the escrow. This depends on the pair-settlement verifier from section 1.
- **Revocation.** The owner spends the allowance note back to itself (the nullifier kills it). Expiry bounds the
  damage if the owner is offline.
- **PQ.** The same STARK migration as pool v2 (WS3) applies. Allowance and dark-pool legs become AIR statements in
  the pool-v2 circuit family (P3c), not new Groth16 circuits.
- **Not built:** agent vault, on-chain allowance verifier, pair-settlement verifier, PQ AIR versions.
