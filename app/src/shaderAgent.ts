import { DEPLOYMENTS, deploymentStatus, getDeployment } from "../../src/app/deployments.js";

export interface ShaderAgentPool {
  id: string;
  ticker: string;
  name: string;
  status: string;
  live: boolean;
  notes: string;
  tvl: string;
  summary: string;
}

export interface ShaderAgentPoolContext {
  source: "dapp-live";
  selectedChain: string;
  selectedTicker: string;
  selectedAsset: string;
  pools: ShaderAgentPool[];
}

interface ShaderAgentApi {
  setPoolContext?: (ctx: ShaderAgentPoolContext) => void;
}

const stats = new Map<string, { notes: string; tvl: string }>();

function statusLabel(status: ReturnType<typeof deploymentStatus>): string {
  if (status === "deployed") return "Live";
  if (status === "coming-soon") return "Coming soon";
  return "Not deployed yet";
}

function tickerFor(chainId: string, nativeSymbol: string): string {
  if (chainId.startsWith("base")) return "BASE";
  return nativeSymbol;
}

function summaryFor(name: string, status: string): string {
  if (status === "Live") return `${name} shielded pool is live on testnet.`;
  if (status === "Coming soon") return `${name} is coming soon. This app does not connect a NEAR wallet yet.`;
  return `${name} is listed in the app. The pool is not deployed yet.`;
}

export function applyShaderAgentEnv(): void {
  const enabled = import.meta.env.VITE_SHADER_AGENT_ENABLED;
  if (enabled === "false" || enabled === "0" || enabled === "off") {
    window.SHADER_AGENT_ENABLED = false;
  } else if (window.SHADER_AGENT_ENABLED === undefined) {
    window.SHADER_AGENT_ENABLED = true;
  }
  const proxy = (import.meta.env.VITE_SHADER_AGENT_PROXY_URL ?? "").trim();
  if (proxy) window.SHADER_AGENT_PROXY_URL = proxy;
}

export function rememberShaderAgentPoolStats(chainId: string, notes: string, tvl: string): void {
  stats.set(chainId, { notes, tvl });
}

export function buildShaderAgentPoolContext(selectedChainId: string, selectedAsset: "native" | "USDC" | "SHADR"): ShaderAgentPoolContext {
  const selected = getDeployment(selectedChainId);
  const pools: ShaderAgentPool[] = DEPLOYMENTS.map((chain) => {
    const status = statusLabel(deploymentStatus(chain));
    const snap = stats.get(chain.id);
    return {
      id: chain.id,
      ticker: tickerFor(chain.id, chain.nativeSymbol),
      name: chain.name,
      status,
      live: status === "Live",
      notes: snap?.notes ?? "n/a",
      tvl: snap?.tvl ?? "n/a",
      summary: summaryFor(chain.name, status),
    };
  });
  pools.push(
    {
      id: "asset-usdc",
      ticker: "USDC",
      name: "ShadePoolV2 USDC",
      status: "Not deployed yet",
      live: false,
      notes: "n/a",
      tvl: "n/a",
      summary: "USDC is a ShadePoolV2 asset pool. This copy of the app does not have a deployed USDC pool address yet.",
    },
    {
      id: "asset-shadr",
      ticker: "SHADR",
      name: "ShadePoolV2 SHADR",
      status: "Not deployed yet",
      live: false,
      notes: "n/a",
      tvl: "n/a",
      summary: "SHADR is a testnet asset pool. No token is offered and there is no sale.",
    },
  );
  return {
    source: "dapp-live",
    selectedChain: selected.name,
    selectedTicker: selectedAsset === "native" ? tickerFor(selected.id, selected.nativeSymbol) : selectedAsset,
    selectedAsset,
    pools,
  };
}

export function publishShaderAgentPoolContext(selectedChainId: string, selectedAsset: "native" | "USDC" | "SHADR"): void {
  const ctx = buildShaderAgentPoolContext(selectedChainId, selectedAsset);
  window.SHADER_AGENT_POOL_CONTEXT = ctx;
  const api = window.ShaderAgent as ShaderAgentApi | undefined;
  api?.setPoolContext?.(ctx);
}

declare global {
  interface Window {
    SHADER_AGENT_ENABLED?: boolean | string;
    SHADER_AGENT_PROXY_URL?: string;
    SHADER_AGENT_POOL_CONTEXT?: ShaderAgentPoolContext;
    ShaderAgent?: ShaderAgentApi;
  }
}
