import { existsSync, readFileSync } from "node:fs";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

// Launches the TESTNET relayer. Secrets come from the environment or from
// untracked local files; nothing secret is stored in the repo.
//   RELAYER_PRIVATE_KEY   relayer key (preferred), else read from
//   RELAYER_WALLET_FILE   JSON wallet file with "privateKey" (default: the box-local testnet wallet)
//   DATABASE_URL          optional Neon Postgres URL, else read from run/neon.env
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function readEnvFile(file, name) {
  try {
    for (const line of readFileSync(file, "utf8").split(/\r?\n/)) {
      const match = line.match(new RegExp(`^${name}=(.*)$`));
      if (match) return match[1].trim().replace(/^["']|["']$/g, "");
    }
  } catch {
    // file missing
  }
  return undefined;
}

let privateKey = process.env.RELAYER_PRIVATE_KEY;
if (!privateKey) {
  const walletPath = process.env.RELAYER_WALLET_FILE ?? "/workspace/shader-testnet-wallets/relayer.json";
  if (!existsSync(walletPath)) {
    throw new Error("No RELAYER_PRIVATE_KEY and no relayer wallet file found");
  }
  privateKey = JSON.parse(readFileSync(walletPath, "utf8")).privateKey;
}
if (!/^0x[0-9a-fA-F]{64}$/.test(privateKey ?? "")) {
  throw new Error("relayer key is not a 32-byte hex key");
}

const env = {
  ...process.env,
  RELAYER_PRIVATE_KEY: privateKey,
  RELAYER_VKEY: process.env.RELAYER_VKEY ?? path.join(root, "circuits", "pinned", "verification_key.json"),
  PORT: process.env.PORT ?? "8787",
  RELAYER_FEE_WEI: process.env.RELAYER_FEE_WEI ?? "1000000000000000",
  RELAYER_FEE_WEI_99801: process.env.RELAYER_FEE_WEI_99801 ?? "2000000000000000",
  RELAYER_MAX_GAS_WEI: process.env.RELAYER_MAX_GAS_WEI ?? "20000000000",
  RELAYER_ASSUMED_GAS: process.env.RELAYER_ASSUMED_GAS ?? "10000000",
  NODE_ENV: "production",
};
if (!env.DATABASE_URL) {
  const fromFile = readEnvFile(path.join(root, "run", "neon.env"), "DATABASE_URL");
  if (fromFile) env.DATABASE_URL = fromFile;
}
delete env.RELAYER_WALLET_FILE;
delete env.TUNNEL_TOKEN;
delete env.CLOUDFLARE_TUNNEL_TOKEN;

// Do not inherit unrelated secrets if a parent shell has them.
for (const name of [
  "SMOKE_PRIVATE_KEY",
  "DEPLOYER_PRIVATE_KEY",
  "ROBINHOOD_PRIVATE_KEY",
  "ELYSIUM_PRIVATE_KEY",
  "HYPEREVM_PRIVATE_KEY",
  "BASE_PRIVATE_KEY",
  "NEAR_PRIVATE_KEY",
  "SOLANA_KEYPAIR",
]) {
  delete env[name];
}

const child = spawn(process.execPath, ["dist/relayer/index.js"], {
  cwd: root,
  env,
  stdio: "inherit",
});
child.on("exit", (code, signal) => {
  process.exit(code ?? (signal ? 1 : 0));
});
