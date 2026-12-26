"use strict";
// The server's log is the truth. The only thing kept here is the outbox: messages it has not confirmed yet.
const $ = (id) => document.getElementById(id);
const OUTBOX = "outbox";
let outbox = stored();
let first = null; // the oldest entry on the page, or null before the first read
let last = null; // the newest entry on the page, or null before the first read
let asked = 0; // the newest owner entry
let answered = 0; // the newest owner entry that has a reply
let waiting = null;
let sending = false;
let loadingOlder = false;

function stored() {
  try {
    const kept = JSON.parse(localStorage.getItem(OUTBOX));
    return Array.isArray(kept) ? kept.filter((m) => typeof m?.id === "string" && typeof m.body === "string") : [];
  } catch {
    return [];
  }
}

const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const link = (text) => { $("link").textContent = text; };

function newId() {
  const b = crypto.getRandomValues(new Uint8Array(16));
  const h = Array.from(b, (n) => n.toString(16).padStart(2, "0")).join("");
  return [h.slice(0, 8), h.slice(8, 12), h.slice(12, 16), h.slice(16, 20), h.slice(20)].join("-");
}

// An event can carry a long report, so only its first line shows until it is opened.
function folded(body) {
  const [head, ...rest] = body.split("\n");
  const text = document.createElement("details");
  const line = document.createElement("summary");
  const more = document.createElement("p");
  line.textContent = head;
  more.textContent = rest.join("\n");
  text.append(line, more);
  return text;
}

function plain(body) {
  const text = document.createElement("p");
  text.textContent = body;
  return text;
}

function bubble(kind, body, note) {
  const item = document.createElement("li");
  const text = (kind === "event" || kind === "action") && body.includes("\n") ? folded(body) : plain(body);
  const foot = document.createElement("time");
  item.className = kind;
  foot.className = "note";
  foot.textContent = note;
  item.append(text, foot);
  return item;
}

function clock(at) {
  const when = new Date(at);
  const today = when.toDateString() === new Date().toDateString();
  return when.toLocaleString([], today ? { timeStyle: "short" } : { dateStyle: "medium", timeStyle: "short" });
}

function drawOutbox() {
  document.querySelectorAll("li[data-unsent]").forEach((item) => item.remove());
  for (const message of outbox) {
    const item = bubble("owner", message.body, message.kept ? "Sent" : "Sending…");
    item.dataset.unsent = message.id;
    $("log").append(item);
  }
}

function keepOutbox() {
  drawOutbox();
  try {
    localStorage.setItem(OUTBOX, JSON.stringify(outbox));
  } catch {
    link("Keep this page open until your messages are sent: this phone has no room to store them.");
  }
}

function showOlder() {
  $("older").hidden = first === null || first <= 1;
}

function draw(entries) {
  const chat = $("chat");
  const atEnd = chat.scrollHeight - chat.scrollTop - chat.clientHeight < 80;
  for (const entry of entries) {
    if (first === null || entry.seq < first) first = entry.seq;
    if (last !== null && entry.seq <= last) continue;
    last = entry.seq;
    if (entry.kind === "owner") asked = Math.max(asked, entry.seq);
    if (entry.answers !== null) answered = Math.max(answered, entry.answers);
    if (entry.kind === "quiet") continue;
    outbox = outbox.filter((message) => message.id !== entry.id);
    $("log").append(bubble(entry.kind, entry.body, clock(entry.at)));
  }
  if (last === null) last = 0;
  if (entries.length) keepOutbox();
  $("thinking").hidden = asked <= answered;
  if (atEnd) chat.scrollTop = chat.scrollHeight;
  showOlder();
}

function prepend(entries) {
  const chat = $("chat");
  const log = $("log");
  const older = entries.filter((entry) => entry.seq < first).sort((a, b) => a.seq - b.seq);
  if (!older.length) { showOlder(); return; }
  const height = chat.scrollHeight;
  const end = log.firstElementChild;
  for (const entry of older) {
    if (entry.seq < first) first = entry.seq;
    if (entry.kind === "owner") asked = Math.max(asked, entry.seq);
    if (entry.answers !== null) answered = Math.max(answered, entry.answers);
    if (entry.kind === "quiet") continue;
    outbox = outbox.filter((message) => message.id !== entry.id);
    log.insertBefore(bubble(entry.kind, entry.body, clock(entry.at)), end);
  }
  $("thinking").hidden = asked <= answered;
  keepOutbox();
  chat.scrollTop += chat.scrollHeight - height;
  showOlder();
}

let notifyChecked = false;

function show(paired) {
  $("chat").hidden = $("compose").hidden = !paired;
  $("pair").hidden = paired;
  if (!paired) {
    $("notify").hidden = true;
    notifyChecked = false;
    return;
  }
  if (!notifyChecked) {
    notifyChecked = true;
    pushOn();
  }
}

async function ask(path, options, limit, track = true) {
  const control = new AbortController();
  const timer = setTimeout(() => control.abort(), limit);
  if (track && options.method === undefined) waiting = control;
  try {
    const answer = await fetch(path, { ...options, signal: control.signal });
    return { status: answer.status, body: await answer.json() };
  } finally {
    clearTimeout(timer);
  }
}

const send = (path, body) =>
  ask(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }, 30000);

async function flush() {
  if (sending) return;
  sending = true;
  try {
    for (;;) {
      const next = outbox.find((message) => !message.kept);
      if (!next) return;
      try {
        const { status, body } = await send("/entries", { id: next.id, body: next.body });
        if (status === 401) return show(false);
        if (status >= 500) { await pause(3000); continue; }
        if (status === 200 && !Number.isInteger(body.seq)) throw new Error("not an answer from Boss");
        next.kept = status === 200;
        if (!next.kept) {
          link("Not sent: " + body.error);
          $("text").value = [next.body, $("text").value].filter(Boolean).join("\n");
        }
        // A kept message stays visible until the log shows it.
        outbox = outbox.filter((message) => message !== next || (next.kept && last < body.seq));
        keepOutbox();
      } catch {
        await pause(3000);
      }
    }
  } finally {
    sending = false;
  }
}

async function follow() {
  for (;;) {
    try {
      const { status, body } = await ask(last === null ? "/entries" : "/entries?after=" + last, {}, 40000);
      if (status === 401) { link(""); return show(false); }
      if (status !== 200) throw new Error(body.error);
      show(true);
      link("");
      draw(body.entries);
      flush();
    } catch (problem) {
      if (problem.name !== "AbortError") { link("Reconnecting…"); await pause(2000); }
    }
  }
}

async function older() {
  if (loadingOlder || first === null || first <= 1) return;
  loadingOlder = true;
  $("older").disabled = true;
  try {
    const { status, body } = await ask("/entries?before=" + first, {}, 30000, false);
    if (status === 401) { link(""); return show(false); }
    if (status !== 200) throw new Error(body.error);
    link("");
    prepend(body.entries);
  } catch (problem) {
    if (problem.name !== "AbortError") link("Could not load older messages. Try again.");
  } finally {
    loadingOlder = false;
    $("older").disabled = false;
    showOlder();
  }
}

$("older").addEventListener("click", older);

$("compose").addEventListener("submit", (event) => {
  event.preventDefault();
  const body = $("text").value;
  if (!body.trim()) return;
  outbox.push({ id: newId(), body });
  $("text").value = "";
  $("text").style.height = "";
  keepOutbox();
  $("chat").scrollTop = $("chat").scrollHeight;
  flush();
});

$("text").addEventListener("input", (event) => {
  event.target.style.height = "";
  event.target.style.height = event.target.scrollHeight + 2 + "px";
});

$("pair").addEventListener("submit", async (event) => {
  event.preventDefault();
  $("refused").textContent = "";
  try {
    const { status, body } = await send("/pair", { code: $("code").value });
    if (status !== 200) { $("refused").textContent = body.error; return; }
    $("code").value = "";
    follow();
  } catch {
    $("refused").textContent = "Boss did not answer. Try again.";
  }
});

function b64urlBytes(text) {
  const pad = "=".repeat((4 - (text.length % 4)) % 4);
  const raw = atob(text.replace(/-/g, "+").replace(/_/g, "/") + pad);
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

function canPush() {
  return window.isSecureContext && "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
}

async function pushOn() {
  if (!canPush()) {
    $("notify").hidden = true;
    return;
  }
  try {
    const registration = await navigator.serviceWorker.register("/sw.js");
    if (Notification.permission === "denied") {
      $("notify").hidden = true;
      return;
    }
    const current = await registration.pushManager.getSubscription();
    if (Notification.permission === "granted" && current) {
      const { status } = await send("/push/subscription", current.toJSON());
      if (status === 200) {
        $("notify").hidden = true;
        return;
      }
    }
    $("notify").hidden = false;
  } catch {
    $("notify").hidden = true;
  }
}

async function enablePush() {
  try {
    const permission = await Notification.requestPermission();
    if (permission !== "granted") {
      link("Notifications are off in this browser.");
      return;
    }
    await navigator.serviceWorker.register("/sw.js");
    const registration = await navigator.serviceWorker.ready;
    const { status, body } = await ask("/push/key", {}, 10000);
    if (status !== 200) throw new Error(body.error);
    let subscription = await registration.pushManager.getSubscription();
    if (!subscription) {
      subscription = await registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: b64urlBytes(body.key) });
    }
    const saved = await send("/push/subscription", subscription.toJSON());
    if (saved.status !== 200) throw new Error(saved.body.error);
    $("notify").hidden = true;
    link("Notifications on.");
  } catch (problem) {
    link(problem.message || "Could not enable notifications.");
  }
}

$("notify").addEventListener("click", enablePush);

// A phone suspends the page and may leave a dead request behind, so start a new one on return.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && waiting) waiting.abort();
});

drawOutbox();
follow();
