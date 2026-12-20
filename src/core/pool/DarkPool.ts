import { ASSET_BASE, ASSET_QUOTE, TREE_DEPTH } from "../constants.js";
import { DoubleSpendError } from "../errors.js";
import { noteCommitment } from "../crypto/note.js";
import { generateCurveKeyPair } from "../crypto/stealth.js";
import { NullifierSet } from "../crypto/NullifierSet.js";
import type { MatchResult, ShieldedNote } from "../crypto/primitives.js";
import { MerkleTree } from "../merkle/MerkleTree.js";
import { extDataHash } from "../proof/extData.js";
import { ShieldedTransferProver } from "../proof/ShieldedTransferProver.js";
import { checkedOrder, openOrder, type OpenOrder, type OrderDraft } from "./order.js";
import { asBuySell, createOutputNote, planExecution, type ExecutionPlan, type OutputNote } from "./settlement.js";
import type { LegProof, NoteOpening, SettlementLeg } from "./trader.js";

export interface PendingMatch {
  matchId: string;
  buy: SettlementLeg;
  sell: SettlementLeg;
}

interface MatchState {
  buy: OpenOrder;
  sell: OpenOrder;
  plan: ExecutionPlan;
  root: bigint;
}

const ZERO_EXT = { recipientLo: 0n, recipientHi: 0n, relayerLo: 0n, relayerHi: 0n, poolLo: 0n, poolHi: 0n, chainDomain: 0n };

/**
 * Experimental R&D. Not part of the core audit target. See docs/architecture-tiers.md.
 *
 * Operator matching engine (devnet).
 *
 * Orders are sealed to the operator view key and carry the order terms and the escrow note opening, but never
 * the spending key. The operator checks the escrow commitment, matches orders, and hands each side a settlement
 * leg. Each trader proves its own spend (trader.ts: proveSettlementLeg) into a payment to the counterparty and
 * change to itself. The operator checks both proofs and both output openings against the match, then inserts
 * the outputs and spends both nullifiers together. Neither leg is applied alone; cancelMatch releases a match
 * whose other side never answers.
 *
 * Still trusted: the operator sees order terms (price, size, counterparties), so it is not a blind mempool. On a
 * real chain both legs must be verified in one transaction (a pair-settlement verifier), or a published honest
 * leg could pay without being paid. That is follow-up work, not done here.
 */
export class DarkPool {
  private readonly orders = new Map<string, OpenOrder>();
  private readonly matched = new Set<string>();
  private readonly pending = new Map<string, MatchState>();
  private readonly commitments = new Set<string>();
  private readonly roots = new Set<string>();
  private nextMatch = 0;

  private constructor(
    private readonly prover: ShieldedTransferProver,
    private readonly tree: MerkleTree,
    private readonly nullifiers: NullifierSet,
    private readonly operatorViewPrivateKey: Uint8Array,
    readonly operatorViewPublicKey: Uint8Array,
  ) {
    this.roots.add(tree.root().toString());
  }

  static open(prover: ShieldedTransferProver, depth: number = TREE_DEPTH): DarkPool {
    const operator = generateCurveKeyPair();
    return new DarkPool(prover, MerkleTree.empty(depth), new NullifierSet(), operator.secretKey, operator.publicKey);
  }

  get root(): bigint {
    return this.tree.root();
  }

  /** Orders not yet settled (open or in a pending match). */
  get pendingCount(): number {
    return this.orders.size;
  }

  isSpent(nullifier: bigint): boolean {
    return this.nullifiers.isSpent(nullifier);
  }

  submitOrder(sealed: Uint8Array): { orderId: string; leafIndex: number } {
    const draft = openOrder(this.operatorViewPrivateKey, sealed);
    const leafIndex = this.tree.size;
    const order = checkedOrder(draft, leafIndex);
    const commitmentKey = order.commitment.toString();
    if (this.commitments.has(commitmentKey)) throw new DoubleSpendError();
    const inserted = this.tree.insert(order.commitment);
    if (inserted !== leafIndex) throw new Error("commitment index drifted");
    this.roots.add(this.tree.root().toString());
    this.orders.set(order.id, order);
    this.commitments.add(commitmentKey);
    return { orderId: order.id, leafIndex };
  }

  /** Pairs open orders and returns one settlement leg per side. Matched orders are held until settle/cancel. */
  async matchOrders(): Promise<PendingMatch[]> {
    const open = [...this.orders.values()].filter((o) => !this.matched.has(o.id));
    const out: PendingMatch[] = [];
    const root = this.tree.root();
    for (let i = 0; i < open.length; i += 1) {
      const left = open[i]!;
      if (this.matched.has(left.id)) continue;
      for (let j = i + 1; j < open.length; j += 1) {
        const right = open[j]!;
        if (this.matched.has(right.id)) continue;
        const pair = asBuySell(left, right);
        if (!pair) continue;
        const plan = planExecution(pair.buy, pair.sell);
        if (!plan) continue;
        const matchId = `m${this.nextMatch++}`;
        this.pending.set(matchId, { buy: pair.buy, sell: pair.sell, plan, root });
        this.matched.add(pair.buy.id);
        this.matched.add(pair.sell.id);
        out.push({ matchId, buy: this.leg(matchId, pair.buy, pair.sell, plan, root), sell: this.leg(matchId, pair.sell, pair.buy, plan, root) });
        break;
      }
    }
    return out;
  }

  private leg(matchId: string, own: OpenOrder, other: OpenOrder, plan: ExecutionPlan, root: bigint): SettlementLeg {
    const path = this.tree.getProof(own.leafIndex);
    const sell = own.side === "sell";
    return {
      matchId,
      orderId: own.id,
      role: own.side,
      root,
      leafIndex: own.leafIndex,
      pathElements: path.pathElements,
      pathIndices: path.pathIndices,
      price: plan.price,
      filled: plan.filled,
      payment: { value: sell ? plan.filled : plan.quotePaid, assetId: sell ? ASSET_BASE : ASSET_QUOTE, recipient: other.identity },
      changeValue: sell ? plan.sellerChange : plan.buyerChange,
    };
  }

  /** Releases a pending match (e.g. one side never proved); both orders return to the book. */
  cancelMatch(matchId: string): void {
    const m = this.pending.get(matchId);
    if (!m) throw new Error("unknown match");
    this.pending.delete(matchId);
    this.matched.delete(m.buy.id);
    this.matched.delete(m.sell.id);
  }

  /** Applies a match once both traders' legs check out; nothing is applied if either leg fails. */
  async settle(matchId: string, legs: { buy: LegProof; sell: LegProof }): Promise<MatchResult> {
    const m = this.pending.get(matchId);
    if (!m) throw new Error("unknown match");
    const sellN = await this.checkLeg(m, m.sell, m.buy, legs.sell, m.plan.filled, m.plan.sellerChange);
    const buyN = await this.checkLeg(m, m.buy, m.sell, legs.buy, m.plan.quotePaid, m.plan.buyerChange);
    if (sellN === buyN) throw new DoubleSpendError();

    const outputs: OutputNote[] = [
      this.deliver(legs.sell.payment, m.buy, "base fill"),
      this.deliver(legs.sell.change, m.sell, "base change"),
      this.deliver(legs.buy.payment, m.sell, "quote fill"),
      this.deliver(legs.buy.change, m.buy, "quote change"),
    ];
    const notes: ShieldedNote[] = outputs.map((output) => toShieldedNote(output, this.tree.insert(output.commitment)));
    this.roots.add(this.tree.root().toString());
    this.nullifiers.spend(sellN);
    this.nullifiers.spend(buyN);
    this.pending.delete(matchId);
    for (const o of [m.buy, m.sell]) {
      this.matched.delete(o.id);
      this.orders.delete(o.id);
    }
    return {
      buyNullifier: buyN,
      sellNullifier: sellN,
      proofs: [
        { proof: legs.sell.proof, publicSignals: legs.sell.publicSignals },
        { proof: legs.buy.proof, publicSignals: legs.buy.publicSignals },
      ],
      outputNotes: notes,
    };
  }

  private async checkLeg(m: MatchState, own: OpenOrder, other: OpenOrder, leg: LegProof, pay: bigint, change: bigint): Promise<bigint> {
    const ps = leg.publicSignals;
    if (ps.length !== 7) throw new Error("settlement proof has the wrong public signals");
    if (ps[0] !== m.root.toString() || !this.roots.has(ps[0])) throw new Error("settlement proof uses an unknown root");
    if (ps[4] !== "0" || ps[5] !== "0") throw new Error("settlement proof withdraws value");
    if (ps[6] !== extDataHash(ZERO_EXT, 0n, 0n).toString()) throw new Error("settlement proof binds external data");
    const nullifier = BigInt(ps[1]!);
    if (this.nullifiers.isSpent(nullifier)) throw new DoubleSpendError();
    const want = (o: NoteOpening, ownerPub: bigint, value: bigint, sig: string | undefined, what: string) => {
      if (o.ownerPub !== ownerPub || o.value !== value || o.assetId !== own.assetId || o.chainHome !== own.chainHome) {
        throw new Error(`settlement ${what} does not match the trade`);
      }
      if (noteCommitment(o).toString() !== sig) throw new Error(`settlement ${what} is not the proven output`);
    };
    want(leg.payment, other.ownerPub, pay, ps[2], "payment");
    want(leg.change, own.ownerPub, change, ps[3], "change");
    if (!(await this.prover.verify(leg.proof, ps))) throw new Error(`${own.side} settlement proof failed verification`);
    return nullifier;
  }

  private deliver(o: NoteOpening, to: OpenOrder, memo: string): OutputNote {
    return createOutputNote({ value: o.value, assetId: o.assetId, recipient: to.identity, memo, rho: o.rho, blinding: o.blinding, chainHome: o.chainHome });
  }
}

function toShieldedNote(note: OutputNote, leafIndex: number): ShieldedNote {
  return {
    commitment: note.commitment,
    nullifier: null,
    encryptedValue: note.encryptedValue,
    stealthAddress: note.stealthAddress,
    assetId: note.assetId,
    leafIndex,
  };
}

export type { OrderDraft };
