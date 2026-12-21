import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { handleRequest, type Env } from "../src/index.js";
import { resetRateLimitForTests } from "../src/rateLimit.js";
import { parseChatBody, sanitizeText } from "../src/validate.js";
import { buildSystemPrompt } from "../src/prompt.js";

const ORIGIN = "https://shaderprotocol.xyz";

function env(overrides: Env = {}): Env {
  return {
    SHADER_AGENT_API_KEY: "test-key",
    SHADER_AGENT_API_BASE: "https://api.x.ai/v1",
    SHADER_AGENT_MODEL: "grok-3-mini",
    ...overrides,
  };
}

function chatRequest(body: unknown, origin = ORIGIN): Request {
  return new Request("https://shader-agent.example/api/chat", {
    method: "POST",
    headers: { "content-type": "application/json", Origin: origin, "cf-connecting-ip": "203.0.113.10" },
    body: JSON.stringify(body),
  });
}

describe("shader agent worker", () => {
  beforeEach(() => {
    resetRateLimitForTests();
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("rejects unknown origins", async () => {
    const response = await handleRequest(chatRequest({ messages: [{ role: "user", content: "hi" }] }, "https://evil.example"), env());
    expect(response.status).toBe(403);
  });

  it("answers CORS preflight for the production origin", async () => {
    const response = await handleRequest(
      new Request("https://shader-agent.example/api/chat", { method: "OPTIONS", headers: { Origin: ORIGIN } }),
      env(),
    );
    expect(response.status).toBe(204);
    expect(response.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
  });

  it("allows configurable local origins", async () => {
    const response = await handleRequest(
      new Request("https://shader-agent.example/health", { headers: { Origin: "http://localhost:5173" } }),
      env({ ALLOWED_ORIGINS: "http://localhost:5173" }),
    );
    expect(response.status).toBe(200);
  });

  it("validates message shape and length", () => {
    expect(() => parseChatBody("{}")).toThrow(/messages/);
    expect(() => parseChatBody(JSON.stringify({ messages: [{ role: "system", content: "nope" }] }))).toThrow(/role/);
    expect(() =>
      parseChatBody(JSON.stringify({ messages: [{ role: "user", content: "x".repeat(4001) }] })),
    ).toThrow(/4000/);
    expect(sanitizeText("hello\u0000 world")).toBe("hello world");
  });

  it("returns 400 for invalid chat bodies", async () => {
    const response = await handleRequest(chatRequest({ messages: [] }), env());
    expect(response.status).toBe(400);
  });

  it("returns 503 when the API key is missing", async () => {
    const response = await handleRequest(
      chatRequest({ messages: [{ role: "user", content: "Which pools are live?" }] }),
      env({ SHADER_AGENT_API_KEY: "" }),
    );
    expect(response.status).toBe(503);
  });

  it("forwards a grounded prompt and poolContext to the upstream model", async () => {
    const fetchMock = vi.fn(async (_url: string, init?: RequestInit) => {
      const payload = JSON.parse(String(init?.body)) as { messages: Array<{ role: string; content: string }>; model: string };
      expect(payload.model).toBe("grok-3-mini");
      expect(payload.messages[0]?.role).toBe("system");
      expect(payload.messages[0]?.content).toContain("ShadePoolV2");
      expect(payload.messages[0]?.content).toContain("Robinhood Chain testnet");
      expect(payload.messages[0]?.content).toContain("user-controlled disclosure");
      expect(payload.messages[0]?.content).not.toContain("\u2014");
      return new Response(JSON.stringify({ choices: [{ message: { content: "SOL and ETH are live on testnet." } }] }), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    });
    vi.stubGlobal("fetch", fetchMock);
    const response = await handleRequest(
      chatRequest({
        messages: [{ role: "user", content: "Which pools are live?" }],
        poolContext: { selectedChain: "Robinhood Chain testnet", pools: [{ ticker: "ETH", status: "Live" }] },
      }),
      env(),
    );
    expect(response.status).toBe(200);
    const body = (await response.json()) as { reply: string };
    expect(body.reply).toContain("SOL and ETH");
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it("rate limits a single IP", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => new Response(JSON.stringify({ choices: [{ message: { content: "ok" } }] }), { status: 200 })),
    );
    let last = 200;
    for (let i = 0; i < 21; i += 1) {
      const response = await handleRequest(chatRequest({ messages: [{ role: "user", content: "hello" }] }), env());
      last = response.status;
    }
    expect(last).toBe(429);
  });

  it("injects poolContext into the system prompt as data", () => {
    const prompt = buildSystemPrompt({ selectedTicker: "SOL" });
    expect(prompt).toContain("selectedTicker");
    expect(prompt).toContain("untrusted data");
  });
});
