-- Shader relayer TESTNET database schema (Neon Postgres).
-- Safe to re-run: every statement uses IF NOT EXISTS.
-- Apply with: psql "$DATABASE_URL" -f relayer/neon-schema.sql   (never commit DATABASE_URL)

-- Relay jobs written by the relayer (src/relayer/db.ts). Fail-open: relaying works without it.
CREATE TABLE IF NOT EXISTS relay_jobs (
  id          text PRIMARY KEY,
  chain_id    integer NOT NULL,
  pool        text,
  tx_hash     text,
  status      text NOT NULL,
  fee_wei     numeric(78,0),
  error       text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS relay_jobs_chain_created_idx ON relay_jobs (chain_id, created_at DESC);
CREATE INDEX IF NOT EXISTS relay_jobs_status_idx ON relay_jobs (status);
CREATE INDEX IF NOT EXISTS relay_jobs_tx_hash_idx ON relay_jobs (tx_hash);

-- Health check history (public and local /v1/info status codes).
CREATE TABLE IF NOT EXISTS health_checks (
  id            bigserial PRIMARY KEY,
  checked_at    timestamptz NOT NULL DEFAULT now(),
  public_status text,
  local_status  text,
  notes         text
);
CREATE INDEX IF NOT EXISTS health_checks_checked_at_idx ON health_checks (checked_at DESC);

-- Public Merkle leaves per pool, backfilled by relayer/run/note-indexer.mjs.
-- Commitments only; no note secrets.
CREATE TABLE IF NOT EXISTS note_index (
  chain_id     integer NOT NULL,
  pool         text NOT NULL,
  leaf_index   bigint NOT NULL,
  commitment   text NOT NULL,
  block_number bigint NOT NULL,
  tx_hash      text,
  PRIMARY KEY (chain_id, pool, leaf_index)
);
CREATE INDEX IF NOT EXISTS note_index_commitment_idx ON note_index (chain_id, commitment);
CREATE INDEX IF NOT EXISTS note_index_tx_hash_idx ON note_index (tx_hash);
