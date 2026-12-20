/**
 * Read-only check for the ShaderPQGuard timelock hand-off.
 * Testnet only, unaudited. This file does not sign and does not send a transaction.
 *
 *   node --experimental-strip-types scripts/pq/verify-governance-handoff.ts
 *   node --experimental-strip-types scripts/pq/verify-governance-handoff.ts --offline
 */
import { encodeAbiParameters, encodeFunctionData, getAddress, keccak256, toBytes, type Address, type Hex } from "viem";
import { createPublicClient, http } from "viem";

export const HANDOFF = {
  chainId: 46630,
  rpcUrl: "https://rpc.testnet.chain.robinhood.com",
  timelock: "0x66b1B1A92b474AA5c02cea4728ADD1675c439a01",
  guard: "0x592a2a2f2C868eccf7A3641E30A018Ee3e130348",
  status: "0xb1521c3729626015FeCCEd11bf437a0BBcAA665f",
  /** 2026-12-29 07:51:55 UTC = 29 Dec 2026 5:51:55 PM AEST (UTC+10). */
  eta: 1798530715,
  graceSeconds: 14 * 24 * 60 * 60,
  operationId: "0xfe78a879341dc546a251ccd4a6818d98dde0576d915335108df80cbd7d666096",
  salt: "0xda95bfff12d5c399d2cd312b1830d2243bf61587c0d9122fe1f07143818620ee",
  setProposerCalldata: "0x1fb4a228000000000000000000000000592a2a2f2c868eccf7a3641e30a018ee3e130348",
  saltPreimage: "shader-pq-guard-handoff-1",
} as const;

const TIMELOCK = getAddress(HANDOFF.timelock);
const GUARD = getAddress(HANDOFF.guard);
const STATUS = getAddress(HANDOFF.status);

const setProposerAbi = [
  {
    type: "function",
    name: "setProposer",
    stateMutability: "nonpayable",
    inputs: [{ name: "next", type: "address" }],
    outputs: [],
  },
] as const;

const timelockAbi = [
  {
    type: "function",
    name: "proposer",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "eta",
    stateMutability: "view",
    inputs: [{ name: "id", type: "bytes32" }],
    outputs: [{ type: "uint256" }],
  },
] as const;

const guardAbi = [
  {
    type: "function",
    name: "timelock",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "pqPublicKey",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "bytes" }],
  },
] as const;

const statusAbi = [
  {
    type: "function",
    name: "report",
    stateMutability: "view",
    inputs: [],
    outputs: [
      {
        type: "tuple",
        components: [
          { name: "governancePQLocked", type: "bool" },
          { name: "governanceOssified", type: "bool" },
          { name: "guardIsProposer", type: "bool" },
          { name: "verifierApproved", type: "bool" },
          { name: "proofSystemPQ", type: "bool" },
          { name: "operatorSignaturesPQ", type: "bool" },
          { name: "guardNonce", type: "uint256" },
        ],
      },
    ],
  },
] as const;

export interface HandoffIds {
  salt: Hex;
  setProposerCalldata: Hex;
  operationId: Hex;
}

/** Recompute the salt, the setProposer calldata, and the timelock operation id. */
export function handoffIds(): HandoffIds {
  const setProposerCalldata = encodeFunctionData({
    abi: setProposerAbi,
    functionName: "setProposer",
    args: [GUARD],
  });
  const salt = keccak256(toBytes(HANDOFF.saltPreimage));
  const operationId = keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "bytes" }, { type: "bytes32" }],
      [TIMELOCK, setProposerCalldata, salt],
    ),
  );
  return { salt, setProposerCalldata, operationId };
}

export interface HandoffCheck {
  name: string;
  ok: boolean;
  detail: string;
}

export interface HandoffView {
  chainId: number;
  now: number;
  proposer: string;
  eta: bigint;
  guardTimelock: string;
  pqKeyBytes: number;
  verifierApproved: boolean;
  governancePQLocked: boolean;
  governanceOssified: boolean;
  guardIsProposer: boolean;
  proofSystemPQ: boolean;
  operatorSignaturesPQ: boolean;
}

export interface HandoffAssessment {
  phase: "queued" | "executable" | "executed" | "stale" | "inconsistent";
  consistent: boolean;
  executable: boolean;
  locked: boolean;
  checks: HandoffCheck[];
}

function same(a: string, b: string): boolean {
  return a.toLowerCase() === b.toLowerCase();
}

function check(name: string, ok: boolean, detail: string): HandoffCheck {
  return { name, ok, detail };
}

/**
 * Decide which documented phase an eth_call snapshot is in.
 * `consistent` means the snapshot matches one phase in docs/pq-governance-handoff.md.
 */
export function assessHandoff(view: HandoffView): HandoffAssessment {
  const ids = handoffIds();
  const links =
    same(view.guardTimelock, TIMELOCK) && view.verifierApproved && view.pqKeyBytes === 32;
  const proposerIsGuard = same(view.proposer, GUARD);
  const expectedLocked = (links && proposerIsGuard) || view.governanceOssified;
  const windowEnd = HANDOFF.eta + HANDOFF.graceSeconds;
  const checks: HandoffCheck[] = [
    check("chain-id", view.chainId === HANDOFF.chainId, `chain ${view.chainId}`),
    check("salt", ids.salt.toLowerCase() === HANDOFF.salt, ids.salt),
    check("calldata", ids.setProposerCalldata.toLowerCase() === HANDOFF.setProposerCalldata, ids.setProposerCalldata),
    check("operation-id", ids.operationId.toLowerCase() === HANDOFF.operationId, ids.operationId),
    check("guard-timelock", same(view.guardTimelock, TIMELOCK), view.guardTimelock),
    check("pq-key-length", view.pqKeyBytes === 32, `${view.pqKeyBytes} bytes`),
    check("verifier-approved", view.verifierApproved, String(view.verifierApproved)),
    check(
      "status-proposer",
      view.guardIsProposer === proposerIsGuard,
      `status ${view.guardIsProposer}, proposer ${view.proposer}`,
    ),
    check(
      "status-locked",
      view.governancePQLocked === expectedLocked,
      `reported ${view.governancePQLocked}, expected ${expectedLocked}`,
    ),
    check("proof-system-still-false", view.proofSystemPQ === false, String(view.proofSystemPQ)),
    check("operator-sigs-still-false", view.operatorSignaturesPQ === false, String(view.operatorSignaturesPQ)),
  ];

  let phase: HandoffAssessment["phase"] = "inconsistent";
  if (checks.every((c) => c.ok)) {
    if (proposerIsGuard && view.eta === 0n && view.governancePQLocked) phase = "executed";
    else if (!proposerIsGuard && view.eta === BigInt(HANDOFF.eta)) {
      if (view.now < HANDOFF.eta) phase = "queued";
      else if (view.now <= windowEnd) phase = "executable";
      else phase = "stale";
    }
  }
  if (phase === "inconsistent") {
    checks.push(check("phase", false, `eta ${view.eta.toString()} proposer ${view.proposer} now ${view.now}`));
  }
  return {
    phase,
    consistent: phase !== "inconsistent",
    executable: phase === "executable",
    locked: phase === "executed",
    checks,
  };
}

export function offlineChecklist(now: number): HandoffAssessment {
  const ids = handoffIds();
  const checks: HandoffCheck[] = [
    check("salt", ids.salt.toLowerCase() === HANDOFF.salt, ids.salt),
    check("calldata", ids.setProposerCalldata.toLowerCase() === HANDOFF.setProposerCalldata, ids.setProposerCalldata),
    check("operation-id", ids.operationId.toLowerCase() === HANDOFF.operationId, ids.operationId),
    check(
      "window",
      true,
      `eta ${HANDOFF.eta} through ${HANDOFF.eta + HANDOFF.graceSeconds} inclusive; now ${now}`,
    ),
  ];
  return {
    phase: "queued",
    consistent: checks.every((c) => c.ok),
    executable: now >= HANDOFF.eta && now <= HANDOFF.eta + HANDOFF.graceSeconds,
    locked: false,
    checks,
  };
}

interface ReportTuple {
  governancePQLocked: boolean;
  governanceOssified: boolean;
  guardIsProposer: boolean;
  verifierApproved: boolean;
  proofSystemPQ: boolean;
  operatorSignaturesPQ: boolean;
  guardNonce: bigint;
}

export async function readHandoff(rpcUrl: string, now: number): Promise<HandoffView> {
  const client = createPublicClient({ transport: http(rpcUrl, { timeout: 20_000 }) });
  const chainId = await client.getChainId();
  const proposer = await client.readContract({
    address: TIMELOCK,
    abi: timelockAbi,
    functionName: "proposer",
  });
  const eta = await client.readContract({
    address: TIMELOCK,
    abi: timelockAbi,
    functionName: "eta",
    args: [HANDOFF.operationId],
  });
  const guardTimelock = await client.readContract({
    address: GUARD,
    abi: guardAbi,
    functionName: "timelock",
  });
  const pqPublicKey = await client.readContract({
    address: GUARD,
    abi: guardAbi,
    functionName: "pqPublicKey",
  });
  const report = (await client.readContract({
    address: STATUS,
    abi: statusAbi,
    functionName: "report",
  })) as ReportTuple;
  return {
    chainId,
    now,
    proposer,
    eta,
    guardTimelock,
    pqKeyBytes: (pqPublicKey.length - 2) / 2,
    verifierApproved: report.verifierApproved,
    governancePQLocked: report.governancePQLocked,
    governanceOssified: report.governanceOssified,
    guardIsProposer: report.guardIsProposer,
    proofSystemPQ: report.proofSystemPQ,
    operatorSignaturesPQ: report.operatorSignaturesPQ,
  };
}

function printAssessment(assessment: HandoffAssessment): void {
  const body = {
    phase: assessment.phase,
    consistent: assessment.consistent,
    executable: assessment.executable,
    locked: assessment.locked,
    checks: assessment.checks,
  };
  process.stdout.write(`${JSON.stringify(body, null, 2)}\n`);
}

async function main(): Promise<number> {
  const offline = process.argv.includes("--offline");
  const now = Math.floor(Date.now() / 1000);
  if (offline) {
    const assessment = offlineChecklist(now);
    printAssessment(assessment);
    return assessment.consistent ? 0 : 1;
  }
  const rpcFlag = process.argv.indexOf("--rpc");
  const rpcUrl = rpcFlag >= 0 ? process.argv[rpcFlag + 1] : HANDOFF.rpcUrl;
  if (!rpcUrl) {
    process.stderr.write("missing --rpc value\n");
    return 1;
  }
  const view = await readHandoff(rpcUrl, now);
  const assessment = assessHandoff(view);
  printAssessment(assessment);
  return assessment.consistent ? 0 : 1;
}

function isDirectRun(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  return import.meta.url.endsWith(entry) || import.meta.url.endsWith(`/${entry}`);
}

if (isDirectRun()) {
  main()
    .then((code) => {
      process.exitCode = code;
    })
    .catch((err: unknown) => {
      const message = err instanceof Error ? err.message : String(err);
      process.stderr.write(`${JSON.stringify({ consistent: false, error: message })}\n`);
      process.exitCode = 1;
    });
}

export type { Address };
