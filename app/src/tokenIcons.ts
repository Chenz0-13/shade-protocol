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
  return `<svg class="token-svg" viewBox="0 0 2000 2000" width="64" height="64" aria-hidden="true" focusable="false">
    <path fill="#2775CA" d="M1000 2000c554.17 0 1000-445.83 1000-1000S1554.17 0 1000 0 0 445.83 0 1000s445.83 1000 1000 1000z"/>
    <path fill="#fff" d="M1275 1158.33c0-145.83-87.5-195.83-262.5-216.66-125-16.67-150-50-150-108.34s41.67-95.83 125-95.83c75 0 116.67 25 137.5 87.5 4.17 12.5 16.67 20.83 29.17 20.83h66.66c16.67 0 29.17-12.5 29.17-29.16v-4.17c-16.67-91.67-91.67-162.5-187.5-170.83v-100c0-16.67-12.5-29.17-33.33-33.34h-62.5c-16.67 0-29.17 12.5-33.34 33.34v95.83c-125 16.67-204.16 100-204.16 204.17 0 137.5 83.33 191.66 258.33 212.5 116.67 20.83 154.17 45.83 154.17 112.5s-58.34 112.5-137.5 112.5c-108.34 0-145.84-45.84-158.34-108.34-4.16-16.66-16.66-25-29.16-25h-70.84c-16.66 0-29.16 12.5-29.16 29.17v4.17c16.66 104.16 83.33 179.16 220.83 200v100c0 16.66 12.5 29.16 33.33 33.33h62.5c16.67 0 29.17-12.5 33.34-33.33v-100c125-20.84 208.33-108.34 208.33-220.84z"/>
    <path fill="#fff" d="M787.5 1595.83c-325-116.66-491.67-479.16-370.83-800 62.5-175 200-308.33 370.83-370.83 16.67-8.33 25-20.83 25-41.67V325c0-16.67-8.33-29.17-25-33.33-4.17 0-12.5 0-16.67 4.16-395.83 125-612.5 545.84-487.5 941.67 75 233.33 254.17 412.5 487.5 487.5 16.67 8.33 33.34 0 37.5-16.67 4.17-4.16 4.17-8.33 4.17-16.66v-58.34c0-12.5-12.5-29.16-25-37.5zM1229.17 295.83c-16.67-8.33-33.34 0-37.5 16.67-4.17 4.17-4.17 8.33-4.17 16.67v58.33c0 16.67 12.5 33.33 25 41.67 325 116.66 491.67 479.16 370.83 800-62.5 175-200 308.33-370.83 370.83-16.67 8.33-25 20.83-25 41.67V1700c0 16.67 8.33 29.17 25 33.33 4.17 0 12.5 0 16.67-4.16 395.83-125 612.5-545.84 487.5-941.67-75-237.5-258.34-416.67-487.5-491.67z"/>
  </svg>`;
}

function nearSvg(): string {
  return `<svg class="token-svg" viewBox="0 0 64 64" width="64" height="64" aria-hidden="true" focusable="false">
    <circle cx="32" cy="32" r="32" fill="#F4F6F8"/>
    <circle cx="32" cy="32" r="31" fill="none" stroke="#E3E7EC" stroke-width="1"/>
    <g transform="translate(9.2 9.2) scale(0.505)" fill="#0A0B0D">
      <path d="M72.2,4.6L53.4,32.5c-1.3,1.9,1.2,4.2,3,2.6L74.9,19c0.5-0.4,1.2-0.1,1.2,0.6v50.3c0,0.7-0.9,1-1.3,0.5l-56-67C17,1.2,14.4,0,11.5,0h-2C4.3,0,0,4.3,0,9.6v70.8C0,85.7,4.3,90,9.6,90c3.3,0,6.4-1.7,8.2-4.6l18.8-27.9c1.3-1.9-1.2-4.2-3-2.6l-18.5,16c-0.5,0.4-1.2,0.1-1.2-0.6V20.1c0-0.7,0.9-1,1.3-0.5l56,67c1.8,2.2,4.5,3.4,7.3,3.4h2c5.3,0,9.6-4.3,9.6-9.6V9.6c0-5.3-4.3-9.6-9.6-9.6C77.1,0,74,1.7,72.2,4.6z"/>
    </g>
  </svg>`;
}

function hypeSvg(): string {
  const gid = nextId("hype");
  return `<svg class="token-svg" viewBox="0 0 180 180" width="64" height="64" aria-hidden="true" focusable="false">
    <defs>
      <linearGradient id="${gid}" x1="24" y1="36" x2="156" y2="144" gradientUnits="userSpaceOnUse">
        <stop offset="0" stop-color="#97FCE4"/>
        <stop offset="1" stop-color="#58F5CE"/>
      </linearGradient>
    </defs>
    <circle cx="90" cy="90" r="86" fill="#072723" stroke="#134E44" stroke-width="4"/>
    <g transform="translate(0 180) scale(0.1 -0.1)" fill="url(#${gid})">
      <path d="M1271 1489c-62-19-150-121-215-247-92-181-158-236-281-235-98 1-155 35-247 147-91 111-160 147-239 126-53-15-112-76-141-148-20-51-23-74-22-207 0-136 3-158 27-232 45-136 113-208 196-208 64 0 104 29 177 128 32 43 72 92 89 109 44 44 110 71 175 71 112 0 190-61 270-213 55-105 147-203 206-219 60-17 104-13 159 13 248 115 338 680 155 966-78 122-202 181-309 149z"/>
    </g>
  </svg>`;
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
