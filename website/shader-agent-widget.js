(function (root) {
  "use strict";

  var STORAGE_HIDDEN = "shader.agent.hidden.v1";
  var MAX_INPUT = 1200;
  var STARTERS = [
    "Which pools are live?",
    "How does shielding work?",
    "How do viewing keys work?",
    "How do relayer fees work?",
  ];

  var DEFAULT_POOLS = [
    { id: "solana-devnet", ticker: "SOL", name: "Solana devnet", status: "Live", live: true, notes: "n/a", tvl: "n/a", summary: "Groth16 shielded pool on Solana devnet. Not post-quantum." },
    { id: "robinhood-testnet", ticker: "ETH", name: "Robinhood Chain testnet", status: "Live", live: true, notes: "n/a", tvl: "n/a", summary: "Groth16 ShadePool on Robinhood Chain testnet. ShadePoolV2 is a separate hash-only ETH pool on the same testnet." },
    { id: "base-sepolia", ticker: "BASE", name: "Base Sepolia", status: "Not deployed yet", live: false, notes: "n/a", tvl: "n/a", summary: "Base Sepolia is listed in the app. The pool is not deployed yet." },
    { id: "hyperevm-testnet", ticker: "HYPE", name: "HyperEVM testnet", status: "Not deployed yet", live: false, notes: "n/a", tvl: "n/a", summary: "HyperEVM testnet pool is not deployed yet." },
    { id: "elysium-testnet", ticker: "HYPE", name: "Elysium testnet", status: "Live", live: true, notes: "n/a", tvl: "n/a", summary: "Groth16 shielded pool on Elysium testnet." },
    { id: "near-testnet", ticker: "NEAR", name: "NEAR testnet", status: "Coming soon", live: false, notes: "n/a", tvl: "n/a", summary: "NEAR testnet is coming soon. This app does not connect a NEAR wallet yet." },
    { id: "asset-usdc", ticker: "USDC", name: "ShadePoolV2 USDC", status: "Not deployed yet", live: false, notes: "n/a", tvl: "n/a", summary: "USDC is a ShadePoolV2 asset pool. This copy of the app does not have a deployed USDC pool address yet." },
    { id: "asset-shadr", ticker: "SHADR", name: "ShadePoolV2 SHADR", status: "Not deployed yet", live: false, notes: "n/a", tvl: "n/a", summary: "SHADR is a testnet asset pool. No token is offered and there is no sale." },
  ];

  function defaultPoolContext() {
    return {
      source: "static-catalog",
      selectedChain: "Solana devnet",
      selectedTicker: "SOL",
      selectedAsset: "native",
      pools: DEFAULT_POOLS.map(function (pool) {
        return {
          id: pool.id,
          ticker: pool.ticker,
          name: pool.name,
          status: pool.status,
          live: pool.live,
          notes: pool.notes,
          tvl: pool.tvl,
          summary: pool.summary,
        };
      }),
    };
  }

  var SCRIPT = typeof document !== "undefined"
    ? (document.currentScript || document.querySelector("script[src*='shader-agent-widget']"))
    : null;

  function currentScript() {
    return SCRIPT;
  }

  function readFlag(value) {
    if (value === false || value === 0) return false;
    if (value === true || value === 1) return true;
    if (typeof value !== "string") return null;
    var normalized = value.trim().toLowerCase();
    if (normalized === "false" || normalized === "0" || normalized === "off" || normalized === "no") return false;
    if (normalized === "true" || normalized === "1" || normalized === "on" || normalized === "yes") return true;
    return null;
  }

  function queryParam(name) {
    if (typeof location === "undefined") return null;
    try {
      return new URLSearchParams(location.search).get(name);
    } catch (err) {
      return null;
    }
  }

  function isAgentEnabled() {
    var url = readFlag(queryParam("agent"));
    if (url === false) return false;
    if (url === true) return true;
    var fromWindow = readFlag(root.SHADER_AGENT_ENABLED);
    if (fromWindow !== null) return fromWindow;
    var script = currentScript();
    if (script) {
      var fromData = readFlag(script.getAttribute("data-enabled"));
      if (fromData !== null) return fromData;
    }
    return true;
  }

  function proxyUrl() {
    var fromWindow = typeof root.SHADER_AGENT_PROXY_URL === "string" ? root.SHADER_AGENT_PROXY_URL.trim() : "";
    if (fromWindow) return fromWindow.replace(/\/$/, "");
    var script = currentScript();
    var fromData = script && script.getAttribute("data-proxy-url");
    return fromData ? String(fromData).trim().replace(/\/$/, "") : "";
  }

  function storageGet(key) {
    try {
      return localStorage.getItem(key);
    } catch (err) {
      return null;
    }
  }

  function storageSet(key, value) {
    try {
      localStorage.setItem(key, value);
    } catch (err) {
      /* Storage can be blocked. The widget still works for this visit. */
    }
  }

  function looksLikeSecret(text) {
    var value = String(text || "");
    if (/\b(seed phrase|recovery phrase|mnemonic|private key|note secret|spending key|secret key)\b/i.test(value)) return true;
    if (/\b([a-z]+\s+){11,}[a-z]+\b/i.test(value) && value.split(/\s+/).length >= 12) return true;
    if (/\b(0x)?[0-9a-fA-F]{64}\b/.test(value)) return true;
    return false;
  }

  function sanitizeCopy(text) {
    return String(text || "")
      .replace(/\s*\u2014\s*/g, ", ")
      .replace(/\s*\u2192\s*/g, " to ")
      .replace(/\s+,/g, ",")
      .replace(/[ \t]{2,}/g, " ")
      .trim();
  }

  function poolContext() {
    var ctx = root.SHADER_AGENT_POOL_CONTEXT;
    if (ctx && Array.isArray(ctx.pools) && ctx.pools.length > 0) return ctx;
    return defaultPoolContext();
  }

  function formatPoolLines(ctx) {
    return ctx.pools.map(function (pool) {
      var bits = [pool.ticker + " on " + pool.name + ": " + pool.status];
      if (pool.notes && pool.notes !== "n/a") bits.push("notes " + pool.notes);
      if (pool.tvl && pool.tvl !== "n/a") bits.push("TVL " + pool.tvl);
      if (pool.summary) bits.push(pool.summary);
      return bits.join(". ");
    });
  }

  function livePoolsAnswer(ctx) {
    var live = ctx.pools.filter(function (pool) { return pool.live || /^live$/i.test(pool.status); });
    var waiting = ctx.pools.filter(function (pool) { return !(pool.live || /^live$/i.test(pool.status)); });
    var selected = ctx.selectedTicker
      ? "The app currently has " + ctx.selectedTicker + " selected" + (ctx.selectedChain ? " on " + ctx.selectedChain : "") + "."
      : "";
    var liveText = live.length
      ? "Live pools: " + live.map(function (pool) {
        var extra = [];
        if (pool.notes && pool.notes !== "n/a") extra.push(pool.notes + " notes");
        if (pool.tvl && pool.tvl !== "n/a") extra.push("TVL " + pool.tvl);
        return pool.ticker + " (" + pool.name + (extra.length ? ", " + extra.join(", ") : "") + ")";
      }).join("; ") + "."
      : "No pool is marked live in the current snapshot.";
    var waitText = waiting.length
      ? "Not live yet: " + waiting.map(function (pool) {
        return pool.ticker + " (" + pool.name + ", " + pool.status + ")";
      }).join("; ") + "."
      : "";
    return sanitizeCopy([
      liveText,
      waitText,
      selected,
      "Testnet only, unaudited. Play money. No token is offered.",
    ].filter(Boolean).join(" "));
  }

  function localAnswer(question, ctx) {
    var q = String(question || "").trim();
    var snapshot = ctx && Array.isArray(ctx.pools) ? ctx : defaultPoolContext();
    if (!q) return "Ask about live pools, shielding, viewing keys, relayer fees, or post-quantum testnet work.";
    if (looksLikeSecret(q)) {
      return "Do not paste seed phrases, private keys, or note secrets here. Shader Agent cannot take custody of keys. Unlock notes in the app on this device only.";
    }
    var lower = q.toLowerCase();
    if (/which pools|pools are live|live pool|pool status|what.?s live|deployed/.test(lower) || /\b(sol|eth|usdc|shadr|hype|base|near)\b/.test(lower) && /pool|live|status|deploy/.test(lower)) {
      return livePoolsAnswer(snapshot);
    }
    if (/shield/.test(lower)) {
      return sanitizeCopy("Shielding moves test coins from a normal wallet into a shared pool. You receive a private note in this browser. The pool records the seal, not the amount. A private send passes that note to another shielded address. Withdraw turns the note back into test coins at a public address. This is financial privacy on testnet, with user-controlled disclosure when you choose to share a viewing key. Testnet only, unaudited.");
    }
    if (/viewing key|disclosure/.test(lower)) {
      return sanitizeCopy("A viewing key can read notes. It cannot spend. User-controlled disclosure means you share a viewing key only with someone you choose. Sharing it is ongoing until you move to a new address. Never paste a viewing key, seed phrase, private key, or note secret into this chat. Testnet only, unaudited.");
    }
    if (/relayer/.test(lower)) {
      return sanitizeCopy("On EVM testnets the relayer can submit a private send or withdrawal so the public transaction is not tied to your wallet gas payment. The relayer fee is quoted by the relayer and paid from the shielded amount. If gas is above the quote, the relayer pauses. Solana still uses wallet gas. Testnet only, unaudited.");
    }
    if (/post-quantum|stark|poseidon|slh-dsa|x-wing|ml-kem/.test(lower)) {
      return sanitizeCopy("Pool v2 on Robinhood Chain testnet uses hash-only Poseidon2 commitments and batched Plonky3 STARK proofs in ShadePoolV2. Note format v3 uses hybrid X-Wing delivery. ShaderPQGuard needs ECDSA plus SLH-DSA for governance changes. The current Groth16 pools on Solana and the first EVM pools are not post-quantum. ERC-5564 and ERC-6538 stealth withdrawals are on the roadmap. Testnet only, unaudited.");
    }
    if (/price|buy|sell|invest|token sale|market/.test(lower)) {
      return "Shader Agent does not give financial advice, price talk, or token sale information. No token is offered. Ask about pools, shielding, viewing keys, or relayer fees.";
    }
    return sanitizeCopy("I can explain Shader Protocol testnet pools, shielding, viewing keys, relayer fees, and post-quantum work. " + livePoolsAnswer(snapshot));
  }

  function wizardSrc() {
    if (typeof document === "undefined") return "assets/wizard.png";
    var existing = document.querySelector(".wizard-mark, .medallion img, img.wizard-mark");
    if (existing && existing.getAttribute("src")) return existing.src;
    if (typeof location !== "undefined" && /\/app\/?/.test(location.pathname)) return "../assets/wizard.png";
    return "assets/wizard.png";
  }

  var state = {
    open: false,
    hidden: false,
    busy: false,
    mode: "local",
    messages: [],
  };

  function $(sel, host) {
    return (host || document).querySelector(sel);
  }

  function setMode(mode) {
    state.mode = mode;
    var pill = document.getElementById("shader-agent-mode");
    if (!pill) return;
    pill.textContent = mode === "live" ? "Live AI mode" : "Local guide mode";
    pill.dataset.mode = mode;
  }

  function appendMessage(role, text) {
    state.messages.push({ role: role, content: text });
    var log = document.getElementById("shader-agent-log");
    if (!log) return;
    var item = document.createElement("div");
    item.className = "shader-agent-msg " + role;
    item.textContent = text;
    log.append(item);
    log.scrollTop = log.scrollHeight;
  }

  function setBusy(busy) {
    state.busy = busy;
    var send = document.getElementById("shader-agent-send");
    var input = document.getElementById("shader-agent-input");
    if (send) send.disabled = busy;
    if (input) input.disabled = busy;
  }

  async function askProxy(messages, ctx) {
    var url = proxyUrl();
    if (!url) throw new Error("proxy unset");
    var endpoint = url.indexOf("/api/chat") >= 0 ? url : url + "/api/chat";
    var response = await fetch(endpoint, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ messages: messages, poolContext: ctx }),
    });
    if (!response.ok) throw new Error("proxy status " + response.status);
    var body = await response.json();
    var reply = body && (body.reply || body.content || (body.message && body.message.content));
    if (!reply || typeof reply !== "string") throw new Error("proxy empty");
    return sanitizeCopy(reply);
  }

  async function handleAsk(text) {
    var question = String(text || "").trim().slice(0, MAX_INPUT);
    if (!question || state.busy) return;
    appendMessage("user", question);
    setBusy(true);
    var ctx = poolContext();
    var history = state.messages.slice(-12).map(function (item) {
      return { role: item.role, content: item.content };
    });
    try {
      if (proxyUrl()) {
        var live = await askProxy(history, ctx);
        setMode("live");
        appendMessage("assistant", live);
      } else {
        setMode("local");
        appendMessage("assistant", localAnswer(question, ctx));
      }
    } catch (err) {
      setMode("local");
      appendMessage("assistant", localAnswer(question, ctx));
    } finally {
      setBusy(false);
    }
  }

  function injectStyles() {
    if (document.getElementById("shader-agent-style")) return;
    var style = document.createElement("style");
    style.id = "shader-agent-style";
    style.textContent = [
      "#shader-agent-root{position:fixed;inset:0;pointer-events:none;z-index:72;font-family:Inter,ui-sans-serif,system-ui,sans-serif}",
      "#shader-agent-root *{box-sizing:border-box}",
      "#shader-agent-fab{pointer-events:auto;position:fixed;right:20px;bottom:20px;display:flex;align-items:center;gap:10px;border:1px solid #3a3f46;background:#101317;color:#E9ECEF;border-radius:999px;padding:6px 14px 6px 6px;cursor:pointer;box-shadow:0 10px 30px rgba(0,0,0,.45)}",
      "#shader-agent-fab img{width:44px;height:44px;border-radius:50%;object-fit:cover;object-position:center 18%;border:1px solid #C8FF00;background:#0a0b0c}",
      "#shader-agent-fab span{font:600 12px/1 Inter,sans-serif;letter-spacing:.12em;text-transform:uppercase;color:#C8FF00}",
      "#shader-agent-fab:focus-visible,#shader-agent-drawer button:focus-visible,#shader-agent-drawer textarea:focus-visible,#shader-agent-reopen:focus-visible{outline:2px solid #C8FF00;outline-offset:3px}",
      "#shader-agent-drawer{pointer-events:auto;position:fixed;right:20px;bottom:84px;width:min(380px,calc(100vw - 28px));max-height:min(640px,calc(100vh - 120px));display:flex;flex-direction:column;background:#101317;color:#9AA1AA;border:1px solid #262a30;box-shadow:0 18px 50px rgba(0,0,0,.55)}",
      "#shader-agent-drawer[hidden],#shader-agent-fab[hidden],#shader-agent-reopen[hidden]{display:none!important}",
      "#shader-agent-fab[aria-expanded='true']{display:none}",
      ".shader-agent-head{display:flex;align-items:center;gap:10px;padding:12px 12px 10px;border-bottom:1px solid #262a30;background:#0d0f12}",
      ".shader-agent-head img{width:32px;height:32px;border-radius:50%;object-fit:cover;border:1px solid #C8FF00}",
      ".shader-agent-title{flex:1;min-width:0}",
      ".shader-agent-title strong{display:block;color:#F2F4F6;font:600 13px/1.2 Inter,sans-serif;letter-spacing:.14em;text-transform:uppercase}",
      ".shader-agent-title small{display:block;color:#80878f;font-size:11px;margin-top:3px}",
      "#shader-agent-mode{display:inline-block;margin-top:6px;padding:3px 7px;border:1px solid #3a3f46;color:#C8FF00;font:500 10px/1.2 Inter,sans-serif;letter-spacing:.08em;text-transform:uppercase}",
      ".shader-agent-head button{border:1px solid #3a3f46;background:transparent;color:#E9ECEF;min-width:36px;min-height:36px;cursor:pointer}",
      "#shader-agent-log{flex:1;overflow:auto;padding:12px;display:flex;flex-direction:column;gap:8px;min-height:180px}",
      ".shader-agent-msg{padding:8px 10px;border:1px solid #262a30;background:#0a0b0c;color:#E9ECEF;font-size:13px;line-height:1.45;white-space:pre-wrap}",
      ".shader-agent-msg.user{border-color:#3a3f46;background:#14181d}",
      ".shader-agent-msg.assistant{border-color:rgba(200,255,0,.28)}",
      ".shader-agent-chips{display:flex;flex-wrap:wrap;gap:6px;padding:0 12px 10px}",
      ".shader-agent-chips button{border:1px solid #3a3f46;background:#0a0b0c;color:#E9ECEF;padding:7px 9px;font:500 11px/1.2 Inter,sans-serif;cursor:pointer;text-align:left}",
      ".shader-agent-chips button:hover{border-color:#C8FF00;color:#C8FF00}",
      ".shader-agent-compose{display:flex;gap:8px;padding:0 12px 10px}",
      "#shader-agent-input{flex:1;min-width:0;min-height:44px;resize:none;border:1px solid #3a3f46;background:#07080a;color:#E9ECEF;padding:10px;font:400 13px/1.4 Inter,sans-serif}",
      "#shader-agent-send{border:1px solid #C8FF00;background:#C8FF00;color:#0a0b0c;padding:0 14px;font:600 12px Inter,sans-serif;letter-spacing:.08em;text-transform:uppercase;cursor:pointer}",
      ".shader-agent-foot{padding:8px 12px 12px;border-top:1px solid #262a30;color:#80878f;font-size:11px;line-height:1.4}",
      "#shader-agent-reopen{pointer-events:auto;display:inline;border:0;background:none;color:#C8FF00;padding:0;font:500 12px Inter,sans-serif;cursor:pointer;text-decoration:underline}",
      ".shader-agent-reopen-wrap{margin-top:8px}",
      "@media (max-width:768px){",
      "#shader-agent-fab{right:14px;bottom:calc(78px + env(safe-area-inset-bottom,0px));padding:5px 12px 5px 5px}",
      "#shader-agent-fab img{width:40px;height:40px}",
      "#shader-agent-drawer{right:10px;left:10px;width:auto;bottom:calc(86px + env(safe-area-inset-bottom,0px));max-height:min(72vh,calc(100vh - 160px))}",
      "}",
    ].join("");
    document.head.append(style);
  }

  function placeReopen() {
    var existing = document.getElementById("shader-agent-reopen");
    if (existing) return existing;
    var button = document.createElement("button");
    button.type = "button";
    button.id = "shader-agent-reopen";
    button.hidden = true;
    button.textContent = "Show Shader Agent";
    button.addEventListener("click", function () {
      setHidden(false);
      openDrawer();
    });
    var footer = document.querySelector("footer");
    var rail = document.querySelector("#v-rail");
    var wrap = document.createElement("div");
    wrap.className = "shader-agent-reopen-wrap";
    wrap.append(button);
    if (footer) footer.append(wrap);
    else if (rail) rail.append(wrap);
    else document.body.append(wrap);
    return button;
  }

  function setHidden(hidden) {
    state.hidden = hidden;
    storageSet(STORAGE_HIDDEN, hidden ? "1" : "0");
    var fab = document.getElementById("shader-agent-fab");
    var drawer = document.getElementById("shader-agent-drawer");
    var reopen = document.getElementById("shader-agent-reopen");
    if (fab) fab.hidden = hidden;
    if (drawer && hidden) drawer.hidden = true;
    if (reopen) reopen.hidden = !hidden;
    if (hidden) state.open = false;
  }

  function openDrawer() {
    state.open = true;
    var drawer = document.getElementById("shader-agent-drawer");
    var fab = document.getElementById("shader-agent-fab");
    if (drawer) drawer.hidden = false;
    if (fab) fab.setAttribute("aria-expanded", "true");
    var input = document.getElementById("shader-agent-input");
    if (input) input.focus();
  }

  function closeDrawer() {
    state.open = false;
    var drawer = document.getElementById("shader-agent-drawer");
    var fab = document.getElementById("shader-agent-fab");
    if (drawer) drawer.hidden = true;
    if (fab) fab.setAttribute("aria-expanded", "false");
  }

  function mount() {
    if (!isAgentEnabled()) return;
    if (document.getElementById("shader-agent-root")) return;
    injectStyles();
    var host = document.createElement("div");
    host.id = "shader-agent-root";
    host.innerHTML = [
      '<button type="button" id="shader-agent-fab" aria-expanded="false" aria-controls="shader-agent-drawer">',
      '<img alt="" width="44" height="44">',
      "<span>Shader Agent</span>",
      "</button>",
      '<section id="shader-agent-drawer" hidden role="dialog" aria-labelledby="shader-agent-title" aria-modal="false">',
      '<div class="shader-agent-head">',
      '<img alt="" width="32" height="32">',
      '<div class="shader-agent-title">',
      '<strong id="shader-agent-title">Shader Agent</strong>',
      "<small>Testnet only, unaudited.</small>",
      '<span id="shader-agent-mode">Local guide mode</span>',
      "</div>",
      '<button type="button" id="shader-agent-hide" aria-label="Hide Shader Agent">Hide</button>',
      '<button type="button" id="shader-agent-close" aria-label="Close Shader Agent">Close</button>',
      "</div>",
      '<div id="shader-agent-log" aria-live="polite"></div>',
      '<div class="shader-agent-chips" id="shader-agent-chips"></div>',
      '<form class="shader-agent-compose" id="shader-agent-form">',
      '<textarea id="shader-agent-input" rows="2" maxlength="' + MAX_INPUT + '" placeholder="Ask about pools, shielding, or viewing keys"></textarea>',
      '<button type="submit" id="shader-agent-send">Send</button>',
      "</form>",
      '<p class="shader-agent-foot">Testnet only, unaudited. Never paste seed phrases, private keys, or note secrets. Shader Agent explains financial privacy and user-controlled disclosure. It does not give financial advice.</p>',
      "</section>",
    ].join("");
    document.body.append(host);
    var src = wizardSrc();
    host.querySelectorAll("img").forEach(function (img) {
      img.src = src;
    });
    var chips = document.getElementById("shader-agent-chips");
    STARTERS.forEach(function (label) {
      var chip = document.createElement("button");
      chip.type = "button";
      chip.textContent = label;
      chip.addEventListener("click", function () {
        openDrawer();
        void handleAsk(label);
      });
      chips.append(chip);
    });
    document.getElementById("shader-agent-fab").addEventListener("click", function () {
      if (state.open) closeDrawer();
      else openDrawer();
    });
    document.getElementById("shader-agent-close").addEventListener("click", closeDrawer);
    document.getElementById("shader-agent-hide").addEventListener("click", function () {
      setHidden(true);
    });
    document.getElementById("shader-agent-form").addEventListener("submit", function (event) {
      event.preventDefault();
      var input = document.getElementById("shader-agent-input");
      var value = input.value;
      input.value = "";
      void handleAsk(value);
    });
    placeReopen();
    appendMessage("assistant", "Ask which pools are live, how shielding works, how viewing keys work, or how relayer fees work. Testnet only, unaudited.");
    setMode(proxyUrl() ? "live" : "local");
    if (proxyUrl()) {
      fetch(proxyUrl().replace(/\/api\/chat$/, "") + "/health", { method: "GET" }).then(function (response) {
        setMode(response.ok ? "live" : "local");
      }).catch(function () {
        setMode("local");
      });
    }
    var urlAgent = readFlag(queryParam("agent"));
    if (urlAgent === true) storageSet(STORAGE_HIDDEN, "0");
    setHidden(urlAgent === true ? false : storageGet(STORAGE_HIDDEN) === "1");
  }

  function setPoolContext(ctx) {
    if (ctx && typeof ctx === "object") root.SHADER_AGENT_POOL_CONTEXT = ctx;
  }

  var api = {
    defaultPoolContext: defaultPoolContext,
    localAnswer: localAnswer,
    isAgentEnabled: isAgentEnabled,
    looksLikeSecret: looksLikeSecret,
    sanitizeCopy: sanitizeCopy,
    livePoolsAnswer: livePoolsAnswer,
    formatPoolLines: formatPoolLines,
    setPoolContext: setPoolContext,
    open: openDrawer,
    close: closeDrawer,
    hide: function () { setHidden(true); },
    show: function () { setHidden(false); },
  };

  root.ShaderAgent = api;
  if (typeof module === "object" && module && module.exports) module.exports = api;

  if (typeof document !== "undefined") {
    if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", mount);
    else mount();
  }
})(typeof globalThis !== "undefined" ? globalThis : this);
