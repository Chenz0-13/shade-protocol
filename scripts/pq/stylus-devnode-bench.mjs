// Local Nitro dev node (chain 412346, docker offchainlabs/nitro-node:v3.13.0-b72783f --dev): deploys the Solidity
// pool verifier (+ data contracts) and the Stylus pool verifier, activates the Stylus program, and measures
// verifyBatch gas for both on the same fixtures. Uses the nitro-devnode's public, prefunded dev account only.
import { ethers } from "/workspace/shader-testnet-wallets/node_modules/ethers/lib.esm/index.js";
import { readFileSync, writeFileSync } from "node:fs";
import { brotliCompressSync, constants as Z } from "node:zlib";

const RPC = "http://127.0.0.1:8547";
const provider = new ethers.JsonRpcProvider(RPC, 412346, { staticNetwork: true, batchMaxCount: 1 });
// nitro-devnode run-dev-node.sh public dev key (documented, local chain only)
const wallet = new ethers.NonceManager(new ethers.Wallet("0xb6b15c8cb491557369f3c7d2c287b053eb229daa9c22138887752191c9520659", provider));
const REPO = "/workspace/shadr-contracts/repo";
const FX = REPO + "/contracts/evm/test/fixtures/pq-pool";
const OUT = REPO + "/contracts/evm/out";
const RES = "/workspace/shader-pq/stylus-dev/devnode-bench.json";
const art = (f, c) => JSON.parse(readFileSync(OUT + "/" + f + "/" + c + ".json", "utf8"));
const res = { node: "offchainlabs/nitro-node:v3.13.0-b72783f --dev", chainId: 412346 };
const send = async (tx) => { const t = await wallet.sendTransaction(tx); const rc = await t.wait(); if (rc.status !== 1) throw new Error("reverted " + t.hash); return rc; };

// chain owner + zero L1 pricing so gasUsed is L2 execution + calldata only (as on an L1-priced comparison)
await send({ to: "0x00000000000000000000000000000000000000FF", data: new ethers.Interface(["function becomeChainOwner()"]).encodeFunctionData("becomeChainOwner", []) });
await send({ to: "0x0000000000000000000000000000000000000070", data: new ethers.Interface(["function setL1PricePerUnit(uint256)"]).encodeFunctionData("setL1PricePerUnit", [0]) });

const dataInit = (hex) => { const rt = Buffer.from(hex.trim(), "hex"); const L = rt.length; return "0x61" + L.toString(16).padStart(4, "0") + "80600c6000396000f3" + rt.toString("hex"); };
const prog = (await send({ data: dataInit(readFileSync(FX + "/program.hex", "utf8")) })).contractAddress;
const tab = (await send({ data: dataInit(readFileSync(FX + "/tables.hex", "utf8")) })).contractAddress;
const va = art("PoolStarkVerifier.sol", "PoolStarkVerifier");
const coder = ethers.AbiCoder.defaultAbiCoder();
const solRc = await send({ data: va.bytecode.object + coder.encode(["address", "address"], [prog, tab]).slice(2) });
const sol = solRc.contractAddress;
const pa = art("StylusVerifyProbe.sol", "StylusVerifyProbe");
const probeAddr = (await send({ data: pa.bytecode.object })).contractAddress;

const wasm = readFileSync(process.argv[2]);
const comp = brotliCompressSync(wasm, { params: { [Z.BROTLI_PARAM_QUALITY]: 11, [Z.BROTLI_PARAM_LGWIN]: 22, [Z.BROTLI_PARAM_SIZE_HINT]: wasm.length } });
const code = Buffer.concat([Buffer.from("eff00000", "hex"), comp]);
const L = code.length, O = 14;
const init = Buffer.concat([Buffer.from([0x62, (L >> 16) & 255, (L >> 8) & 255, L & 255, 0x80, 0x61, O >> 8, O & 255, 0x60, 0, 0x39, 0x60, 0, 0xf3]), code]);
const styRc = await send({ data: "0x" + init.toString("hex") });
const sty = styRc.contractAddress;
const arbWasm = new ethers.Contract("0x0000000000000000000000000000000000000071", [
  "function activateProgram(address) payable returns (uint16,uint256)",
  "function programInitGas(address) view returns (uint64,uint64)",
  "function programMemoryFootprint(address) view returns (uint16)",
  "function inkPrice() view returns (uint32)",
], wallet);
let ver = "already active (same codehash)", fee = 0n, actRc = { gasUsed: "n/a (codehash already activated in an earlier run)" };
try {
  [ver, fee] = await arbWasm.activateProgram.staticCall(sty, { value: ethers.parseEther("1") });
  actRc = await send({ to: arbWasm.target, data: arbWasm.interface.encodeFunctionData("activateProgram", [sty]), value: (fee * 12n) / 10n });
} catch (e) { if (!String(e.data || "").startsWith("0xcc944bf2")) throw e; }
const [ig, igc] = await arbWasm.programInitGas(sty);
res.addresses = { programData: prog, tablesData: tab, solidityVerifier: sol, stylusVerifier: sty, probe: probeAddr };
res.deploy = { solidityGas: solRc.gasUsed.toString(), solidityCodeBytes: (va.deployedBytecode.object.length - 2) / 2, stylusDeployGas: styRc.gasUsed.toString(), wasmBytes: wasm.length, stylusCodeBytes: L, activateGas: actRc.gasUsed.toString(), activationDataFeeWei: fee.toString(), stylusVersion: ver.toString(), initGas: ig.toString(), initGasCached: igc.toString(), memoryPages: (await arbWasm.programMemoryFootprint(sty)).toString(), inkPrice: (await arbWasm.inkPrice()).toString() };
console.log("deploy", JSON.stringify(res.deploy));

const V = new ethers.Interface(["function verifyBatch(bytes,uint256[25]) view returns (bool)"]);
const probe = new ethers.Contract(probeAddr, ["function probe(address,bytes) returns (bool,uint256,bytes)"], provider);
res.measure = {};
for (const n of [1, 2, 32]) {
  const proof = "0x" + readFileSync(FX + "/fixture_" + n + ".hex", "utf8").trim();
  const pv = readFileSync(FX + "/fixture_" + n + ".pv", "utf8").trim().split(",").map(BigInt);
  const data = V.encodeFunctionData("verifyBatch", [proof, pv]);
  const bad = Buffer.from(data.slice(2), "hex"); bad[4 + 32 * 27 + 5000] ^= 1;
  const m = { proofBytes: (proof.length - 2) / 2 };
  for (const [k, to] of [["solidity", sol], ["stylus", sty]]) {
    const ret = await provider.call({ to, data });
    const [ok, used] = await probe.probe.staticCall(to, data);
    const est = await provider.estimateGas({ from: await wallet.getAddress(), to, data });
    let rc = null, sendErr = null;
    try { rc = await send({ to, data, gasLimit: (est * 12n) / 10n }); } catch (e) { sendErr = (e.error?.message || e.shortMessage || e.message).slice(0, 80); wallet.reset(); }
    let rejected = false;
    try { await provider.call({ to, data: "0x" + bad.toString("hex") }); } catch { rejected = true; }
    m[k] = { returnsTrue: BigInt(ret) === 1n, probeOk: ok, innerCallGas: used.toString(), estimateGas: est.toString(), txGasUsed: rc ? rc.gasUsed.toString() : null, tx: rc ? rc.hash : null, sendErr, calldataBytes: (data.length - 2) / 2, tamperedRejected: rejected };
  }
  res.measure["n" + n] = m;
  console.log("n=" + n, JSON.stringify(m));
}
writeFileSync(RES, JSON.stringify(res, null, 2));
console.log("saved", RES);
