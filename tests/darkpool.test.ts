import { beforeAll, describe, expect, it } from "vitest";
import { ASSET_BASE, ASSET_QUOTE } from "../src/core/constants.js";
import { randomNonZeroField } from "../src/core/crypto/field.js";
import { generatePrivacyKeys, type PrivacyKeys } from "../src/core/crypto/keys.js";
import { readNote } from "../src/core/notes/outgoing.js";
import { DoubleSpendError } from "../src/core/errors.js";
import { DarkPool } from "../src/core/pool/DarkPool.js";
import { openOrder, sealOrder, type OrderDraft } from "../src/core/pool/order.js";
import { checkLeg, proveSettlementLeg } from "../src/core/pool/trader.js";
import { openWithSecretKey, parseSealed } from "../src/core/crypto/encryption.js";
import { utf8 } from "../src/core/crypto/field.js";
import { asBuySell, planExecution } from "../src/core/pool/settlement.js";
import { ShieldedTransferProver } from "../src/core/proof/ShieldedTransferProver.js";

function draft(keys: PrivacyKeys, side: "buy" | "sell", amount: bigint, priceMin: bigint, priceMax: bigint): OrderDraft {
  return {
    side,
    amount,
    priceMin,
    priceMax,
    value: side === "sell" ? amount : amount * priceMax,
    blinding: randomNonZeroField(),
    rho: randomNonZeroField(),
    assetId: side === "sell" ? ASSET_BASE : ASSET_QUOTE,
    chainHome: 0n,
    ownerPub: keys.ownerPub,
    viewPublicKey: keys.viewPublicKey,
    spendPublicKey: keys.spendPublicKey,
  };
}

describe("dark pool", () => {
  let prover: ShieldedTransferProver;

  beforeAll(() => {
    prover = ShieldedTransferProver.load();
  });

  it("does not match two buys and rejects a forged order or a repeated escrow", async () => {
    const pool = DarkPool.open(prover);
    const buyA = generatePrivacyKeys();
    const buyB = generatePrivacyKeys();
    pool.submitOrder(sealOrder(pool.operatorViewPublicKey, draft(buyA, "buy", 10n, 5n, 5n)));
    pool.submitOrder(sealOrder(pool.operatorViewPublicKey, draft(buyB, "buy", 10n, 5n, 5n)));
    expect(await pool.matchOrders()).toEqual([]);
    expect(asBuySell({ side: "buy" } as Parameters<typeof asBuySell>[0], { side: "buy" } as Parameters<typeof asBuySell>[1])).toBeNull();

    const sealed = sealOrder(pool.operatorViewPublicKey, draft(buyA, "buy", 3n, 4n, 4n));
    const forged = Buffer.from(sealed);
    forged[forged.length - 1] ^= 1;
    expect(() => pool.submitOrder(forged)).toThrow();
    pool.submitOrder(sealed);
    expect(() => pool.submitOrder(sealed)).toThrow(DoubleSpendError);
  });

  it("matches one counterparty, spends nullifiers, and creates output notes", async () => {
    const pool = DarkPool.open(prover);
    const sell = generatePrivacyKeys();
    const buy = generatePrivacyKeys();
    const other = generatePrivacyKeys();
    const sellDraft = draft(sell, "sell", 4n, 5n, 7n);
    const buyDraft = draft(buy, "buy", 10n, 6n, 9n);
    const sellAt = pool.submitOrder(sealOrder(pool.operatorViewPublicKey, sellDraft));
    const buyAt = pool.submitOrder(sealOrder(pool.operatorViewPublicKey, buyDraft));
    pool.submitOrder(sealOrder(pool.operatorViewPublicKey, draft(other, "buy", 10n, 6n, 9n)));

    const matches = await pool.matchOrders();
    expect(matches).toHaveLength(1);
    const m = matches[0]!;
    // Each trader proves its own leg; the operator never holds a spending key.
    const sellLeg = await proveSettlementLeg(prover, sell.spendingKey, sellDraft, sellAt.leafIndex, m.sell);
    const buyLeg = await proveSettlementLeg(prover, buy.spendingKey, buyDraft, buyAt.leafIndex, m.buy);
    const results = [await pool.settle(m.matchId, { buy: buyLeg, sell: sellLeg })];
    expect(pool.pendingCount).toBe(1);
    expect(pool.isSpent(results[0]!.sellNullifier)).toBe(true);
    expect(pool.isSpent(results[0]!.buyNullifier)).toBe(true);
    expect(results[0]!.outputNotes.length).toBe(4);
    for (const proof of results[0]!.proofs) {
      expect(await prover.verify(proof.proof, proof.publicSignals)).toBe(true);
    }

    const notes = results[0]!.outputNotes;
    const decrypted = [
      ...notes.map((note) => {
        try {
          return { who: "sell" as const, plain: readNote(sell, note) };
        } catch {
          return { who: "buy" as const, plain: readNote(buy, note) };
        }
      }),
    ];
    const values = (who: "buy" | "sell", asset: bigint) =>
      decrypted
        .filter((item) => item.who === who && item.plain.assetId === asset)
        .map((item) => item.plain.value)
        .sort((left, right) => (left < right ? -1 : 1));
    expect(values("buy", ASSET_BASE)).toEqual([4n]);
    expect(values("sell", ASSET_QUOTE)).toEqual([24n]);
    expect(values("buy", ASSET_QUOTE)).toEqual([66n]);
    expect(values("sell", ASSET_BASE)).toEqual([0n]);

    expect(await pool.matchOrders()).toEqual([]);
    expect(() => pool.submitOrder(sealOrder(pool.operatorViewPublicKey, sellDraft))).toThrow(DoubleSpendError);
  });

  it("plans no trade when price ranges are disjoint", () => {
    const left = draft(generatePrivacyKeys(), "buy", 1n, 1n, 2n);
    const right = draft(generatePrivacyKeys(), "sell", 1n, 3n, 4n);
    const buy = { ...left, id: "b", commitment: 1n, nullifier: null, binding: 1n, leafIndex: 0, identity: left };
    const sell = { ...right, id: "s", commitment: 2n, nullifier: null, binding: 2n, leafIndex: 1, identity: right };
    expect(planExecution(buy, sell)).toBeNull();
  });

  it("custody: sealed orders carry no spending key and the operator cannot open one that does", () => {
    const pool = DarkPool.open(prover);
    const keys = generatePrivacyKeys();
    const d = draft(keys, "sell", 2n, 1n, 1n);
    const sealed = sealOrder(pool.operatorViewPublicKey, d);
    const opened = openOrder((pool as unknown as { operatorViewPrivateKey: Uint8Array }).operatorViewPrivateKey, sealed);
    expect(opened).not.toHaveProperty("spendingKey");
    const plain = Buffer.from(
      openWithSecretKey((pool as unknown as { operatorViewPrivateKey: Uint8Array }).operatorViewPrivateKey, parseSealed(sealed), utf8("shade.order.v2")),
    ).toString("utf8");
    expect(plain).not.toContain(keys.spendingKey.toString());
    expect(() => sealOrder(pool.operatorViewPublicKey, { ...d, spendingKey: keys.spendingKey } as OrderDraft)).toThrow(/spending key/);
  });

  it("traders refuse bad legs, the operator refuses legs that do not match the trade, and cancel releases orders", async () => {
    const pool = DarkPool.open(prover);
    const sell = generatePrivacyKeys();
    const buy = generatePrivacyKeys();
    const sellDraft = draft(sell, "sell", 4n, 5n, 7n);
    const buyDraft = draft(buy, "buy", 10n, 6n, 9n);
    const sellAt = pool.submitOrder(sealOrder(pool.operatorViewPublicKey, sellDraft));
    const buyAt = pool.submitOrder(sealOrder(pool.operatorViewPublicKey, buyDraft));
    const [m] = await pool.matchOrders();
    expect(m).toBeDefined();
    // Trader-side checks on the leg it is asked to prove.
    expect(() => checkLeg(sellDraft, sellAt.leafIndex, { ...m!.sell, payment: { ...m!.sell.payment, value: m!.sell.payment.value + 1n } })).toThrow();
    expect(() => checkLeg(buyDraft, buyAt.leafIndex, { ...m!.buy, price: 10n })).toThrow(/price/);
    expect(() => checkLeg(buyDraft, buyAt.leafIndex, { ...m!.buy, changeValue: 0n })).toThrow(/change/);
    expect(() => checkLeg(sellDraft, sellAt.leafIndex, m!.buy)).toThrow();
    await expect(proveSettlementLeg(prover, buy.spendingKey, sellDraft, sellAt.leafIndex, m!.sell)).rejects.toThrow(/spending key/);
    // Already matched orders are not matched again while pending.
    expect(await pool.matchOrders()).toEqual([]);

    const sellLeg = await proveSettlementLeg(prover, sell.spendingKey, sellDraft, sellAt.leafIndex, m!.sell);
    const buyLeg = await proveSettlementLeg(prover, buy.spendingKey, buyDraft, buyAt.leafIndex, m!.buy);
    // Operator-side: swapped legs, a redirected payment opening, a tampered proof.
    await expect(pool.settle(m!.matchId, { buy: sellLeg, sell: buyLeg })).rejects.toThrow();
    await expect(
      pool.settle(m!.matchId, { buy: buyLeg, sell: { ...sellLeg, payment: { ...sellLeg.payment, ownerPub: sell.ownerPub } } }),
    ).rejects.toThrow(/payment/);
    const badSignals = [...sellLeg.publicSignals];
    badSignals[3] = buyLeg.publicSignals[3]!;
    await expect(pool.settle(m!.matchId, { buy: buyLeg, sell: { ...sellLeg, publicSignals: badSignals } })).rejects.toThrow();
    expect(pool.pendingCount).toBe(2);
    expect(pool.isSpent(BigInt(sellLeg.publicSignals[1]!))).toBe(false);

    // Cancel returns both orders to the book; a fresh match settles with fresh legs.
    pool.cancelMatch(m!.matchId);
    const [m2] = await pool.matchOrders();
    expect(m2).toBeDefined();
    const s2 = await proveSettlementLeg(prover, sell.spendingKey, sellDraft, sellAt.leafIndex, m2!.sell);
    const b2 = await proveSettlementLeg(prover, buy.spendingKey, buyDraft, buyAt.leafIndex, m2!.buy);
    const res = await pool.settle(m2!.matchId, { buy: b2, sell: s2 });
    expect(pool.isSpent(res.sellNullifier)).toBe(true);
    expect(pool.pendingCount).toBe(0);
    await expect(pool.settle(m2!.matchId, { buy: b2, sell: s2 })).rejects.toThrow(/unknown match/);
  });
});
