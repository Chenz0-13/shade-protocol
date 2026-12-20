import { buildSystemPrompt } from "./prompt.js";
import { checkRateLimit, clientIp } from "./rateLimit.js";
import { parseChatBody, ValidationError, type ChatMessage } from "./validate.js";

export interface Env {
  SHADER_AGENT_API_KEY?: string;
  SHADER_AGENT_API_BASE?: string;
  SHADER_AGENT_MODEL?: string;
  ALLOWED_ORIGINS?: string;
}

const DEFAULT_ORIGINS = ["https://shaderprotocol.xyz", "https://www.shaderprotocol.xyz"];
const DEFAULT_API_BASE = "https://api.x.ai/v1";
const DEFAULT_MODEL = "grok-3-mini";

export function allowedOrigins(env: Env): string[] {
  const extra = (env.ALLOWED_ORIGINS ?? "")
    .split(",")
    .map((item) => item.trim())
    .filter(Boolean);
  return [...new Set([...DEFAULT_ORIGINS, ...extra])];
}

export function corsHeaders(request: Request, env: Env): HeadersInit | null {
  const origin = request.headers.get("Origin");
  if (!origin) return { Vary: "Origin" };
  if (!allowedOrigins(env).includes(origin)) return null;
  return {
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };
}

function json(body: unknown, status: number, headers: HeadersInit): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", ...headers },
  });
}

async function callUpstream(env: Env, messages: ChatMessage[], poolContext?: Record<string, unknown>): Promise<string> {
  const key = env.SHADER_AGENT_API_KEY?.trim();
  if (!key) throw new Error("SHADER_AGENT_API_KEY is not configured.");
  const base = (env.SHADER_AGENT_API_BASE ?? DEFAULT_API_BASE).replace(/\/$/, "");
  const model = env.SHADER_AGENT_MODEL ?? DEFAULT_MODEL;
  const response = await fetch(`${base}/chat/completions`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${key}`,
      "content-type": "application/json",
    },
    body: JSON.stringify({
      model,
      temperature: 0.2,
      messages: [{ role: "system", content: buildSystemPrompt(poolContext) }, ...messages],
    }),
  });
  if (!response.ok) {
    throw new Error(`Upstream model returned ${response.status}.`);
  }
  const payload = (await response.json()) as {
    choices?: Array<{ message?: { content?: string } }>;
  };
  const content = payload.choices?.[0]?.message?.content?.trim();
  if (!content) throw new Error("Upstream model returned an empty reply.");
  return content.replace(/\u2014/g, ", ").replace(/\u2192/g, " to ");
}

export async function handleRequest(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const cors = corsHeaders(request, env);
  if (request.method === "OPTIONS") {
    if (!cors || !request.headers.get("Origin")) {
      return new Response(null, { status: 403 });
    }
    return new Response(null, { status: 204, headers: cors });
  }
  if (!cors) return json({ error: "Origin is not allowed." }, 403, { Vary: "Origin" });

  if (request.method === "GET" && (url.pathname === "/health" || url.pathname === "/")) {
    return json({ ok: true, service: "shader-agent" }, 200, cors);
  }

  if (request.method !== "POST" || url.pathname !== "/api/chat") {
    return json({ error: "Not found." }, 404, cors);
  }

  const limit = checkRateLimit(clientIp(request));
  if (!limit.allowed) {
    return json({ error: "Too many requests." }, 429, { ...cors, "Retry-After": String(limit.retryAfterSec) });
  }

  try {
    const raw = await request.text();
    const body = parseChatBody(raw);
    const reply = await callUpstream(env, body.messages, body.poolContext);
    return json({ reply, mode: "live" }, 200, cors);
  } catch (error) {
    if (error instanceof ValidationError) {
      return json({ error: error.message }, error.status, cors);
    }
    const message = error instanceof Error ? error.message : "Shader Agent proxy failed.";
    const status = message.includes("not configured") ? 503 : 502;
    return json({ error: message }, status, cors);
  }
}

export default {
  fetch(request: Request, env: Env): Promise<Response> {
    return handleRequest(request, env);
  },
};
