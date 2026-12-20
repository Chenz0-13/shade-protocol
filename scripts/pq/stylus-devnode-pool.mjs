// Local Nitro dev node: full ShadePoolV2 32-item batches with the Solidity verifier vs the Stylus verifier.
// usage: node devnode-pool.mjs deploy  -> writes pools to devnode-pool.json
//        node devnode-pool.mjs e2e <sol|sty> <fixture_dir>
import { ethers } from "/workspace/shader-testnet-wallets/node_modules/ethers/lib.esm/index.js";
import { readFileSync, writeFileSync, existsSync } from "node:fs";
const provider = new ethers.JsonRpcProvider("http://127.0.0.1:8547", 412346, { staticNetwork: true, batchMaxCount: 1 });
const wallet = new ethers.NonceManager(new ethers.Wallet("0xb6b15c8cb491557369f3c7d2c287b053eb229daa9c22138887752191c9520659", provider)); // nitro-devnode public dev key
const REPO = "/workspace/shadr-contracts/repo", FX = REPO + "/contracts/evm/test/fixtures/pq-pool", OUT = REPO + "/contracts/evm/out";
const RES = "/workspace/shader-pq/stylus-dev/devnode-pool.json";
const res = existsSync(RES) ? JSON.parse(readFileSync(RES, "utf8")) : {};
const save = () => writeFileSync(RES, JSON.stringify(res, null, 2));
const art = (f, c) => JSON.parse(readFileSync(OUT + "/" + f + "/" + c + ".json", "utf8"));
const coder = ethers.AbiCoder.defaultAbiCoder();
const send = async (tx) => { const t = await wallet.sendTransaction(tx); const rc = await t.wait(); if (rc.status !== 1) throw new Error("reverted " + t.hash); return rc; };
const dataInit = (hex) => { const rt = Buffer.from(hex.trim(), "hex"); const L = rt.length; return "0x61" + L.toString(16).padStart(4, "0") + "80600c6000396000f3" + rt.toString("hex"); };
const pa = art("ShadePoolV2.sol", "ShadePoolV2");
const P = new ethers.Interface(pa.abi);
const bench = JSON.parse(readFileSync("/workspace/shader-pq/stylus-dev/devnode-bench.json", "utf8"));
if (process.argv[2] === "deploy") {
  const p2 = (await send({ data: dataInit(readFileSync(FX + "/p2code.hex", "utf8")) })).contractAddress;
  const ha = art("PoolRecordHasher.sol", "PoolRecordHasher");
  const hs = (await send({ data: ha.bytecode.object + coder.encode(["address"], [p2]).slice(2) })).contractAddress;
  const empty = readFileSync(FX + "/pool2/empty_root.txt", "utf8").trim();
  const me = await wallet.getAddress();
  res.pools = {};
  for (const [k, ver] of [["sol", bench.addresses.solidityVerifier], ["sty", bench.addresses.stylusVerifier]]) {
    const pool = (await send({ data: pa.bytecode.object + coder.encode(["address", "address", "uint256", "uint256", "address"], [me, hs, 1000000000n, empty, ethers.ZeroAddress]).slice(2) })).contractAddress;
    await send({ to: pool, data: P.encodeFunctionData("setVerifier", [ver]) });
    await send({ to: pool, data: P.encodeFunctionData("setCaps", [32, ethers.parseEther("10"), ethers.parseEther("10"), ethers.parseEther("0.00001")]) });
    res.pools[k] = pool;
  }
  res.hasher = hs; res.relayer = me;
  save();
  console.log(JSON.stringify(res));
} else {
  const [, , , k, dir] = process.argv;
  const pool = res.pools[k];
  const lines = readFileSync(dir + "/deposits.txt", "utf8").trim().split("\n");
  for (const l of lines) {
    const p = l.split(",");
    const depositBond = BigInt(await provider.call({ to: pool, data: P.encodeFunctionData("depositBond") }));
    await send({ to: pool, value: BigInt(p[8]) * 1000000000n + depositBond, data: P.encodeFunctionData("deposit", [p.slice(0, 8).map(BigInt)]) });
  }
  const hx = (f) => "0x" + readFileSync(f, "utf8").trim();
  res[k] = {};
  for (const b of [1, 2]) {
    const pre = dir + "/batch" + b;
    const root = readFileSync(pre + ".root", "utf8").trim().split(",").map(BigInt);
    const data = P.encodeFunctionData("submitBatch", [hx(pre + ".proof.hex"), root, hx(pre + ".recs.hex"), hx(pre + ".wds.hex")]);
    const est = await provider.estimateGas({ from: await wallet.getAddress(), to: pool, data });
    const rc = await send({ to: pool, data, gasLimit: (est * 12n) / 10n });
    res[k]["batch" + b] = { tx: rc.hash, gasUsed: rc.gasUsed.toString(), calldataBytes: (data.length - 2) / 2 };
    console.log(k, "batch" + b, JSON.stringify(res[k]["batch" + b]));
  }
  save();
}
