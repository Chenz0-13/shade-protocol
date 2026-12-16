/**
 * Optional Neon Postgres logging for relay jobs. Fail-open: if DATABASE_URL is missing,
 * malformed, or Neon is unreachable, every call is a silent no-op and relaying continues.
 * Uses Neon's HTTP SQL endpoint over fetch, so no extra dependency is needed.
 * Never logs the connection string.
 */

export interface RelayJobRow {
  id: string;
  chainId: number;
  pool: string;
  txHash: string;
  status: string;
  feeWei: bigint;
}

export interface RelayJobStore {
  readonly enabled: boolean;
  record(job: RelayJobRow): void;
  update(id: string, status: string, error?: string | null): void;
}

const TIMEOUT_MS = 5_000;

type Query = (sql: string, params: unknown[]) => Promise<void>;

export function neonHttpQuery(databaseUrl: string, fetchImpl: typeof fetch = fetch): Query | null {
  let endpoint: string;
  try {
    const url = new URL(databaseUrl);
    if (url.protocol !== "postgres:" && url.protocol !== "postgresql:") return null;
    // The HTTP endpoint lives on the direct host, not the pooled one.
    const host = url.hostname.replace("-pooler.", ".");
    endpoint = `https://${host}/sql`;
  } catch {
    return null;
  }
  return async (sql, params) => {
    const response = await fetchImpl(endpoint, {
      method: "POST",
      headers: { "content-type": "application/json", "Neon-Connection-String": databaseUrl },
      body: JSON.stringify({ query: sql, params }),
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    if (!response.ok) throw new Error(`neon http ${response.status}`);
    await response.arrayBuffer();
  };
}

export function createRelayJobStore(
  databaseUrl: string | undefined = process.env.DATABASE_URL,
  log: (message: string) => void = (message) => process.stderr.write(`${JSON.stringify({ time: new Date().toISOString(), db: message })}\n`),
  fetchImpl: typeof fetch = fetch,
): RelayJobStore {
  const query = databaseUrl ? neonHttpQuery(databaseUrl, fetchImpl) : null;
  if (!query) {
    return { enabled: false, record: () => undefined, update: () => undefined };
  }
  let warned = false;
  const safe = (work: () => Promise<void>): void => {
    void work().catch(() => {
      if (!warned) {
        warned = true;
        log("neon write failed; relaying continues without database logging");
      }
    });
  };
  // Keep updates ordered after the insert for the same job.
  let chain: Promise<void> = Promise.resolve();
  const enqueue = (work: () => Promise<void>): void => {
    chain = chain.then(work, work);
    safe(() => chain);
  };
  return {
    enabled: true,
    record(job) {
      enqueue(() =>
        query(
          `INSERT INTO relay_jobs (id, chain_id, pool, tx_hash, status, fee_wei)
           VALUES ($1, $2, $3, $4, $5, $6)
           ON CONFLICT (id) DO UPDATE SET status = EXCLUDED.status, tx_hash = EXCLUDED.tx_hash, updated_at = now()`,
          [job.id, job.chainId, job.pool.toLowerCase(), job.txHash, job.status, job.feeWei.toString()],
        ),
      );
    },
    update(id, status, error = null) {
      enqueue(() =>
        query(`UPDATE relay_jobs SET status = $2, error = $3, updated_at = now() WHERE id = $1`, [id, status, error]),
      );
    },
  };
}
