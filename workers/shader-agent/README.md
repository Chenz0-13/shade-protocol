# Shader Agent proxy

Cloudflare Worker that accepts `POST /api/chat` from the Shader Protocol site and dApp. The API key stays on the server. The browser never sees it.

`POST /api/chat` body:

```json
{
  "messages": [{ "role": "user", "content": "Which pools are live?" }],
  "poolContext": { "selectedChain": "Solana devnet", "pools": [] }
}
```

CORS allows `https://shaderprotocol.xyz` and `https://www.shaderprotocol.xyz`. Add local origins with the `ALLOWED_ORIGINS` var, comma separated.

## Three-step deploy

1. Store the upstream key:

```bash
cd workers/shader-agent
npx wrangler secret put SHADER_AGENT_API_KEY
```

2. Deploy the Worker:

```bash
npx wrangler deploy
```

3. Point the site and dApp at the Worker, then rebuild:

```bash
# app/.env or the Pages build environment
VITE_SHADER_AGENT_PROXY_URL=https://shader-agent.<your-subdomain>.workers.dev
```

You can also set `window.SHADER_AGENT_PROXY_URL` on the marketing page. If the URL is unset, the widget stays in local guide mode.

## Provider setup

The Worker calls an OpenAI-compatible `/chat/completions` endpoint.

### xAI Grok (default)

- `SHADER_AGENT_API_KEY`: xAI API key
- `SHADER_AGENT_API_BASE`: `https://api.x.ai/v1` (default)
- `SHADER_AGENT_MODEL`: `grok-3-mini` (default)

### OpenAI

```bash
npx wrangler secret put SHADER_AGENT_API_KEY
npx wrangler deploy --var SHADER_AGENT_API_BASE:https://api.openai.com/v1 --var SHADER_AGENT_MODEL:gpt-4o-mini
```

### Neon AI Gateway

Use the branch gateway host from `NEON_AI_GATEWAY_BASE_URL` and the Neon credential as the key. Chat completions live at `/v1`.

```bash
npx wrangler secret put SHADER_AGENT_API_KEY
npx wrangler deploy --var SHADER_AGENT_API_BASE:https://<branch-id>-api.ai.<region>.aws.neon.tech/v1 --var SHADER_AGENT_MODEL:gpt-5-mini
```

Confirm the model id with `GET ${NEON_AI_GATEWAY_BASE_URL}/v1/models`.

## Local checks

```bash
npm install
npm test
npx wrangler dev
```

For local browser calls, set `ALLOWED_ORIGINS` to `http://localhost:5173,http://127.0.0.1:4173`.
