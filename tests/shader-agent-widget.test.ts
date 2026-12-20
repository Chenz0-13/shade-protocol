import { readFileSync } from "node:fs";
import { createContext, runInNewContext } from "node:vm";
import { describe, expect, it } from "vitest";
import { buildShaderAgentPoolContext } from "../app/src/shaderAgent.js";

interface WidgetApi {
  defaultPoolContext: () => { pools: Array<{ ticker: string; status: string; live: boolean }> };
  localAnswer: (question: string, ctx?: unknown) => string;
  looksLikeSecret: (text: string) => boolean;
  sanitizeCopy: (text: string) => string;
}

function loadWidget(): WidgetApi {
  const code = readFileSync(new URL("../website/shader-agent-widget.js", import.meta.url), "utf8");
  const sandbox = createContext({
    module: { exports: {} },
    console,
  });
  runInNewContext(code, sandbox);
  return (sandbox as unknown as { module: { exports: WidgetApi } }).module.exports;
}

describe("shader agent widget", () => {
  const widget = loadWidget();

  it("answers live pool questions from the default catalog", () => {
    const answer = widget.localAnswer("Which pools are live?");
    expect(answer).toMatch(/SOL/);
    expect(answer).toMatch(/ETH/);
    expect(answer).toMatch(/Not live yet/);
    expect(answer).toMatch(/USDC/);
    expect(answer).toMatch(/Testnet only, unaudited/);
    expect(answer).not.toMatch(/\u2014/);
    expect(answer).not.toMatch(/\u2192/);
  });

  it("explains shielding, viewing keys, and relayer fees", () => {
    expect(widget.localAnswer("How does shielding work?")).toMatch(/private note/);
    expect(widget.localAnswer("How do viewing keys work?")).toMatch(/cannot spend/);
    expect(widget.localAnswer("How do relayer fees work?")).toMatch(/shielded amount/);
  });

  it("refuses secrets and strips banned punctuation", () => {
    expect(widget.looksLikeSecret("here is my seed phrase")).toBe(true);
    expect(widget.localAnswer("my private key is 0xabc")).toMatch(/Never|Do not paste|keep/i);
    expect(widget.sanitizeCopy("one \u2014 two \u2192 three")).toBe("one, two to three");
  });

  it("builds a live dApp pool snapshot with the requested tickers", () => {
    const ctx = buildShaderAgentPoolContext("robinhood-testnet", "native");
    const tickers = ctx.pools.map((pool) => pool.ticker);
    expect(tickers).toEqual(expect.arrayContaining(["SOL", "ETH", "USDC", "SHADR", "HYPE", "BASE", "NEAR"]));
    expect(ctx.selectedChain).toBe("Robinhood Chain testnet");
    expect(ctx.pools.find((pool) => pool.id === "solana-devnet")?.live).toBe(true);
    expect(ctx.pools.find((pool) => pool.id === "base-sepolia")?.status).toBe("Not deployed yet");
    expect(ctx.pools.find((pool) => pool.id === "near-testnet")?.status).toBe("Coming soon");
  });
});
