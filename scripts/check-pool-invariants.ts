/**
 * Read ShadePoolV2 and compare custody to tokenLiability.
 * Testnet only, unaudited. Exits non-zero when an invariant fails or the read fails.
 * A stale indexer is not an input: every figure is an eth_call or eth_getBalance.
 *
 *   node --experimental-strip-types scripts/check-pool-invariants.ts --rpc URL --pool 0x...
 */
import {
  createPublicClient,
  encodeFunctionData,
  decodeFunctionResult,
  getAddress,
  http,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";

const TREE_CAPACITY = 1n << 20n;
const ZERO = "0x0000000000000000000000000000000000000000";

const poolAbi = [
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
  {
    type: "function",
    name: "paused",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "bool" }],
  },
] as const;

const erc20Abi = [
  {
    type: "function",
    name: "balanceOf",
    stateMutability: "view",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ type: "uint256" }],
  },
] as const;

export interface Finding {
  code: string;
  detail: string;
}

export interface PoolSnapshot {
  pool: string;
  chainId: number;
  asset: string;
  unit: bigint;
  nativeBalance: bigint;
  tokenBalance: bigint;
  tokenLiability: bigint;
  pendingDeposits: bigint;
  leafCount: bigint;
  queuedNoteValue: bigint;
  queuedOpenBonds: bigint;
  /** null: this pool has no pause function. ShadePoolV2 does not. */
  paused: boolean | null;
  queueReadable: boolean;
}

export interface InvariantReport {
  ok: boolean;
  frozen: boolean;
  findings: Finding[];
}

export function evaluatePoolInvariants(s: PoolSnapshot): InvariantReport {
  const findings: Finding[] = [];
  const ethPool = s.asset.toLowerCase() === ZERO;
  let frozen = false;
  if (!s.queueReadable) {
    findings.push({
      code: "queue-unreadable",
      detail: "depositQueue could not be read, so custody was not compared to the queued notes",
    });
  }
  if (ethPool) {
    if (s.tokenLiability !== 0n) {
      findings.push({
        code: "eth-liability-nonzero",
        detail: `tokenLiability ${s.tokenLiability.toString()} on a native pool`,
      });
    }
    const need = s.queuedNoteValue + s.queuedOpenBonds;
    if (s.queueReadable && s.nativeBalance < need) {
      findings.push({
        code: "eth-shortfall",
        detail: `balance ${s.nativeBalance.toString()} < queued notes ${s.queuedNoteValue.toString()} + open bonds ${s.queuedOpenBonds.toString()}`,
      });
    }
  } else {
    if (s.tokenBalance < s.tokenLiability) {
      frozen = true;
      findings.push({
        code: "token-shortfall",
        detail: `token balance ${s.tokenBalance.toString()} < tokenLiability ${s.tokenLiability.toString()}`,
      });
    }
    if (s.queueReadable && s.nativeBalance < s.queuedOpenBonds) {
      findings.push({
        code: "deposit-bond-shortfall",
        detail: `ETH balance ${s.nativeBalance.toString()} < open deposit bonds ${s.queuedOpenBonds.toString()}`,
      });
    }
  }
  if (s.leafCount > TREE_CAPACITY) {
    findings.push({
      code: "tree-overflow",
      detail: `leafCount ${s.leafCount.toString()} > ${TREE_CAPACITY.toString()}`,
    });
  }
  if (s.paused === true) {
    findings.push({ code: "paused", detail: "paused() returned true" });
  }
  return { ok: findings.length === 0, frozen, findings };
}

export interface PoolCaller {
  chainId: number;
  call(to: Address, data: Hex): Promise<Hex>;
  getBalance(to: Address): Promise<bigint>;
}

function callView<T>(caller: PoolCaller, to: Address, abi: typeof poolAbi | typeof erc20Abi, functionName: string, args?: readonly unknown[]): Promise<T> {
  const data = encodeFunctionData({
    abi,
    functionName,
    args,
  } as unknown as Parameters<typeof encodeFunctionData>[0]);
  return caller.call(to, data).then((raw) =>
    decodeFunctionResult({
      abi,
      functionName,
      data: raw,
    } as unknown as Parameters<typeof decodeFunctionResult>[0]) as T,
  );
}

/** Read one deployment. `paused()` reverting is recorded as null, not as a failed read. */
export async function readPoolSnapshot(caller: PoolCaller, pool: Address): Promise<PoolSnapshot> {
  const asset = await callView<Address>(caller, pool, poolAbi, "asset");
  const unit = await callView<bigint>(caller, pool, poolAbi, "unit");
  const tokenLiability = await callView<bigint>(caller, pool, poolAbi, "tokenLiability");
  const pendingDeposits = await callView<bigint>(caller, pool, poolAbi, "pendingDeposits");
  const leafCount = await callView<bigint>(caller, pool, poolAbi, "leafCount");
  const depositHead = await callView<bigint>(caller, pool, poolAbi, "depositHead");
  const nativeBalance = await caller.getBalance(pool);
  const ethPool = asset.toLowerCase() === ZERO;
  const tokenBalance = ethPool
    ? nativeBalance
    : await callView<bigint>(caller, asset, erc20Abi, "balanceOf", [pool]);

  let queuedNoteValue = 0n;
  let queuedOpenBonds = 0n;
  let queueReadable = true;
  try {
    for (let i = 0n; i < pendingDeposits; i++) {
      // viem decodes this getter as a positional tuple: owner, amount, queuedAt, open, bond, commitment.
      const row = await callView<readonly [Address, bigint, bigint, boolean, bigint, Hex]>(
        caller,
        pool,
        poolAbi,
        "depositQueue",
        [depositHead + i],
      );
      if (!row[3]) continue;
      queuedNoteValue += row[1] * unit;
      queuedOpenBonds += row[4];
    }
  } catch {
    queueReadable = false;
    queuedNoteValue = 0n;
    queuedOpenBonds = 0n;
  }

  let paused: boolean | null = null;
  try {
    paused = await callView<boolean>(caller, pool, poolAbi, "paused");
  } catch {
    paused = null;
  }

  return {
    pool,
    chainId: caller.chainId,
    asset,
    unit,
    nativeBalance,
    tokenBalance,
    tokenLiability,
    pendingDeposits,
    leafCount,
    queuedNoteValue,
    queuedOpenBonds,
    paused,
    queueReadable,
  };
}

function stringify(value: unknown): unknown {
  if (typeof value === "bigint") return value.toString();
  if (Array.isArray(value)) return value.map(stringify);
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value)) out[k] = stringify(v);
    return out;
  }
  return value;
}

export function alertJson(snapshot: PoolSnapshot, report: InvariantReport): string {
  return JSON.stringify(
    stringify({
      ok: report.ok,
      frozen: report.frozen,
      paused: snapshot.paused,
      chainId: snapshot.chainId,
      pool: snapshot.pool,
      findings: report.findings,
      snapshot,
    }),
    null,
    2,
  );
}

export function callerFromClient(client: PublicClient, chainId: number): PoolCaller {
  return {
    chainId,
    call(to, data) {
      return client.call({ to, data }).then((res) => {
        if (!res.data) throw new Error(`empty eth_call to ${to}`);
        return res.data;
      });
    },
    getBalance(to) {
      return client.getBalance({ address: to });
    },
  };
}

function arg(flag: string): string | undefined {
  const i = process.argv.indexOf(flag);
  if (i < 0) return undefined;
  return process.argv[i + 1];
}

async function main(): Promise<number> {
  const rpcUrl = arg("--rpc");
  const poolArg = arg("--pool");
  if (!rpcUrl || !poolArg) {
    process.stderr.write("usage: check-pool-invariants.ts --rpc URL --pool 0x...\n");
    return 2;
  }
  const pool = getAddress(poolArg);
  const client = createPublicClient({ transport: http(rpcUrl, { timeout: 20_000 }) });
  const chainId = await client.getChainId();
  const snapshot = await readPoolSnapshot(callerFromClient(client, chainId), pool);
  const report = evaluatePoolInvariants(snapshot);
  process.stdout.write(`${alertJson(snapshot, report)}\n`);
  return report.ok ? 0 : 1;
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
      process.stderr.write(`${JSON.stringify({ ok: false, error: message })}\n`);
      process.exitCode = 2;
    });
}
