import { encodeFunctionData, encodeFunctionResult, type Address, type Hex } from "viem";
import { describe, expect, it } from "vitest";
import {
  alertJson,
  evaluatePoolInvariants,
  readPoolSnapshot,
  type PoolCaller,
  type PoolSnapshot,
} from "../scripts/check-pool-invariants.ts";

const POOL = "0x4467b74051CBbD1B721D6c9031f72f54E0705Ba8" as Address;
const TOKEN = "0x1111111111111111111111111111111111111111" as Address;
const ZERO = "0x0000000000000000000000000000000000000000" as Address;

function snap(over: Partial<PoolSnapshot> = {}): PoolSnapshot {
  return {
    pool: POOL,
    chainId: 46630,
    asset: ZERO,
    unit: 1_000_000_000n,
    nativeBalance: 50_000n * 1_000_000_000n,
    tokenBalance: 50_000n * 1_000_000_000n,
    tokenLiability: 0n,
    pendingDeposits: 1n,
    leafCount: 4n,
    queuedNoteValue: 50_000n * 1_000_000_000n,
    queuedOpenBonds: 10_000_000_000_000n,
    paused: null,
    queueReadable: true,
    ...over,
  };
}

describe("pool invariant evaluation", () => {
  it("accepts a native pool whose balance covers queued notes and open bonds", () => {
    const snapshot = snap({ nativeBalance: snap().queuedNoteValue + snap().queuedOpenBonds });
    const report = evaluatePoolInvariants(snapshot);
    expect(report.ok).toBe(true);
    expect(report.frozen).toBe(false);
    expect(report.findings).toEqual([]);
  });

  it("alerts when native balance is below queued notes", () => {
    const report = evaluatePoolInvariants(snap({ nativeBalance: 1n }));
    expect(report.ok).toBe(false);
    expect(report.findings.map((f) => f.code)).toContain("eth-shortfall");
    const body = JSON.parse(alertJson(snap({ nativeBalance: 1n }), report)) as { ok: boolean; findings: { code: string }[] };
    expect(body.ok).toBe(false);
    expect(body.findings[0]?.code).toBe("eth-shortfall");
  });

  it("alerts when a native pool reports tokenLiability", () => {
    const report = evaluatePoolInvariants(snap({ tokenLiability: 1n }));
    expect(report.findings.map((f) => f.code)).toContain("eth-liability-nonzero");
  });

  it("freezes and alerts when an ERC-20 balance is under tokenLiability", () => {
    const snapshot = snap({
      asset: TOKEN,
      tokenBalance: 10n,
      tokenLiability: 11n,
      nativeBalance: snap().queuedOpenBonds,
    });
    const report = evaluatePoolInvariants(snapshot);
    expect(report.ok).toBe(false);
    expect(report.frozen).toBe(true);
    expect(report.findings.map((f) => f.code)).toEqual(["token-shortfall"]);
  });

  it("alerts when deposit-bond ETH is missing on a token pool", () => {
    const report = evaluatePoolInvariants(
      snap({
        asset: TOKEN,
        tokenBalance: 100n,
        tokenLiability: 100n,
        nativeBalance: 0n,
        queuedOpenBonds: 1n,
      }),
    );
    expect(report.findings.map((f) => f.code)).toContain("deposit-bond-shortfall");
  });

  it("alerts on an unreadable queue, a paused flag, and an over-capacity tree", () => {
    const report = evaluatePoolInvariants(
      snap({ queueReadable: false, paused: true, leafCount: (1n << 20n) + 1n, nativeBalance: 0n }),
    );
    const codes = report.findings.map((f) => f.code);
    expect(codes).toContain("queue-unreadable");
    expect(codes).toContain("paused");
    expect(codes).toContain("tree-overflow");
    expect(codes).not.toContain("eth-shortfall");
  });

  it("records a missing pause function as null and does not alert on it", () => {
    const report = evaluatePoolInvariants(snap({ paused: null, nativeBalance: snap().queuedNoteValue + snap().queuedOpenBonds }));
    expect(report.ok).toBe(true);
  });
});

const readAbi = [
  { type: "function", name: "asset", stateMutability: "view", inputs: [], outputs: [{ type: "address" }] },
  { type: "function", name: "unit", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "tokenLiability", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "pendingDeposits", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "leafCount", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "depositHead", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  {
    type: "function",
    name: "depositQueue",
    stateMutability: "view",
    inputs: [{ name: "", type: "uint256" }],
    outputs: [
      { name: "owner", type: "address" },
      { name: "amount", type: "uint96" },
      { name: "queuedAt", type: "uint64" },
      { name: "open", type: "bool" },
      { name: "bond", type: "uint256" },
      { name: "commitment", type: "bytes32" },
    ],
  },
  { type: "function", name: "paused", stateMutability: "view", inputs: [], outputs: [{ type: "bool" }] },
] as const;

function selector(name: (typeof readAbi)[number]["name"]): string {
  const data =
    name === "depositQueue"
      ? encodeFunctionData({ abi: readAbi, functionName: name, args: [0n] })
      : encodeFunctionData({ abi: readAbi, functionName: name });
  return data.slice(0, 10);
}

describe("pool snapshot reads", () => {
  it("decodes asset, liability, queue rows, and a reverting pause", async () => {
    const unit = 1_000_000_000n;
    const amount = 7n;
    const bond = 10_000_000_000_000n;
    const responses = new Map<string, Hex>();
    const put = (name: (typeof readAbi)[number]["name"], data: Hex) => {
      responses.set(selector(name), data);
    };
    put("asset", encodeFunctionResult({ abi: readAbi, functionName: "asset", result: ZERO }));
    put("unit", encodeFunctionResult({ abi: readAbi, functionName: "unit", result: unit }));
    put("tokenLiability", encodeFunctionResult({ abi: readAbi, functionName: "tokenLiability", result: 0n }));
    put("pendingDeposits", encodeFunctionResult({ abi: readAbi, functionName: "pendingDeposits", result: 1n }));
    put("leafCount", encodeFunctionResult({ abi: readAbi, functionName: "leafCount", result: 2n }));
    put("depositHead", encodeFunctionResult({ abi: readAbi, functionName: "depositHead", result: 0n }));
    put(
      "depositQueue",
      encodeFunctionResult({
        abi: readAbi,
        functionName: "depositQueue",
        result: [POOL, amount, 1n, true, bond, `0x${"11".repeat(32)}`],
      }),
    );

    const caller: PoolCaller = {
      chainId: 46630,
      async call(_to, data) {
        const head = data.slice(0, 10);
        if (head === selector("paused")) throw new Error("revert");
        const raw = responses.get(head);
        if (!raw) throw new Error(`unexpected ${head}`);
        return raw;
      },
      async getBalance() {
        return amount * unit + bond;
      },
    };

    const snapshot = await readPoolSnapshot(caller, POOL);
    expect(snapshot.paused).toBeNull();
    expect(snapshot.pendingDeposits).toBe(1n);
    expect(snapshot.leafCount).toBe(2n);
    expect(snapshot.queuedNoteValue).toBe(amount * unit);
    expect(snapshot.queuedOpenBonds).toBe(bond);
    expect(snapshot.queueReadable).toBe(true);
    expect(evaluatePoolInvariants(snapshot).ok).toBe(true);
  });
});
