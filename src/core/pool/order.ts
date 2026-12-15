import { ASSET_BASE, ASSET_QUOTE, MAX_VALUE, SIDE_BUY, SIDE_SELL } from "../constants.js";
import { utf8 } from "../crypto/field.js";
import { noteCommitment, orderBinding } from "../crypto/note.js";
import { openWithSecretKey, parseSealed, sealForPublicKey, serializeSealed } from "../crypto/encryption.js";
import type { PublicIdentity } from "../crypto/keys.js";
import { assertValue } from "../crypto/field.js";

/**
 * What a trader seals to the operator: order terms plus the opening of the escrow note, so the operator can
 * check the escrow commitment. It never contains the spending key (custody fix, plan WS4 prerequisite #10):
 * the trader proves its own settlement spend after a match (see trader.ts), so the operator cannot move escrows.
 */
export interface OrderDraft {
  side: "buy" | "sell";
  amount: bigint;
  priceMin: bigint;
  priceMax: bigint;
  value: bigint;
  blinding: bigint;
  rho: bigint;
  assetId: bigint;
  chainHome: bigint;
  ownerPub: bigint;
  viewPublicKey: Uint8Array;
  spendPublicKey: Uint8Array;
}

export interface OpenOrder extends OrderDraft {
  id: string;
  commitment: bigint;
  /** Unknown to the operator until the trader proves its settlement leg. */
  nullifier: bigint | null;
  binding: bigint;
  leafIndex: number;
  identity: PublicIdentity;
}

const ORDER_AAD = utf8("shade.order.v2");

export function sealOrder(operatorViewPublicKey: Uint8Array, draft: OrderDraft): Buffer {
  if ("spendingKey" in draft) throw new Error("an order must not carry the spending key");
  const plaintext = utf8(
    JSON.stringify({
      amount: draft.amount.toString(),
      assetId: draft.assetId.toString(),
      chainHome: draft.chainHome.toString(),
      blinding: draft.blinding.toString(),
      ownerPub: draft.ownerPub.toString(),
      priceMax: draft.priceMax.toString(),
      priceMin: draft.priceMin.toString(),
      rho: draft.rho.toString(),
      side: draft.side,
      spendPublicKey: Buffer.from(draft.spendPublicKey).toString("hex"),
      value: draft.value.toString(),
      viewPublicKey: Buffer.from(draft.viewPublicKey).toString("hex"),
    }),
  );
  return serializeSealed(sealForPublicKey(operatorViewPublicKey, plaintext, ORDER_AAD));
}

export function openOrder(operatorViewPrivateKey: Uint8Array, sealed: Uint8Array): OrderDraft {
  const bytes = openWithSecretKey(operatorViewPrivateKey, parseSealed(sealed), ORDER_AAD);
  const raw = JSON.parse(Buffer.from(bytes).toString("utf8")) as Record<string, unknown>;
  if ("spendingKey" in raw) throw new Error("order carries a spending key; refusing it");
  const parsed = raw as {
    amount: string;
    assetId: string;
    chainHome: string;
    blinding: string;
    ownerPub: string;
    priceMax: string;
    priceMin: string;
    rho: string;
    side: string;
    spendPublicKey: string;
    value: string;
    viewPublicKey: string;
  };
  if (parsed.side !== "buy" && parsed.side !== "sell") {
    throw new Error("order side is invalid");
  }
  return {
    side: parsed.side,
    amount: BigInt(parsed.amount),
    priceMin: BigInt(parsed.priceMin),
    priceMax: BigInt(parsed.priceMax),
    value: BigInt(parsed.value),
    blinding: BigInt(parsed.blinding),
    rho: BigInt(parsed.rho),
    assetId: BigInt(parsed.assetId),
    chainHome: BigInt(parsed.chainHome),
    ownerPub: BigInt(parsed.ownerPub),
    viewPublicKey: Buffer.from(parsed.viewPublicKey, "hex"),
    spendPublicKey: Buffer.from(parsed.spendPublicKey, "hex"),
  };
}

export function checkedOrder(draft: OrderDraft, leafIndex: number): OpenOrder {
  if (draft.side !== "buy" && draft.side !== "sell") throw new Error("order side is invalid");
  assertValue("amount", draft.amount);
  assertValue("priceMin", draft.priceMin);
  assertValue("priceMax", draft.priceMax);
  assertValue("value", draft.value);
  if (draft.amount === 0n) throw new Error("order amount must be positive");
  if (draft.priceMin <= 0n || draft.priceMin > draft.priceMax) {
    throw new Error("order price range is invalid");
  }
  const quoteEscrow = draft.amount * draft.priceMax;
  if (quoteEscrow > MAX_VALUE) throw new Error("quote escrow exceeds the value range");
  if (draft.side === "sell") {
    if (draft.assetId !== ASSET_BASE || draft.value !== draft.amount) {
      throw new Error("sell order must escrow its base amount");
    }
  } else if (draft.assetId !== ASSET_QUOTE || draft.value !== quoteEscrow) {
    throw new Error("buy order must escrow amount * max price of the quote asset");
  }
  // Ownership is proven later by the trader's settlement proof (the operator has no spending key to check).
  // A third party who learns an opening can only reserve the order until its leg times out; it cannot spend.
  const commitment = noteCommitment({
    value: draft.value,
    blinding: draft.blinding,
    rho: draft.rho,
    ownerPub: draft.ownerPub,
    assetId: draft.assetId,
    chainHome: draft.chainHome,
  });
  const side = draft.side === "buy" ? SIDE_BUY : SIDE_SELL;
  const binding = orderBinding({
    noteCommitment: commitment,
    side,
    priceMin: draft.priceMin,
    priceMax: draft.priceMax,
    amount: draft.amount,
  });
  return {
    ...draft,
    id: commitment.toString(16),
    commitment,
    nullifier: null,
    binding,
    leafIndex,
    identity: {
      ownerPub: draft.ownerPub,
      viewPublicKey: draft.viewPublicKey,
      spendPublicKey: draft.spendPublicKey,
    },
  };
}
