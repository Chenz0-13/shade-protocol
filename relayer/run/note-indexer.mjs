#!/usr/bin/env node
// Backfill the Neon note_index table from ShadePool events on Robinhood testnet (chain 46630).
// Read-only chain calls (eth_blockNumber, eth_getLogs, eth_call). Sends no transactions.
// Leaves: Deposited inserts one leaf (index in the event); each Spent inserts two output
// commitments (commitmentOut1, commitmentOut2) at the next indexes.
// Usage: node run/note-indexer.mjs [--chain 46630]
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const CHAIN_ID = 46630;
const RPC = "https://rpc.testnet.chain.robinhood.com";
const POOL = "0xd752b0950DD4ad662CFb451Dea2d07b53B047559".toLowerCase();
const SPAN = 9_000_000;
const DEP = "0x1ec55d9e15c44189f574f4c7598877f9f4db58852439702a7c97979f1e755ad0"; // Deposited(uint256,uint256,uint256,uint256)

function loadDbUrl() {
  if (process.env.DATABASE_URL) return process.env.DATABASE_URL;
  const text = readFileSync(path.join(here, "neon.env"), "utf8");
  const line = text.split(/\r?\n/).find((l) => l.startsWith("DATABASE_URL="));
  if (!line) throw new Error("DATABASE_URL not found");
  return line.slice("DATABASE_URL=".length).trim();
}

async function rpc(method, params) {
  const r = await fetch(RPC, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(60_000),
  });
  const j = await r.json();
  if (j.error) throw new Error(`${method}: ${j.error.message}`);
  return j.result;
}

const word = (hex, i) => BigInt("0x" + hex.slice(2 + 64 * i, 2 + 64 * (i + 1)));
const dec = (v) => v.toString(10);

async function main() {
  const chainIdHex = await rpc("eth_chainId", []);
  if (parseInt(chainIdHex, 16) !== CHAIN_ID) throw new Error("RPC is not chain 46630");
  const latest = parseInt(await rpc("eth_blockNumber", []), 16);
  const logs = [];
  for (let from = 0; from <= latest; from += SPAN) {
    const to = Math.min(latest, from + SPAN - 1);
    logs.push(...(await rpc("eth_getLogs", [{ address: POOL, fromBlock: "0x" + from.toString(16), toBlock: "0x" + to.toString(16) }])));
  }
  logs.sort((a, b) => parseInt(a.blockNumber, 16) - parseInt(b.blockNumber, 16) || parseInt(a.logIndex, 16) - parseInt(b.logIndex, 16));

  // topic0 for Spent(uint256,uint256,uint256,uint256,uint256,uint256), precomputed with viem keccak256
  const SPENT_TOPIC = "0x4146e87833a99a80df28fc058a79e56243cfd08268532af510ffcd9d809aa486";
  const rows = [];
  let next = 0;
  for (const l of logs) {
    const block = parseInt(l.blockNumber, 16);
    if (l.topics[0] === DEP) {
      const commitment = BigInt(l.topics[1]);
      const index = Number(word(l.data, 2));
      if (index !== next) throw new Error(`index mismatch at block ${block}: event ${index}, expected ${next}`);
      rows.push({ leaf: index, commitment: dec(commitment), block, tx: l.transactionHash });
      next += 1;
    } else if (l.topics[0] === SPENT_TOPIC) {
      for (const i of [0, 1]) {
        rows.push({ leaf: next, commitment: dec(word(l.data, i)), block, tx: l.transactionHash });
        next += 1;
      }
    }
  }
  const sel = await import("viem").then((v) => v.toFunctionSelector("nextIndex()"));
  const onchain2 = parseInt(await rpc("eth_call", [{ to: POOL, data: sel }, "latest"]), 16);

  const dbUrl = loadDbUrl();
  const host = new URL(dbUrl).hostname.replace("-pooler.", ".");
  const sql = async (query, params) => {
    const r = await fetch(`https://${host}/sql`, {
      method: "POST",
      headers: { "content-type": "application/json", "Neon-Connection-String": dbUrl },
      body: JSON.stringify({ query, params }),
      signal: AbortSignal.timeout(20_000),
    });
    if (!r.ok) throw new Error(`neon http ${r.status}`);
    return r.json();
  };
  for (const r of rows) {
    await sql(
      `INSERT INTO note_index (chain_id, pool, leaf_index, commitment, block_number, tx_hash)
       VALUES ($1, $2, $3, $4, $5, $6)
       ON CONFLICT (chain_id, pool, leaf_index) DO UPDATE SET commitment = EXCLUDED.commitment, block_number = EXCLUDED.block_number, tx_hash = EXCLUDED.tx_hash`,
      [CHAIN_ID, POOL, r.leaf, r.commitment, r.block, r.tx],
    );
  }
  const count = await sql("SELECT count(*)::int AS n FROM note_index WHERE chain_id = $1 AND pool = $2", [CHAIN_ID, POOL]);
  console.log(JSON.stringify({ chainId: CHAIN_ID, pool: POOL, latestBlock: latest, events: logs.length, leavesFromEvents: rows.length, poolNextIndex: onchain2, noteIndexRows: count.rows[0].n }));
}

main().catch((e) => {
  console.error("note indexer failed:", e instanceof Error ? e.message : String(e));
  process.exit(1);
});
