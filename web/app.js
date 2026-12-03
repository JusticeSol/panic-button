import { ethers } from "https://cdn.jsdelivr.net/npm/ethers@6.13.4/+esm";
import { CONFIG } from "./config.js";

const GUARDIAN_ABI = [
  "function register(address safe, uint256 threshold, address[] tokens)",
  "function protect(address token)",
  "function panic()",
  "function addTrusted(address account)",
  "function removeTrusted(address account)",
  "function isActive(address) view returns (bool)",
  "function safeOf(address) view returns (address)",
  "function thresholdOf(address) view returns (uint256)",
  "function tokensOf(address) view returns (address[])",
  "function isTokenActive(address,address) view returns (bool)",
  "function pendingOf(address) view returns (address pendingSafe, uint64 safeAt, uint256 pendingThreshold, uint64 thresholdAt, uint64 exitAt)",
  "event Panic(address indexed user)",
  "event Rescued(address indexed user, address indexed token, address safe, uint256 amount, bool success)",
];
const ERC20_ABI = [
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function mint(address,uint256)",
];
const REACTIVE_ABI = [
  "event Tripped(address indexed user, uint256 indexed originChainId, uint8 reason, uint256 originTxHash)",
  "event RescueRequested(address indexed user, uint256 indexed chainId, address guardian)",
];
const REASONS = ["manual panic", "large transfer to an untrusted address", "approval to an untrusted spender", "Guardian approval revoked"];

const $ = (s) => document.querySelector(s);
const el = (tag, props = {}, ...kids) => {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) k.includes("-") ? n.setAttribute(k, v) : (n[k] = v);
  for (const k of kids) n.append(k);
  return n;
};
const short = (a) => (a ? `${a.slice(0, 6)}…${a.slice(-4)}` : "-");
const chainById = (id) => CONFIG.chains.find((c) => c.id === Number(id));
const chainByKey = (k) => CONFIG.chains.find((c) => c.key === k);

const state = { browser: null, signer: null, account: null, chainId: null, info: {}, meta: {}, alarm: {} };
const readers = Object.fromEntries(
  [...CONFIG.chains, CONFIG.lasna].map((c) => [c.id, new ethers.JsonRpcProvider(c.rpc, c.id, { staticNetwork: true })]),
);

// ------------------------------------------------------------------ ui helpers

let toastTimer;
function toast(msg, error = false) {
  const t = $("#toast");
  t.textContent = msg;
  t.className = error ? "error" : "";
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (t.hidden = true), error ? 8000 : 4000);
}

async function run(label, fn) {
  try {
    toast(`${label}…`);
    await fn();
    toast(`${label}: done`);
    await refresh();
  } catch (e) {
    console.error(e);
    toast(`${label} failed: ${e.shortMessage || e.reason || e.message}`, true);
  }
}

const LAMP = { trip: "lamp-red", rescue: "lamp-green", "": "" };
function feed(kind, chain, text, txHash) {
  const body = el("span", { textContent: text + " " });
  if (txHash) {
    body.append(el("a", { className: "tx", href: `${chain.explorer}/tx/${txHash}`, target: "_blank", rel: "noopener", textContent: "view transaction" }));
  }
  $("#feed").prepend(el("li", {},
    el("span", { className: `lamp ${LAMP[kind] ?? ""}`, "aria-hidden": "true" }),
    el("time", { textContent: new Date().toLocaleTimeString([], { hour12: false }) }),
    el("span", { className: "where", textContent: chain.name }),
    body));
}

// Zones flash red for a short while after they're swept, like an annunciator in alarm.
const ALARM_MS = 45000;
function alarm(chain) {
  state.alarm[chain.key] = Date.now() + ALARM_MS;
  render();
  setTimeout(render, ALARM_MS + 50);
}

// ------------------------------------------------------------------ wallet

async function connect() {
  if (!window.ethereum) return toast("No wallet found. Install MetaMask or Rabby.", true);
  state.browser = new ethers.BrowserProvider(window.ethereum, "any");
  const [account] = await state.browser.send("eth_requestAccounts", []);
  state.account = ethers.getAddress(account);
  state.signer = await state.browser.getSigner();
  state.chainId = Number((await state.browser.getNetwork()).chainId);
  window.ethereum.on?.("accountsChanged", () => location.reload());
  window.ethereum.on?.("chainChanged", (id) => { state.chainId = Number(id); refresh(); });
  $("#connect").textContent = short(state.account);
  startFeed();
  await refresh();
}

async function useChain(chain) {
  if (state.chainId !== chain.id) {
    const hex = "0x" + chain.id.toString(16);
    try {
      await window.ethereum.request({ method: "wallet_switchEthereumChain", params: [{ chainId: hex }] });
    } catch (e) {
      if (e.code !== 4902) throw e;
      await window.ethereum.request({
        method: "wallet_addEthereumChain",
        params: [{ chainId: hex, chainName: chain.name, rpcUrls: [chain.rpc], blockExplorerUrls: [chain.explorer],
          nativeCurrency: { name: "Ether", symbol: chain.currency, decimals: 18 } }],
      });
    }
    state.chainId = chain.id;
  }
  state.browser = new ethers.BrowserProvider(window.ethereum, "any");
  state.signer = await state.browser.getSigner();
  return state.signer;
}

// ------------------------------------------------------------------ reads

async function tokenMeta(chain, address) {
  const key = `${chain.id}:${address.toLowerCase()}`;
  if (!state.meta[key]) {
    const t = new ethers.Contract(address, ERC20_ABI, readers[chain.id]);
    const [symbol, decimals] = await Promise.all([t.symbol().catch(() => "???"), t.decimals().catch(() => 18n)]);
    state.meta[key] = { symbol: String(symbol).slice(0, 12), decimals: Number(decimals) };
  }
  return state.meta[key];
}

async function loadChain(chain) {
  const user = state.account;
  const g = new ethers.Contract(chain.guardian, GUARDIAN_ABI, readers[chain.id]);
  const [active, safe, threshold, listed, pending] = await Promise.all([
    g.isActive(user), g.safeOf(user), g.thresholdOf(user), g.tokensOf(user), g.pendingOf(user),
  ]);
  const addrs = [...new Set([...chain.tokens.map((t) => t.address), ...listed].map((a) => ethers.getAddress(a)))];
  const tokens = await Promise.all(addrs.map(async (address) => {
    const t = new ethers.Contract(address, ERC20_ABI, readers[chain.id]);
    const [meta, bal, allow, prot] = await Promise.all([
      tokenMeta(chain, address), t.balanceOf(user), t.allowance(user, chain.guardian), g.isTokenActive(user, address),
    ]);
    return { address, ...meta, bal, allow, prot };
  }));
  return { active, safe, threshold, pending, tokens };
}

async function refresh() {
  if (!state.account) return;
  await Promise.all(CONFIG.chains.map(async (c) => {
    try { state.info[c.key] = await loadChain(c); } catch (e) { console.error(e); state.info[c.key] = { error: e.shortMessage || e.message }; }
  }));
  render();
}

// ------------------------------------------------------------------ render

function zoneState(c, i) {
  if (!state.account) return ["", "lamp", "Not connected"];
  if (!i) return ["", "lamp", "Reading…"];
  if (i.error) return ["", "lamp", "No signal"];
  if ((state.alarm[c.key] ?? 0) > Date.now()) return ["is-alarm", "lamp lamp-red lamp-blink", "Swept"];
  if (!i.active) return ["", "lamp", "Not protected"];
  if (i.pending.safeAt > 0n || i.pending.thresholdAt > 0n || i.pending.exitAt > 0n) return ["is-pending", "lamp lamp-amber", "Change pending"];
  return ["is-normal", "lamp lamp-green", "Normal"];
}

const when = (s) => new Date(Number(s) * 1000).toLocaleString([], { dateStyle: "medium", timeStyle: "short" });

function render() {
  const wrap = $("#chains");
  wrap.replaceChildren();
  let anyActive = false;
  for (const c of CONFIG.chains) {
    const i = state.info[c.key];
    const [zoneClass, lampClass, label] = zoneState(c, i);
    const zone = el("article", { className: `zone ${zoneClass}` });
    zone.append(el("div", { className: "zone-head" },
      el("span", { className: lampClass, "aria-hidden": "true" }),
      el("h3", { textContent: c.name + (state.chainId === c.id ? " (your wallet is here)" : "") }),
      el("span", { className: "zone-state", textContent: label })));
    wrap.append(zone);
    if (!i) continue;
    if (i.error) { zone.append(el("p", { className: "zone-empty", textContent: `Couldn't reach ${c.name}: ${i.error}` })); continue; }
    anyActive ||= i.active;

    if (i.active) {
      const dl = el("dl");
      const add = (k, v, mono) => dl.append(el("dt", { textContent: k }), el("dd", { className: mono ? "hex" : "", textContent: v }));
      add("Safe", i.safe, true);
      add("Tripwire", `${Number(ethers.formatUnits(i.threshold, 18)).toLocaleString()} tokens`);
      if (i.pending.safeAt > 0n) add("New safe", `${short(i.pending.pendingSafe)} from ${when(i.pending.safeAt)}`);
      if (i.pending.thresholdAt > 0n) add("New tripwire", `${ethers.formatUnits(i.pending.pendingThreshold, 18)} from ${when(i.pending.thresholdAt)}`);
      if (i.pending.exitAt > 0n) add("Leaving", `from ${when(i.pending.exitAt)}`);
      zone.append(dl);
    } else {
      zone.append(el("p", { className: "zone-empty", textContent: `Use "Protect on ${c.name}" below to arm this zone.` }));
    }

    if (!i.tokens.length) continue;
    const head = el("tr", {},
      el("th", { textContent: "Token" }),
      el("th", { className: "num", textContent: "In wallet" }),
      el("th", { className: "num hide-sm", textContent: "Approved" }),
      el("th", { className: "num", textContent: "Guarded" }));
    const table = el("table", {}, head);
    for (const t of i.tokens) {
      const approved = t.allow >= ethers.MaxUint256 / 2n ? "Unlimited" : Number(ethers.formatUnits(t.allow, t.decimals)).toLocaleString();
      table.append(el("tr", {},
        el("td", { textContent: t.symbol, title: t.address }),
        el("td", { className: "num", textContent: Number(ethers.formatUnits(t.bal, t.decimals)).toLocaleString() }),
        el("td", { className: "num hide-sm", textContent: approved }),
        el("td", { className: `num ${t.prot ? "guard-on" : "guard-off"}`, textContent: t.prot ? "Yes" : "No" })));
    }
    zone.append(table);
  }

  const cur = chainById(state.chainId);
  const armed = Boolean(cur && state.info[cur.key]?.active);
  $("#cover").disabled = !armed;
  if (!armed) closeCover();
  $("#panic-hint").textContent = !state.account
    ? "Connect your wallet to arm the button."
    : armed
      ? `Your wallet is on ${cur.name}. Pressing sweeps it in the same transaction, then Reactive Network sweeps your other zones.`
      : anyActive
        ? "Switch your wallet to a chain where you're protected to arm the button."
        : "Protect your tokens below to arm the button.";
}

// ------------------------------------------------------------------ call point: lift cover, then press

let coverTimer;
function openCover() {
  $("#callpoint").classList.add("open");
  $("#cover").setAttribute("aria-expanded", "true");
  $("#cover").tabIndex = -1;
  $("#panic").disabled = false;
  $("#panic").tabIndex = 0;
  $("#panic").focus();
  clearTimeout(coverTimer);
  coverTimer = setTimeout(closeCover, 10000); // drops back over the button if not pressed
}
function closeCover() {
  clearTimeout(coverTimer);
  $("#callpoint").classList.remove("open");
  $("#cover").setAttribute("aria-expanded", "false");
  $("#cover").tabIndex = 0;
  $("#panic").disabled = true;
  $("#panic").tabIndex = -1;
}

// ------------------------------------------------------------------ actions

async function setup(chain) {
  const safe = $("#safe").value.trim();
  if (!ethers.isAddress(safe)) throw new Error("Enter a valid safe address");
  if (ethers.getAddress(safe) === state.account) throw new Error("The safe must be a different wallet from this one");
  const threshold = ethers.parseUnits($("#threshold").value || "0", 18);
  const extra = $("#extra-token").value.trim();
  const tokens = [...chain.tokens.map((t) => t.address), ...(ethers.isAddress(extra) ? [extra] : [])];
  if (!tokens.length) throw new Error("No tokens to protect");

  const signer = await useChain(chain);
  for (const address of tokens) {
    const t = new ethers.Contract(address, ERC20_ABI, signer);
    if ((await t.allowance(state.account, chain.guardian)) < ethers.MaxUint256 / 2n) {
      toast(`Approve ${(await tokenMeta(chain, address)).symbol} to the Guardian…`);
      await (await t.approve(chain.guardian, ethers.MaxUint256)).wait();
    }
  }
  const g = new ethers.Contract(chain.guardian, GUARDIAN_ABI, signer);
  if (await g.isActive(state.account)) {
    for (const address of tokens) {
      if (!(await g.isTokenActive(state.account, address))) await (await g.protect(address)).wait();
    }
  } else {
    toast("Register with the Guardian…");
    const tx = await g.register(safe, threshold, tokens);
    await tx.wait();
    feed("", chain, "Registered. Reactive Network is now watching your tokens.", tx.hash);
  }
}

async function panic() {
  const chain = chainById(state.chainId);
  const push = $("#panic");
  clearTimeout(coverTimer);
  push.classList.add("busy");
  push.textContent = "Sweeping…";
  try {
    const signer = await useChain(chain);
    const tx = await new ethers.Contract(chain.guardian, GUARDIAN_ABI, signer).panic();
    feed("trip", chain, "You pressed the panic button.", tx.hash);
    await tx.wait();
  } finally {
    push.classList.remove("busy");
    push.textContent = "Sweep now";
    closeCover();
  }
}

async function faucet() {
  const chain = chainById(state.chainId);
  if (!chain) throw new Error("Switch to Base Sepolia or Unichain Sepolia");
  const signer = await useChain(chain);
  for (const t of chain.tokens) {
    await (await new ethers.Contract(t.address, ERC20_ABI, signer).mint(state.account, ethers.parseUnits("1000", 18))).wait();
  }
}

async function trust(add) {
  const chain = chainById(state.chainId);
  if (!chain) throw new Error("Switch to Base Sepolia or Unichain Sepolia");
  const who = $("#trusted").value.trim();
  if (!ethers.isAddress(who)) throw new Error("Enter a valid address");
  const g = new ethers.Contract(chain.guardian, GUARDIAN_ABI, await useChain(chain));
  await (await (add ? g.addTrusted(who) : g.removeTrusted(who))).wait();
}

// ------------------------------------------------------------------ live feed

function startFeed() {
  const userTopic = ethers.zeroPadValue(state.account, 32);
  const gi = new ethers.Interface(GUARDIAN_ABI);
  const ri = new ethers.Interface(REACTIVE_ABI);
  const sources = [
    ...CONFIG.chains.map((c) => ({ chain: c, address: c.guardian, iface: gi, topics: [[gi.getEvent("Panic").topicHash, gi.getEvent("Rescued").topicHash], userTopic] })),
    { chain: CONFIG.lasna, address: CONFIG.reactive, iface: ri, topics: [[ri.getEvent("Tripped").topicHash, ri.getEvent("RescueRequested").topicHash], userTopic] },
  ];
  for (const s of sources) {
    let from = null;
    const tick = async () => {
      try {
        const p = readers[s.chain.id];
        const latest = await p.getBlockNumber();
        if (from === null) from = latest + 1;
        if (latest >= from) {
          const logs = await p.getLogs({ address: s.address, topics: s.topics, fromBlock: from, toBlock: latest });
          from = latest + 1;
          for (const log of logs) await onLog(s, s.iface.parseLog(log), log);
        }
      } catch (e) { console.warn(s.chain.name, e.message); }
      setTimeout(tick, 1500);
    };
    tick();
  }
}

async function onLog(s, ev, log) {
  if (ev.name === "Panic") {
    alarm(s.chain);
    return feed("trip", s.chain, "Panic received. This chain was swept in the same transaction.", log.transactionHash);
  }
  if (ev.name === "Tripped") {
    const origin = chainById(ev.args.originChainId);
    return feed("trip", s.chain, `Reactive Network decided to sweep: ${REASONS[Number(ev.args.reason)] ?? "unknown reason"} on ${origin?.name ?? ev.args.originChainId}.`, log.transactionHash);
  }
  if (ev.name === "RescueRequested") {
    return feed("", s.chain, `Sent a rescue to ${chainById(ev.args.chainId)?.name ?? ev.args.chainId}.`, log.transactionHash);
  }
  if (ev.name === "Rescued") {
    const m = await tokenMeta(s.chain, ev.args.token);
    const amt = Number(ethers.formatUnits(ev.args.amount, m.decimals)).toLocaleString();
    alarm(s.chain);
    feed(ev.args.success ? "rescue" : "trip", s.chain,
      ev.args.success ? `Moved ${amt} ${m.symbol} to your safe ${short(ev.args.safe)}.` : `Couldn't move ${m.symbol}: the token refused the transfer.`,
      log.transactionHash);
    refresh();
  }
}

// ------------------------------------------------------------------ wire up

$("#connect").onclick = () => connect().catch((e) => toast(e.shortMessage || e.message, true));
$("#cover").onclick = openCover;
$("#panic").onclick = () => run("Sweep", panic);
document.addEventListener("keydown", (e) => { if (e.key === "Escape") closeCover(); });
$("#faucet").onclick = () => run("Mint demo tokens", faucet);
$("#trust-add").onclick = () => run("Trust address", () => trust(true));
$("#trust-remove").onclick = () => run("Remove trust", () => trust(false));
document.querySelectorAll("[data-setup]").forEach((b) => {
  b.onclick = () => run(`Protect on ${chainByKey(b.dataset.setup).name}`, () => setup(chainByKey(b.dataset.setup)));
});
if (!CONFIG.reactive) toast("web/config.js has no addresses yet. Run script/deploy.sh first.", true);
render();
setInterval(() => state.account && refresh(), 10000);
