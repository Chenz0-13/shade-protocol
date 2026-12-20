// Deploys the pool-v2 stack (data contracts, PoolStarkVerifier, PoolRecordHasher, ShadePoolV2) on Robinhood testnet
// (46630) and runs a real end-to-end batch. Testnet only. The key is loaded in-process and never printed.
//   node deploy-pq-pool-v2.mjs deploy
//   node deploy-pq-pool-v2.mjs e2e <fixture_dir>
import { ethers } from "ethers";
import { readFileSync, writeFileSync, existsSync } from "node:fs";

const RPC = "https://rpc.testnet.chain.robinhood.com";
const FLOOR = ethers.parseEther("0.001");
const TIMELOCK = "0x66b1B1A92b474AA5c02cea4728ADD1675c439a01";
const UNIT = 1_000_000_000n; // 1 gwei per pool unit
const REPO = "/workspace/shadr-contracts/repo";
const FX = REPO + "/contracts/evm/test/fixtures/pq-pool";
const OUT = REPO + "/contracts/evm/out";
// DEPLOY_OUT: record file (resumable). SHARE_FROM: another record whose data contracts / verifier / p2code / hasher are reused
// (only the steps listed in SHARE_KEYS are copied, so a fresh pool can share an already deployed verifier and hasher).
const OUTF = process.env.DEPLOY_OUT || "/workspace/shader-pq/p3/results/s5-pool-v2-deploy.json";
const SHARE_KEYS = (process.env.SHARE_KEYS || "programData,tablesData,verifier,p2code,hasher").split(",");
const provider = new ethers.JsonRpcProvider(RPC, 46630, { staticNetwork: true, batchMaxCount: 1 });
const wallet = new ethers.Wallet(JSON.parse(readFileSync("/workspace/shader-testnet-wallets/evm.json", "utf8")).privateKey, provider);
const out = existsSync(OUTF) ? JSON.parse(readFileSync(OUTF, "utf8")) : {};
const save = () => writeFileSync(OUTF, JSON.stringify(out, null, 2));
if ((await provider.getNetwork()).chainId !== 46630n) throw new Error("not 46630");
out.deployer = wallet.address;
if (process.env.SHARE_FROM) {
  const src = JSON.parse(readFileSync(process.env.SHARE_FROM, "utf8"));
  out.tx = out.tx || {};
  out.sharedFrom = process.env.SHARE_FROM;
  for (const k of SHARE_KEYS) if (src.tx && src.tx[k] && !out.tx[k]) out.tx[k] = { ...src.tx[k], shared: true };
}
const art = (f, c) => JSON.parse(readFileSync(OUT + "/" + f + "/" + c + ".json", "utf8"));
const nz = (hex) => { const b = Buffer.from(hex.replace(/^0x/, ""), "hex"); const n = b.filter((x) => x).length; return { bytes: b.length, nonzero: n }; };

async function send(label, tx) {
  const fd = await provider.getFeeData();
  const price = fd.maxFeePerGas ?? fd.gasPrice;
  const est = await provider.estimateGas({ ...tx, from: wallet.address });
  const bal = await provider.getBalance(wallet.address);
  const cost = ((est * 12n) / 10n) * price + (tx.value ?? 0n);
  if (bal - cost < FLOOR) {
    out.stopped = { label, balance: ethers.formatEther(bal), estGas: est.toString(), worstCost: ethers.formatEther(cost) };
    save();
    throw new Error("STOP: " + label + " would leave < 0.001 ETH (balance " + ethers.formatEther(bal) + ", worst cost " + ethers.formatEther(cost) + ")");
  }
  const t = await wallet.sendTransaction({ ...tx, gasLimit: (est * 12n) / 10n });
  const rc = await t.wait();
  if (rc.status !== 1) throw new Error(label + " reverted " + t.hash);
  const r = { tx: t.hash, gasUsed: rc.gasUsed.toString(), effGasPrice: rc.gasPrice.toString(), feeEth: ethers.formatEther(rc.gasUsed * rc.gasPrice), estGas: est.toString(), block: rc.blockNumber };
  if (rc.contractAddress) r.address = rc.contractAddress;
  if (tx.data) r.calldata = nz(tx.data);
  console.log(label, JSON.stringify(r));
  return r;
}
const dataInit = (hex) => { const rt = Buffer.from(hex.trim(), "hex"); const L = rt.length; return "0x61" + L.toString(16).padStart(4, "0") + "80600c6000396000f3" + rt.toString("hex"); };
const mode = process.argv[2];
out.tx = out.tx || {};
const step = async (k, f) => { if (!out.tx[k]) { out.tx[k] = await f(); save(); } return out.tx[k]; };

if (mode === "deploy") {
  const prog = await step("programData", () => send("programData", { data: dataInit(readFileSync(FX + "/program.hex", "utf8")) }));
  const tab = await step("tablesData", () => send("tablesData", { data: dataInit(readFileSync(FX + "/tables.hex", "utf8")) }));
  const coder = ethers.AbiCoder.defaultAbiCoder();
  const va = art("PoolStarkVerifier.sol", "PoolStarkVerifier");
  const ver = await step("verifier", () => send("verifier", { data: va.bytecode.object + coder.encode(["address", "address"], [prog.address, tab.address]).slice(2) }));
  const ha = art("PoolRecordHasher.sol", "PoolRecordHasher");
  // raw-bytecode Poseidon2 permutation (pinned by PoolPoseidon2Code.CODEHASH in the hasher constructor)
  const p2 = await step("p2code", () => send("p2code", { data: dataInit(readFileSync(FX + "/p2code.hex", "utf8")) }));
  const hs = await step("hasher", () => send("hasher", { data: ha.bytecode.object + coder.encode(["address"], [p2.address]).slice(2) }));
  const empty = readFileSync(FX + "/pool2/empty_root.txt", "utf8").trim();
  const pa = art("ShadePoolV2.sol", "ShadePoolV2");
  // address(0) keeps this deployment native ETH. A USDC or SHADR pool is a second ShadePoolV2 with that token.
  const pool = await step("pool", () => send("pool", { data: pa.bytecode.object + coder.encode(["address", "address", "uint256", "uint256", "address"], [TIMELOCK, hs.address, UNIT, empty, ethers.ZeroAddress]).slice(2) }));
  const P = new ethers.Contract(pool.address, pa.abi, wallet);
  await step("setVerifier", async () => send("setVerifier", { to: pool.address, data: P.interface.encodeFunctionData("setVerifier", [ver.address]) }));
  // conservative testnet caps: batch 32, 0.001 ETH per epoch, 0.001 ETH TVL, exit bond 0.00001 ETH
  await step("setCaps", async () => send("setCaps", { to: pool.address, data: P.interface.encodeFunctionData("setCaps", [32, ethers.parseEther("0.001"), ethers.parseEther("0.001"), ethers.parseEther("0.00001")]) }));
  await step("lockInit", async () => send("lockInit", { to: pool.address, data: P.interface.encodeFunctionData("lockInit", []) }));
  out.addresses = { programData: prog.address, tablesData: tab.address, verifier: ver.address, p2code: p2.address, hasher: hs.address, pool: pool.address, timelock: TIMELOCK };
  out.checks = { timelock: await P.timelock(), initializer: await P.initializer(), verifier: await P.verifier(), maxBatchItems: (await P.maxBatchItems()).toString() };
  save();
  console.log(JSON.stringify(out.addresses), JSON.stringify(out.checks));
} else if (mode === "e2e") {
  const dir = process.argv[3];
  const pa = art("ShadePoolV2.sol", "ShadePoolV2");
  const ha = art("PoolRecordHasher.sol", "PoolRecordHasher");
  const P = new ethers.Contract(out.addresses.pool, pa.abi, wallet);
  const H = new ethers.Contract(out.addresses.hasher, ha.abi, provider);
  const lines = readFileSync(dir + "/deposits.txt", "utf8").trim().split("\n");
  for (let i = 0; i < lines.length; i++) {
    const p = lines[i].split(",");
    const cm = p.slice(0, 8).map(BigInt);
    const value = BigInt(p[8]) * UNIT;
    const depositBond = await P.depositBond();
    await step("deposit" + i, () => send("deposit" + i, { to: P.target, value: value + depositBond, data: P.interface.encodeFunctionData("deposit", [cm]) }));
  }
  const hx = (f) => { const s = readFileSync(f, "utf8").trim(); return "0x" + s; };
  for (const k of [1, 2]) {
    const pre = dir + "/batch" + k;
    const proof = hx(pre + ".proof.hex"), recs = hx(pre + ".recs.hex"), wds = hx(pre + ".wds.hex");
    const root = readFileSync(pre + ".root", "utf8").trim().split(",").map(BigInt);
    const data = P.interface.encodeFunctionData("submitBatch", [proof, root, recs, wds]);
    if (!out.tx["batch" + k]) {
      const g = await H.recordChain.estimateGas(recs, wds, P.target);
      out["recordChainEstimate" + k] = g.toString();
    }
    await step("batch" + k, async () => {
      const r = await send("batch" + k, { to: P.target, data });
      r.proofBytes = (proof.length - 2) / 2;
      return r;
    });
  }
  out.after = { leafCount: (await P.leafCount()).toString(), root: (await P.root()).toString(), poolBalance: ethers.formatEther(await provider.getBalance(P.target)), deployerBalance: ethers.formatEther(await provider.getBalance(wallet.address)) };
  save();
  console.log(JSON.stringify(out.after));
}
