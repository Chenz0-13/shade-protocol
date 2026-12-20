import shaderLogoUrl from "../../assets/shader-logo.png";

let iconSeq = 0;

function nextId(prefix: string): string {
  iconSeq += 1;
  return `${prefix}-${iconSeq}`;
}

function svgWrap(inner: string): string {
  return `<svg class="token-svg" viewBox="0 0 64 64" width="64" height="64" aria-hidden="true" focusable="false">${inner}</svg>`;
}

function solSvg(): string {
  const gid = nextId("sol");
  return svgWrap(`
    <defs>
      <linearGradient id="${gid}" x1="8" y1="52" x2="56" y2="12" gradientUnits="userSpaceOnUse">
        <stop offset="0" stop-color="#9945FF"/>
        <stop offset="1" stop-color="#14F195"/>
      </linearGradient>
    </defs>
    <circle cx="32" cy="32" r="32" fill="#0B0D12"/>
    <g fill="url(#${gid})">
      <path d="M18.2 40.6c.5-.5 1.2-.8 1.9-.8h27.6c1.2 0 1.8 1.5.9 2.3l-5.4 5.4c-.5.5-1.2.8-1.9.8H13.7c-1.2 0-1.8-1.5-.9-2.3z"/>
      <path d="M18.2 16.1c.5-.5 1.2-.8 1.9-.8h27.6c1.2 0 1.8 1.5.9 2.3l-5.4 5.4c-.5.5-1.2.8-1.9.8H13.7c-1.2 0-1.8-1.5-.9-2.3z"/>
      <path d="M45.8 28.2c-.5-.5-1.2-.8-1.9-.8H16.3c-1.2 0-1.8 1.5-.9 2.3l5.4 5.4c.5.5 1.2.8 1.9.8h27.6c1.2 0 1.8-1.5.9-2.3z"/>
    </g>
  `);
}

function ethSvg(): string {
  return svgWrap(`
    <circle cx="32" cy="32" r="32" fill="#627EEA"/>
    <g fill="#fff">
      <path fill-opacity=".6" d="M32.1 10.5v16.1l13.6 6.1z"/>
      <path d="M32.1 10.5 18.4 32.7l13.7-6.1z"/>
      <path fill-opacity=".6" d="M32.1 43.3v10.2l13.6-18.8z"/>
      <path d="M32.1 53.5V43.3L18.4 34.7z"/>
      <path fill-opacity=".2" d="M32.1 40.8 45.7 32.7 32.1 26.6z"/>
      <path fill-opacity=".6" d="M18.4 32.7 32.1 40.8V26.6z"/>
    </g>
  `);
}

function usdcSvg(): string {
  return svgWrap(`
    <circle cx="32" cy="32" r="32" fill="#2775CA"/>
    <circle cx="32" cy="32" r="26.5" fill="none" stroke="#fff" stroke-width="2.2"/>
    <path fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round" d="M20.2 22.4c-3.4 2.6-5.5 6.7-5.5 11.6s2.1 9 5.5 11.6"/>
    <path fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round" d="M43.8 22.4c3.4 2.6 5.5 6.7 5.5 11.6s-2.1 9-5.5 11.6"/>
    <path fill="#fff" d="M33.7 18.6h-3.2v2.3c-3.3.5-5.6 2.6-5.6 5.7 0 3.4 2.4 5.1 6.4 6.1 2.8.7 3.7 1.5 3.7 2.8 0 1.4-1.3 2.4-3.5 2.4-2.1 0-3.7-.8-4.8-2.2l-2.5 2.1c1.5 1.9 3.8 3.1 6.5 3.5v2.4h3.2v-2.4c3.5-.6 5.8-2.8 5.8-6 0-3.5-2.3-5.2-6.5-6.2-2.6-.6-3.6-1.4-3.6-2.7 0-1.3 1.2-2.2 3.2-2.2 1.8 0 3.2.6 4.3 1.8l2.4-2.2c-1.4-1.6-3.4-2.6-5.8-3V18.6z"/>
  `);
}

function nearSvg(): string {
  return svgWrap(`
    <circle cx="32" cy="32" r="32" fill="#000"/>
    <path fill="#fff" d="M18.4 46.2V17.8h7.1l13.1 18.6V17.8h7v28.4h-7.1L25.4 27.6v18.6z"/>
  `);
}

function hypeSvg(): string {
  const gid = nextId("hype");
  return svgWrap(`
    <defs>
      <linearGradient id="${gid}" x1="12" y1="10" x2="52" y2="54" gradientUnits="userSpaceOnUse">
        <stop offset="0" stop-color="#97FCE4"/>
        <stop offset="1" stop-color="#50D2C1"/>
      </linearGradient>
    </defs>
    <circle cx="32" cy="32" r="32" fill="#0B1F1C"/>
    <path fill="url(#${gid})" d="M18.2 16.4h8.6v11.4h10.4V16.4h8.6v31.2h-8.6V36.2H26.8v11.4h-8.6z"/>
  `);
}

function baseSvg(): string {
  return svgWrap(`
    <circle cx="32" cy="32" r="32" fill="#0052FF"/>
    <path fill="#fff" d="M32 12.5c10.8 0 19.5 8.7 19.5 19.5S42.8 51.5 32 51.5c-9.7 0-17.8-7.1-19.3-16.4h25.1v-6.2H12.7C14.2 19.6 22.3 12.5 32 12.5z"/>
  `);
}

function fallbackSvg(ticker: string): string {
  const letters = ticker.slice(0, 4).toUpperCase();
  return svgWrap(`
    <circle cx="32" cy="32" r="32" fill="#16191e"/>
    <circle cx="32" cy="32" r="30.5" fill="none" stroke="#C6F432" stroke-width="1.5"/>
    <text x="32" y="36.5" text-anchor="middle" fill="#C6F432" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="${letters.length > 3 ? 11 : 13}" font-weight="600">${letters}</text>
  `);
}

function markupFor(ticker: string): string {
  switch (ticker.toUpperCase()) {
    case "SOL":
      return solSvg();
    case "ETH":
      return ethSvg();
    case "USDC":
      return usdcSvg();
    case "NEAR":
      return nearSvg();
    case "HYPE":
      return hypeSvg();
    case "BASE":
      return baseSvg();
    default:
      return fallbackSvg(ticker);
  }
}

export function tokenIconElement(ticker: string): HTMLElement {
  if (ticker.toUpperCase() === "SHADR") {
    const img = document.createElement("img");
    img.className = "token-logo shadr-logo";
    img.src = shaderLogoUrl;
    img.alt = "";
    img.width = 64;
    img.height = 64;
    img.decoding = "async";
    return img;
  }
  const wrap = document.createElement("span");
  wrap.className = "token-logo";
  wrap.innerHTML = markupFor(ticker);
  return wrap;
}

export function chainIconElement(chainId: string): HTMLElement {
  if (chainId.startsWith("solana")) return tokenIconElement("SOL");
  if (chainId.startsWith("near")) return tokenIconElement("NEAR");
  if (chainId.startsWith("base")) return tokenIconElement("BASE");
  if (chainId.startsWith("hyper") || chainId.startsWith("elysium")) return tokenIconElement("HYPE");
  return tokenIconElement("ETH");
}

export function fillMedallion(host: HTMLElement, ticker: string): void {
  host.replaceChildren(tokenIconElement(ticker));
  host.classList.add("ticker-medallion");
  host.setAttribute("aria-hidden", "true");
}
