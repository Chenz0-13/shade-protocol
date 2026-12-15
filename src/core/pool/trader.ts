import { ASSET_BASE, ASSET_QUOTE } from "../constants.js";
import { randomNonZeroField } from "../crypto/field.js";
import type { PublicIdentity } from "../crypto/keys.js";
import { deriveOutputRho, noteCommitment, noteNullifier, ownerAddress } from "../crypto/note.js";
import type { Groth16Proof } from "../proof/ShieldedTransferProver.js";
import type { ShieldedTransferProver } from "../proof/ShieldedTransferProver.js";
import type { OrderDraft } from "./order.js";

/** Opening of a settlement output note (enough for the operator to recompute and seal it). */
export interface NoteOpening {
  value: bigint;
  blinding: bigint;
  rho: bigint;
  ownerPub: bigint;
  assetId: bigint;
  chainHome: bigint;
}

/** What the operator asks one trader to prove after a match. */
export interface SettlementLeg {
  matchId: string;
  orderId: string;
  role: "buy" | "sell";
  root: bigint;
  leafIndex: number;
  pathElements: bigint[];
  pathIndices: number[];
  price: bigint;
  filled: bigint;
  /** Output 1: pays the counterparty. */
  payment: { value: bigint; assetId: bigint; recipient: PublicIdentity };
  /** Output 2: change back to the trader. */
  changeValue: bigint;
}

export interface LegProof {
  proof: Groth16Proof;
  publicSignals: string[];
  payment: NoteOpening;
  change: NoteOpening;
}

/**
 * Checks a settlement leg against the trader's own order before it signs anything away: the fill is inside the
 * order's size and price range, the payment asset and amount follow from (filled, price), and the change is the
 * rest of the escrow. Throws on any mismatch.
 */
export function checkLeg(order: OrderDraft, leafIndex: number, leg: SettlementLeg): void {
  if (leg.role !== order.side) throw new Error("leg side does not match the order");
  if (leg.leafIndex !== leafIndex) throw new Error("leg escrow index does not match the order");
  if (leg.filled <= 0n || leg.filled > order.amount) throw new Error("fill is outside the order size");
  if (leg.price < order.priceMin || leg.price > order.priceMax) throw new Error("fill price is outside the order range");
  const expectedPayment = order.side === "sell" ? leg.filled : leg.filled * leg.price;
  const expectedAsset = order.side === "sell" ? ASSET_BASE : ASSET_QUOTE;
  if (order.assetId !== expectedAsset || leg.payment.assetId !== expectedAsset) throw new Error("payment asset is wrong");
  if (leg.payment.value !== expectedPayment) throw new Error("payment amount does not follow from the fill");
  if (leg.changeValue !== order.value - expectedPayment) throw new Error("change does not return the rest of the escrow");
  if (leg.payment.recipient.ownerPub === order.ownerPub) throw new Error("payment goes back to the trader");
}

/**
 * Trader side of settlement: proves the spend of its own escrow note into (payment to the counterparty,
 * change to itself). The spending key stays with the trader; the operator only receives the proof and the two
 * output openings, which it needs to check and deliver the notes.
 */
export async function proveSettlementLeg(
  prover: ShieldedTransferProver,
  spendingKey: bigint,
  order: OrderDraft,
  leafIndex: number,
  leg: SettlementLeg,
): Promise<LegProof> {
  checkLeg(order, leafIndex, leg);
  if (ownerAddress(spendingKey) !== order.ownerPub) throw new Error("spending key does not own the escrow note");
  const commitment = noteCommitment({
    value: order.value,
    blinding: order.blinding,
    rho: order.rho,
    ownerPub: order.ownerPub,
    assetId: order.assetId,
    chainHome: order.chainHome,
  });
  const nullifier = noteNullifier(spendingKey, commitment, BigInt(leafIndex));
  const payment: NoteOpening = {
    value: leg.payment.value,
    blinding: randomNonZeroField(),
    rho: deriveOutputRho(nullifier, 1n),
    ownerPub: leg.payment.recipient.ownerPub,
    assetId: order.assetId,
    chainHome: order.chainHome,
  };
  const change: NoteOpening = {
    value: leg.changeValue,
    blinding: randomNonZeroField(),
    rho: deriveOutputRho(nullifier, 2n),
    ownerPub: order.ownerPub,
    assetId: order.assetId,
    chainHome: order.chainHome,
  };
  const { proof, publicSignals } = await prover.prove({
    root: leg.root,
    spendingKey,
    valueIn: order.value,
    blindingIn: order.blinding,
    rhoIn: order.rho,
    assetIn: order.assetId,
    chainHome: order.chainHome,
    pathElements: leg.pathElements,
    pathIndices: leg.pathIndices,
    withdrawAmount: 0n,
    relayerFee: 0n,
    ext: { recipientLo: 0n, recipientHi: 0n, relayerLo: 0n, relayerHi: 0n, poolLo: 0n, poolHi: 0n, chainDomain: 0n },
    out1: payment,
    out2: change,
  });
  return { proof, publicSignals, payment, change };
}
