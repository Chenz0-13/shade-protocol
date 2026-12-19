import { describe, expect, it } from "vitest";
import { HANDOFF, assessHandoff, handoffIds, offlineChecklist, type HandoffView } from "../scripts/pq/verify-governance-handoff.ts";

const base = (): HandoffView => ({
  chainId: 46630,
  now: HANDOFF.eta - 10,
  proposer: "0x1111111111111111111111111111111111111111",
  eta: BigInt(HANDOFF.eta),
  guardTimelock: HANDOFF.timelock,
  pqKeyBytes: 32,
  verifierApproved: true,
  governancePQLocked: false,
  governanceOssified: false,
  guardIsProposer: false,
  proofSystemPQ: false,
  operatorSignaturesPQ: false,
});

describe("governance hand-off ids", () => {
  it("recomputes the queued salt, calldata, and operation id", () => {
    const ids = handoffIds();
    expect(ids.salt).toBe(HANDOFF.salt);
    expect(ids.setProposerCalldata).toBe(HANDOFF.setProposerCalldata);
    expect(ids.operationId).toBe(HANDOFF.operationId);
  });

  it("treats the offline checklist as consistent and not a broadcast", () => {
    const before = offlineChecklist(HANDOFF.eta - 1);
    expect(before.consistent).toBe(true);
    expect(before.executable).toBe(false);
    expect(before.locked).toBe(false);
    const inside = offlineChecklist(HANDOFF.eta);
    expect(inside.executable).toBe(true);
    const last = offlineChecklist(HANDOFF.eta + HANDOFF.graceSeconds);
    expect(last.executable).toBe(true);
    const after = offlineChecklist(HANDOFF.eta + HANDOFF.graceSeconds + 1);
    expect(after.executable).toBe(false);
  });
});

describe("governance hand-off phases", () => {
  it("is queued before 29 Dec 2026 07:51:55 UTC", () => {
    const result = assessHandoff(base());
    expect(result.phase).toBe("queued");
    expect(result.consistent).toBe(true);
    expect(result.executable).toBe(false);
    expect(result.locked).toBe(false);
  });

  it("is executable from eta through the last second of the 14-day grace", () => {
    const open = assessHandoff({ ...base(), now: HANDOFF.eta });
    expect(open.phase).toBe("executable");
    expect(open.executable).toBe(true);
    const last = assessHandoff({ ...base(), now: HANDOFF.eta + HANDOFF.graceSeconds });
    expect(last.phase).toBe("executable");
  });

  it("is stale one second after the grace period if nobody executed", () => {
    const result = assessHandoff({ ...base(), now: HANDOFF.eta + HANDOFF.graceSeconds + 1 });
    expect(result.phase).toBe("stale");
    expect(result.consistent).toBe(true);
    expect(result.locked).toBe(false);
  });

  it("is executed only when the guard is proposer and the operation is cleared", () => {
    const result = assessHandoff({
      ...base(),
      now: HANDOFF.eta + 3600,
      proposer: HANDOFF.guard,
      eta: 0n,
      governancePQLocked: true,
      guardIsProposer: true,
    });
    expect(result.phase).toBe("executed");
    expect(result.locked).toBe(true);
  });

  it("rejects a status struct that disagrees with proposer", () => {
    const result = assessHandoff({ ...base(), guardIsProposer: true });
    expect(result.phase).toBe("inconsistent");
    expect(result.consistent).toBe(false);
  });

  it("rejects a wrong eta", () => {
    const result = assessHandoff({ ...base(), eta: BigInt(HANDOFF.eta) + 1n });
    expect(result.consistent).toBe(false);
  });
});
