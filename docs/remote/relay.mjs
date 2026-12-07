// Bellhop Remote: crypto and protocol helpers (section 3 of docs/plans/bellhop-phone-relay.md),
// followed by the browser-only page wiring. The helpers are pure over
// globalThis.crypto.subtle so Node can run them against the section 6.1 vectors.
// No third-party code. The page never stores, shows or logs the pairing secret.

const enc = new TextEncoder();
const dec = new TextDecoder("utf-8", { fatal: true });

const HKDF_SALT = "bellhop-relay-v1";
const DEFAULT_SERVER = "https://ntfy.sh";
const B64URL = /^[A-Za-z0-9_-]*$/;
const RID = /^[A-Za-z0-9_-]{1,64}$/;

function subtle() {
  return globalThis.crypto.subtle;
}

// ---------- encodings ----------

export function toBase64url(bytes) {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromBase64url(text) {
  if (typeof text !== "string" || !B64URL.test(text) || text.length % 4 === 1) {
    throw new Error("invalid base64url");
  }
  const pad = "=".repeat((4 - (text.length % 4)) % 4);
  const bin = atob(text.replace(/-/g, "+").replace(/_/g, "/") + pad);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

export function toHex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

// RFC 4648 base32, lowercase, no padding.
export function toBase32(bytes) {
  const alphabet = "abcdefghijklmnopqrstuvwxyz234567";
  let out = "";
  let acc = 0;
  let bits = 0;
  for (const b of bytes) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5) {
      out += alphabet[(acc >>> (bits - 5)) & 31];
      bits -= 5;
    }
    acc &= (1 << bits) - 1;
  }
  if (bits > 0) out += alphabet[(acc << (5 - bits)) & 31];
  return out;
}

export async function sha256Hex(text) {
  const bytes = typeof text === "string" ? enc.encode(text) : text;
  return toHex(new Uint8Array(await subtle().digest("SHA-256", bytes)));
}

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

// ---------- fragment ----------

// Routes, all by fragment: "#v=1&s=..." pairs, "#r=<rid>" shows one request, nothing lists.
// Throws on anything else so the page never acts on a half-understood link.
export function parseFragment(hash) {
  const raw = String(hash ?? "").replace(/^#/, "");
  if (raw === "") return { kind: "list" };

  const params = new Map();
  for (const pair of raw.split("&")) {
    const eq = pair.indexOf("=");
    if (eq < 1) throw new Error("malformed fragment");
    const key = pair.slice(0, eq);
    if (params.has(key)) throw new Error("duplicate fragment key");
    params.set(key, decodeURIComponent(pair.slice(eq + 1)));
  }

  if (params.has("r") && !params.has("v") && !params.has("s")) {
    const rid = params.get("r");
    if (params.size !== 1 || !RID.test(rid)) throw new Error("malformed request id");
    return { kind: "request", rid };
  }

  if (params.get("v") !== "1") throw new Error("unsupported version");
  const allowed = new Set(["v", "s", "u", "t"]);
  for (const key of params.keys()) {
    if (!allowed.has(key)) throw new Error("unknown fragment key");
  }
  if (!params.has("s")) throw new Error("missing secret");

  let secret;
  try {
    secret = fromBase64url(params.get("s"));
  } catch {
    throw new Error("malformed secret");
  }
  if (secret.length !== 32) throw new Error("secret must be 32 bytes");

  return {
    kind: "pair",
    secret,
    server: params.has("u") ? normalizeServer(params.get("u")) : DEFAULT_SERVER,
    token: params.has("t") ? params.get("t") : null,
  };
}

export function normalizeServer(value) {
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new Error("invalid server URL");
  }
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) {
    throw new Error("server must be a plain https URL");
  }
  return url.origin + url.pathname.replace(/\/+$/, "");
}

// ---------- derivation ----------

async function hkdf(secret, label, length) {
  const base = await subtle().importKey("raw", secret, "HKDF", false, ["deriveBits"]);
  const bits = await subtle().deriveBits(
    { name: "HKDF", hash: "SHA-256", salt: enc.encode(HKDF_SALT), info: enc.encode(label) },
    base,
    length * 8,
  );
  return new Uint8Array(bits);
}

// Derives everything from S (32 bytes). K_enc and K_ack come back as non-extractable CryptoKeys.
export async function deriveAll(secret) {
  if (!(secret instanceof Uint8Array) || secret.length !== 32) {
    throw new Error("secret must be 32 bytes");
  }
  const topic = async (label) => "bh" + toBase32(await hkdf(secret, label, 20));
  const encBytes = await hkdf(secret, "enc", 32);
  const ackBytes = await hkdf(secret, "ack", 32);
  const kEnc = await subtle().importKey("raw", encBytes, "AES-GCM", false, ["encrypt", "decrypt"]);
  const kAck = await subtle().importKey(
    "raw",
    ackBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
  encBytes.fill(0);
  ackBytes.fill(0);
  return {
    pid: toHex(await hkdf(secret, "pid", 8)),
    topics: {
      alert: await topic("topic-alert"),
      data: await topic("topic-data"),
      reply: await topic("topic-reply"),
    },
    kEnc,
    kAck,
  };
}

// ---------- box ----------

function boxAad(pid, kind) {
  return enc.encode(`bellhop-v1|${pid}|${kind}`);
}

// body = base64url(nonce(12) || ciphertext || tag(16)). The nonce is random unless a test pins it.
export async function sealBox(kEnc, pid, kind, plaintext, nonce = globalThis.crypto.getRandomValues(new Uint8Array(12))) {
  const data = typeof plaintext === "string" ? enc.encode(plaintext) : plaintext;
  const sealed = new Uint8Array(
    await subtle().encrypt({ name: "AES-GCM", iv: nonce, additionalData: boxAad(pid, kind), tagLength: 128 }, kEnc, data),
  );
  return toBase64url(concat(nonce, sealed));
}

// Returns the exact plaintext bytes. Rejects if the box was altered, is for another pairing or
// another message kind, or is too short to hold a nonce and tag.
export async function openBoxBytes(kEnc, pid, kind, body) {
  const bytes = fromBase64url(body);
  if (bytes.length < 12 + 16) throw new Error("box too short");
  return new Uint8Array(
    await subtle().decrypt(
      { name: "AES-GCM", iv: bytes.slice(0, 12), additionalData: boxAad(pid, kind), tagLength: 128 },
      kEnc,
      bytes.slice(12),
    ),
  );
}

// The plaintext as a string (UTF-8, strictly decoded).
export async function openBox(kEnc, pid, kind, body) {
  return dec.decode(await openBoxBytes(kEnc, pid, kind, body));
}

// ---------- pairing ----------

export async function generateSigningKey() {
  return subtle().generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign", "verify"]);
}

export async function exportPublicKey(publicKey) {
  return new Uint8Array(await subtle().exportKey("raw", publicKey));
}

export async function importPublicKey(raw) {
  return subtle().importKey("raw", raw, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]);
}

// The hello object for topic-reply:
// {"v":1,"t":"hello","p":pid,"box":AES-GCM({"n":...,"pub":...})} (keys sorted, as Swift emits them). `nonce` pins the AES nonce in tests.
export async function sealHello(kEnc, pid, publicKeyRaw, pairingNonce, nonce) {
  const plain = JSON.stringify({ n: toBase64url(pairingNonce), pub: toBase64url(publicKeyRaw) });
  return { v: 1, t: "hello", p: pid, box: await sealBox(kEnc, pid, "hello", plain, nonce) };
}

// ---------- pairing code (3.3 step 4) ----------
// The Mac commits to a 32-byte nonce before it sees the phone's key, then reveals it. Neither
// side can pick its half of the six digits after seeing the other's, so a holder of the QR who
// controls the relay cannot search for a key that makes the codes agree.

const PAIRING_NONCE_LENGTH = 32;

export async function pairingCommitment(nMac) {
  return sha256Hex(concat(enc.encode("bellhop-commit-v1"), nMac));
}

// Six digits: first four bytes, big-endian, of SHA256("bellhop-sas-v2" || nMac || nPhone || pub),
// modulo 1,000,000, zero-padded.
export async function pairingCode(nMac, nPhone, publicKeyRaw) {
  if (nMac.length !== PAIRING_NONCE_LENGTH || nPhone.length !== PAIRING_NONCE_LENGTH || publicKeyRaw.length !== 65) {
    throw new Error("bad pairing input");
  }
  const digest = new Uint8Array(
    await subtle().digest("SHA-256", concat(enc.encode("bellhop-sas-v2"), nMac, nPhone, publicKeyRaw)),
  );
  const n = ((digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3]) >>> 0;
  return String(n % 1_000_000).padStart(6, "0");
}

export function sealCommit(kEnc, pid, commitment, nonce) {
  return sealBox(kEnc, pid, "commit", JSON.stringify({ c: commitment }), nonce);
}

export function sealReveal(kEnc, pid, nMac, nonce) {
  return sealBox(kEnc, pid, "reveal", JSON.stringify({ n: toBase64url(nMac) }), nonce);
}

// Every distinct commitment on the data topic. Exactly one is acceptable.
export async function readCommits(pairing, bodies) {
  const found = new Set();
  for (const body of bodies) {
    if (body.trimStart().startsWith("{")) continue;
    try {
      const obj = JSON.parse(await openBox(pairing.kEnc, pairing.pid, "commit", body.trim()));
      if (Object.keys(obj).length === 1 && /^[0-9a-f]{64}$/.test(obj.c)) found.add(obj.c);
    } catch {
      // Not a commitment for this pairing.
    }
  }
  return found;
}

// The commitment to use, or why there is none: "none" yet, or "multiple" (more than one device
// answered, so the pairing is abandoned).
export async function chooseCommit(pairing, bodies) {
  const found = await readCommits(pairing, bodies);
  if (found.size === 0) return { error: "none" };
  if (found.size > 1) return { error: "multiple" };
  return { commit: [...found][0] };
}

// The revealed nonce of the first reveal on the topic: it must be 32 bytes and match `commit`.
// `{nMac}` on success, `{error:"none"}` before any reveal, `{error:"mismatch"}` when it does not
// check out (the pairing is abandoned).
export async function findReveal(pairing, commit, bodies) {
  for (const body of bodies) {
    if (body.trimStart().startsWith("{")) continue;
    let nMac;
    try {
      const obj = JSON.parse(await openBox(pairing.kEnc, pairing.pid, "reveal", body.trim()));
      if (Object.keys(obj).length !== 1) continue;
      nMac = fromBase64url(obj.n);
    } catch {
      continue;
    }
    if (nMac.length !== PAIRING_NONCE_LENGTH || (await pairingCommitment(nMac)) !== commit) {
      return { error: "mismatch" };
    }
    return { nMac };
  }
  return { error: "none" };
}

// One run of pairing on the phone: a fresh key pair and nonce, a single commitment, a single hello.
// Once the hello is sent nothing may be retried in place: the relay has seen this key and nonce,
// and if the Mac's reveal could be withheld and the person asked to "try again", an attacker could
// search for a commitment that makes both codes agree. So after the hello a failure ends the
// session, wipes the nonce, and the person starts again from the Mac (a fresh QR, so a fresh
// secret, and a fresh `startPairing`). A second, different commitment is also fatal.
export async function startPairing() {
  const keys = await generateSigningKey();
  const session = {
    keys,
    publicRaw: await exportPublicKey(keys.publicKey),
    nPhone: globalThis.crypto.getRandomValues(new Uint8Array(PAIRING_NONCE_LENGTH)),
    commit: null,
    helloSent: false,
    dead: false,
    // Waiting for the first commitment may be retried; nothing else may.
    canRetry() {
      return !session.helloSent && !session.dead;
    },
    // The one commitment for this QR: `{commit}`, `{error:"none"}` or, if a second distinct value
    // ever appears (now or on a later look), `{error:"multiple"}` and the session is over.
    async takeCommit(link, bodies) {
      if (session.dead) return { error: "dead" };
      const found = await readCommits(link, bodies);
      if (session.commit) found.add(session.commit);
      if (found.size > 1) {
        session.interrupt();
        return { error: "multiple" };
      }
      if (found.size === 0) return { error: "none" };
      session.commit = [...found][0];
      return { commit: session.commit };
    },
    // Call before the hello is published: a publish that throws may still have been delivered.
    markHelloSent() {
      session.helloSent = true;
    },
    interrupt() {
      session.dead = true;
      session.nPhone.fill(0);
      session.keys = null;
      session.publicRaw = null;
    },
  };
  return session;
}

// A pairing record is added only when no record for that pid exists: never an overwrite.
export function canAddPairing(existingPids, pid) {
  return !existingPids.includes(pid);
}

// The page refuses to run inside a frame: a framing page could click for the user. Cross-origin
// access to window.top can throw, which also counts as framed.
export function isFramed(win) {
  try {
    return win.top !== win.self;
  } catch {
    return true;
  }
}

// ---------- reply and ack ----------

export function replyMessage({ pid, rid, d, sid, digest, exp, ct }) {
  return `bellhop-reply-v2\n${pid}\n${rid}\n${d}\n${sid}\n${digest}\n${exp}\n${ct}`;
}

// Signs a decision. sid, digest, exp and ct come from the decrypted request (ct is the SHA-256 of
// its exact plaintext) and are not sent; the Mac checks the signature against its own copy.
// Returns the reply for topic-reply.
export async function signReply(privateKey, fields) {
  if (fields.d !== "allow" && fields.d !== "deny") throw new Error("decision must be allow or deny");
  if (!/^[0-9a-f]{64}$/.test(fields.ct)) throw new Error("ct must be a SHA-256 hex digest");
  const sig = new Uint8Array(
    await subtle().sign({ name: "ECDSA", hash: "SHA-256" }, privateKey, enc.encode(replyMessage(fields))),
  );
  return { v: 1, t: "reply", p: fields.pid, rid: fields.rid, d: fields.d, sig: toBase64url(sig) };
}

export async function verifyReply(publicKey, fields, sigBase64url) {
  return subtle().verify(
    { name: "ECDSA", hash: "SHA-256" },
    publicKey,
    fromBase64url(sigBase64url),
    enc.encode(replyMessage(fields)),
  );
}

export function ackMessage(pid, rid, result) {
  return `bellhop-ack-v1\n${pid}\n${rid}\n${result}`;
}

export async function ackMac(kAck, pid, rid, result) {
  return toBase64url(new Uint8Array(await subtle().sign("HMAC", kAck, enc.encode(ackMessage(pid, rid, result)))));
}

// True only for an ack whose MAC verifies under K_ack for this pairing and request.
// Never throws: anything malformed is simply not a valid ack.
export async function verifyAck(kAck, pid, ack) {
  try {
    if (!ack || ack.v !== 1 || ack.t !== "ack" || ack.p !== pid) return false;
    if (typeof ack.rid !== "string" || typeof ack.mac !== "string") return false;
    if (!["applied", "late", "rejected"].includes(ack.r)) return false;
    return await subtle().verify(
      "HMAC",
      kAck,
      fromBase64url(ack.mac),
      enc.encode(ackMessage(pid, ack.rid, ack.r)),
    );
  } catch {
    return false;
  }
}

// ---------- request details ----------

const CATEGORY_LABELS = {
  edit: "Edits a file in the project",
  read: "Reads a file in the project",
  net: "Uses the network or an outside tool",
  // The Mac's practice request, sent before it turns on approvals. It runs nothing.
  test: "Practice. Nothing runs on your Mac.",
};

export function categoryLabel(cat) {
  return CATEGORY_LABELS[cat] ?? "Unrecognised request";
}

// Strict shape check on a decrypted request. Returns the request or throws.
export function parseRequest(plaintext) {
  const r = JSON.parse(plaintext);
  const strings = ["rid", "sid", "agent", "title", "where", "tool", "show", "digest"];
  const ok =
    r && r.v === 1 && r.t === "req" &&
    strings.every((k) => typeof r[k] === "string") &&
    Object.hasOwn(CATEGORY_LABELS, r.cat) &&
    RID.test(r.rid) &&
    Number.isSafeInteger(r.exp);
  if (!ok) throw new Error("malformed request");
  return r;
}

// ---------- ntfy ----------

function ntfyHeaders(token) {
  return token ? { Authorization: `Bearer ${token}` } : {};
}

async function ntfyFetch(url, init, timeoutMs = 8000) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      ...init,
      signal: ctl.signal,
      cache: "no-store",
      credentials: "omit",
      redirect: "error",
      referrerPolicy: "no-referrer",
    });
    if (!res.ok) throw new Error(`relay answered ${res.status}`);
    return res;
  } finally {
    clearTimeout(timer);
  }
}

export async function publish(pairing, topic, object) {
  await ntfyFetch(`${pairing.server}/${topic}`, {
    method: "POST",
    headers: ntfyHeaders(pairing.token),
    body: JSON.stringify(object),
  });
}

// Reads a topic's cache and closes. Returns the message bodies, oldest first.
export async function poll(pairing, topic, since = "10m") {
  const res = await ntfyFetch(
    `${pairing.server}/${topic}/json?poll=1&since=${encodeURIComponent(since)}`,
    { method: "GET", headers: ntfyHeaders(pairing.token) },
  );
  const bodies = [];
  for (const line of (await res.text()).split("\n")) {
    if (!line.trim()) continue;
    try {
      const ev = JSON.parse(line);
      if (ev.event === "message" && typeof ev.message === "string") bodies.push(ev.message);
    } catch {
      // Not JSON: not ours. The relay is untrusted; skip it.
    }
  }
  return bodies;
}

// Sorts data-topic bodies into requests that decrypt and acks that verify. A request is the bare
// base64url box and nothing else (3.4): a body that starts with "{" can only be an ack, so a
// wrapped request is ignored rather than parsed. Each request carries `ct`, the SHA-256 of its
// exact plaintext, which the reply signature covers. A rid that arrives with two different
// plaintexts (someone holding the QR re-sealed it) is in `conflicts` and in neither map entry:
// showing either text could mislead, so neither is shown.
export async function sortData(pairing, bodies) {
  const requests = new Map();
  const acks = new Map();
  const conflicts = new Set();
  for (const body of bodies) {
    if (body.trimStart().startsWith("{")) {
      try {
        const obj = JSON.parse(body);
        if (obj.t === "ack" && (await verifyAck(pairing.kAck, pairing.pid, obj))) acks.set(obj.rid, obj.r);
      } catch {
        // Not JSON after all: ignore it.
      }
      continue;
    }
    try {
      const bytes = await openBoxBytes(pairing.kEnc, pairing.pid, "req", body.trim());
      const req = parseRequest(dec.decode(bytes));
      req.ct = await sha256Hex(bytes);
      const seen = requests.get(req.rid);
      if (seen && seen.ct !== req.ct) conflicts.add(req.rid);
      requests.set(req.rid, req);
    } catch {
      // Forged, altered or for another pairing: it does not decrypt, so it does not exist.
    }
  }
  for (const rid of conflicts) requests.delete(rid);
  return { requests, acks, conflicts };
}

// Fetches the data topic and sorts it.
export async function readData(pairing) {
  return sortData(pairing, await poll(pairing, pairing.topics.data));
}

// ---------- browser page ----------
// Everything below runs only inside index.html. It uses textContent throughout, never innerHTML,
// and toggles the `hidden` attribute and classes, because the CSP forbids inline style.

const DB_NAME = "bellhop-remote";
const STORE = "pairings";
const READ_GATE_MS = 1500;
const ACK_POLLS = 3;
const ACK_INTERVAL_MS = 2000;

function openDb() {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open(DB_NAME, 1);
    open.onupgradeneeded = () => open.result.createObjectStore(STORE, { keyPath: "pid" });
    open.onsuccess = () => resolve(open.result);
    open.onerror = () => reject(open.error);
  });
}

async function dbRun(mode, fn) {
  const db = await openDb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, mode);
    const req = fn(tx.objectStore(STORE));
    tx.oncomplete = () => {
      db.close();
      resolve(req.result);
    };
    tx.onerror = () => {
      db.close();
      reject(tx.error);
    };
  });
}

// `add`, never `put`: a record for an existing pid is refused, not overwritten.
const addPairing = (record) => dbRun("readwrite", (s) => s.add(record));
const allPairings = () => dbRun("readonly", (s) => s.getAll());
const forgetPairing = (pid) => dbRun("readwrite", (s) => s.delete(pid));

// Which ntfy steps suit this phone. A server with a path has no ntfy:// link and the manual steps
// need both lists. An iPad that asks for the desktop site sends a Mac user agent: it gets both lists.
export function ntfyPlatform(userAgent, server) {
  let url;
  try {
    url = new URL(server);
  } catch {
    return "both";
  }
  if (url.pathname !== "/") return "both";
  const ua = String(userAgent ?? "");
  if (/iPhone|iPad|iPod/.test(ua)) return "iphone";
  if (/Android/.test(ua)) return "android";
  return "both";
}

const COPY_LABELS = { server: "Copy Server", topic: "Copy Topic" };

export function showNtfySteps(
  { server, topics }, $, copy = (value) => navigator.clipboard.writeText(value),
  userAgent = globalThis.navigator?.userAgent ?? "",
) {
  const url = new URL(server);
  const platform = ntfyPlatform(userAgent, server);
  const both = platform === "both";
  $("steps-iphone").hidden = platform === "android";
  $("steps-android").hidden = platform === "iphone";
  $("head-iphone").hidden = !both;
  $("head-android").hidden = !both;
  // Only a non-default server needs "Use another server" on iPhone.
  $("ios-server").hidden = server === DEFAULT_SERVER;

  const shortcut = $("ntfy-shortcut");
  const link = $("ntfy-subscribe");
  // The ntfy app link uses a host and topic. Use the manual steps for a reverse proxy path.
  shortcut.hidden = url.pathname !== "/";
  $("android-manual").hidden = !shortcut.hidden;
  if (shortcut.hidden) link.removeAttribute("href");
  else link.href = `ntfy://${url.host}/${topics.alert}`;

  function copyField(name, value) {
    const field = $(`${name}-field`);
    const button = $(`copy-${name}`);
    field.value = value;
    button.textContent = COPY_LABELS[name];
    button.onclick = async () => {
      try {
        await copy(value);
        button.textContent = "Copied";
      } catch {
        field.select();
        button.textContent = "Select and Copy";
      }
    };
  }
  copyField("server", server);
  copyField("topic", topics.alert);
}

// The setup page. Right after pairing it carries the "Saved on this phone" card and the step
// count; opened later from the list ("Alert setup") it shows the steps alone.
export function showSetup(record, $, { afterPairing, copy, userAgent } = {}) {
  $("setup-saved").hidden = !afterPairing;
  $("setup-step").hidden = !afterPairing;
  $("setup-later").hidden = !afterPairing;
  showNtfySteps(record, $, copy, userAgent);
}

// One "Alert setup" row per paired Mac, from the stored records. A lone Mac needs no suffix.
export function alertSetupRows(pairings) {
  return pairings.map((p) => ({
    pid: p.pid,
    label: pairings.length > 1 ? `Alert setup (${p.pid.slice(0, 4)})` : "Alert setup",
  }));
}

// The pairing screen's states. Only the number state shows digits: the placeholder and the
// sentence about them appear with the number, never before it.
const PAIR_VIEWS = {
  connecting: { step: "", title: "Pairing with your Mac", spinner: true, lead: true, number: false },
  number: { step: "Step 1 of 2", title: "Check this number", spinner: false, lead: false, number: true },
  stopped: { step: "", title: "Pairing stopped", spinner: false, lead: false, number: false },
};

export function showPairView(state, $) {
  const view = PAIR_VIEWS[state];
  if (!view) throw new Error("unknown pairing state");
  $("pair-step").hidden = view.step === "";
  $("pair-step").textContent = view.step;
  $("pair-title").textContent = view.title;
  $("pair-spinner").hidden = !view.spinner;
  $("pair-lead").hidden = !view.lead;
  $("sas-code").hidden = !view.number;
  $("pair-explain").hidden = !view.number;
  if (!view.number) $("sas-code").textContent = "";
  $("pair-confirm").hidden = !view.number;
}

function boot() {
  const $ = (id) => document.getElementById(id);
  const screens = ["unsupported", "bad-link", "unpaired", "pairing", "setup", "list", "request"];
  const show = (name) => {
    for (const id of screens) $(id).hidden = id !== name;
  };
  const text = (id, value) => {
    $(id).textContent = value;
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  let timers = [];
  const later = (fn, ms) => timers.push(setTimeout(fn, ms));
  const clearTimers = () => {
    timers.forEach(clearTimeout);
    timers = [];
  };

  // Changes the route without adding history entries or firing hashchange.
  function go(hash) {
    history.replaceState(null, "", location.pathname + location.search + hash);
    return start();
  }

  async function start() {
    clearTimers();
    if (!globalThis.crypto?.subtle || !globalThis.indexedDB) return show("unsupported");

    let route;
    try {
      route = parseFragment(location.hash);
    } catch {
      return show("bad-link");
    }
    if (route.kind === "pair") return pair(route);

    const pairings = await allPairings().catch(() => []);
    if (pairings.length === 0) return show("unpaired");
    if (route.kind === "request") return showRequestById(pairings, route.rid);
    return showList(pairings);
  }

  // The steps for this phone: after They Match, and again from "Alert setup" in the list.
  function openSetup(record, afterPairing) {
    show("setup");
    showSetup(record, $, { afterPairing });
    $("setup-done").onclick = () => go("");
  }

  // ----- pairing (3.3 steps 2-6) -----
  // Nothing is stored until the person confirms that the two numbers match.

  const PAIR_POLLS = 8;
  const PAIR_INTERVAL_MS = 1500;

  async function pair(route) {
    show("pairing");
    showPairView("connecting", $);
    text("pair-status", "Pairing...");
    $("pair-retry").hidden = true;

    const derived = await deriveAll(route.secret);
    route.secret.fill(0);
    // The secret travels in the fragment: remove it from the address bar and history at once.
    history.replaceState(null, "", location.pathname + location.search);

    const existing = await allPairings().catch(() => []);
    if (!canAddPairing(existing.map((p) => p.pid), derived.pid)) {
      showPairView("stopped", $);
      text("pair-status", "This Mac is already paired. Remove it first (Forget this Mac), then pair again.");
      return;
    }

    const session = await startPairing();
    const link = {
      pid: derived.pid, server: route.server, token: route.token, topics: derived.topics,
      kEnc: derived.kEnc, kAck: derived.kAck,
    };
    const record = {
      ...link, privateKey: session.keys.privateKey, publicKey: session.keys.publicKey, pairedAt: Date.now(),
    };
    $("pair-retry").onclick = () => attempt();

    const fail = (message) => {
      showPairView("stopped", $);
      text("pair-status", message);
      $("pair-retry").hidden = !session.canRetry();
    };
    // After the hello nothing is retried: wipe the keys and send the person back to the Mac.
    const interrupted = () => {
      session.interrupt();
      $("pair-retry").hidden = true;
      showPairView("stopped", $);
      text("pair-status", "Pairing interrupted. On your Mac, click Start Again or New Code and scan the new code.");
    };
    const waitFor = async (find) => {
      for (let i = 0; i < PAIR_POLLS; i++) {
        const found = await find(await poll(link, link.topics.data, "5m"));
        if (found.error !== "none") return found;
        await sleep(PAIR_INTERVAL_MS);
      }
      return { error: "none" };
    };

    async function attempt() {
      if (!session.canRetry()) return;
      $("pair-retry").hidden = true;
      showPairView("connecting", $);
      try {
        text("pair-status", "Waiting for your Mac...");
        const chosen = await waitFor((bodies) => session.takeCommit(link, bodies));
        if (chosen.error === "multiple") return interrupted();
        if (chosen.error) return fail("Your Mac did not answer. Keep Bellhop’s Pair Phone screen open on your Mac.");
      } catch {
        return fail("Could not reach the relay.");
      }

      try {
        text("pair-status", "Sending to your Mac...");
        session.markHelloSent();
        await publish(link, link.topics.reply, await sealHello(derived.kEnc, derived.pid, session.publicRaw, session.nPhone));
        text("pair-status", "Waiting for the number...");
        const revealed = await waitFor((bodies) => findReveal(link, session.commit, bodies));
        if (revealed.error) return interrupted();
        const code = await pairingCode(revealed.nMac, session.nPhone, session.publicRaw);
        showPairView("number", $);
        text("sas-code", `${code.slice(0, 3)} ${code.slice(3)}`);
        text("pair-status", "");
      } catch {
        interrupted();
      }
    }

    $("pair-match").onclick = async () => {
      $("pair-confirm").hidden = true;
      if (session.dead) return;
      try {
        await addPairing(record);
      } catch {
        return fail("This Mac is already paired. Remove it first (Forget this Mac), then pair again.");
      }
      openSetup(record, true);
    };
    $("pair-differ").onclick = () => {
      session.interrupt();
      showPairView("stopped", $);
      text("pair-status", "Cancelled. Nothing was saved. On your Mac, click Cancel.");
    };
    await attempt();
  }

  // ----- list mode (3.6) -----

  async function showList(pairings) {
    show("list");
    text("list-status", "Checking...");
    $("pending").replaceChildren();
    $("list-empty").hidden = true;
    $("list-refresh").onclick = () => start();

    const shown = [];
    let failed = 0;
    for (const p of pairings) {
      try {
        const { requests, acks, conflicts } = await readData(p);
        const now = Date.now() / 1000;
        for (const req of requests.values()) {
          if (acks.has(req.rid) || req.exp <= now) continue;
          shown.push({ pairing: p, req });
        }
        for (const rid of conflicts) {
          if (!acks.has(rid)) shown.push({ pairing: p, conflict: rid });
        }
      } catch {
        failed += 1;
      }
    }
    shown.sort((a, b) => (a.req?.exp ?? Infinity) - (b.req?.exp ?? Infinity));
    renderList(shown, pairings);
    text("list-status", failed ? "Could not reach the relay for some Macs." : "");
    $("list-empty").hidden = shown.length > 0 || failed > 0;
    later(() => {
      if (!$("list").hidden) showList(pairings);
    }, 15000);
  }

  function renderList(items, pairings) {
    const ul = $("pending");
    ul.replaceChildren();
    for (const { pairing, req, conflict } of items) {
      const li = document.createElement("li");
      if (conflict) {
        // Two different texts arrived for one request: neither is shown, and it cannot be answered.
        const note = document.createElement("span");
        note.className = "row-sub";
        note.textContent = "Conflicting request. Answer it on your Mac.";
        li.append(note);
        ul.append(li);
        continue;
      }
      const open = document.createElement("button");
      open.type = "button";
      open.className = "row";
      const title = document.createElement("span");
      title.className = "row-title";
      title.textContent = `${req.agent} · ${categoryLabel(req.cat)}`;
      const sub = document.createElement("span");
      sub.className = "row-sub";
      sub.textContent = req.title || req.where;
      open.append(title, sub);
      open.onclick = () => showRequest(pairing, req, pairings);
      li.append(open);
      ul.append(li);
    }
    const setup = $("setup-list");
    setup.replaceChildren();
    for (const row of alertSetupRows(pairings)) {
      const b = document.createElement("button");
      b.type = "button";
      b.className = "link";
      b.textContent = row.label;
      b.onclick = () => openSetup(pairings.find((p) => p.pid === row.pid), false);
      setup.append(b);
    }
    const forget = $("forget-list");
    forget.replaceChildren();
    for (const p of pairings) {
      const b = document.createElement("button");
      b.type = "button";
      b.className = "link";
      b.textContent = `Forget this Mac (${p.pid.slice(0, 4)})`;
      b.onclick = () => confirmForget(p);
      forget.append(b);
    }
  }

  async function confirmForget(p) {
    if (!confirm("Forget this Mac? This phone will no longer be able to approve its requests.")) return;
    await forgetPairing(p.pid);
    start();
  }

  async function showRequestById(pairings, rid) {
    show("list");
    text("list-status", "Looking for that request...");
    for (const p of pairings) {
      try {
        const { requests, acks, conflicts } = await readData(p);
        if (conflicts.has(rid)) {
          await showList(pairings);
          return text("list-status", "Conflicting request. Answer it on your Mac.");
        }
        const req = requests.get(rid);
        if (req && !acks.has(rid) && req.exp > Date.now() / 1000) return showRequest(p, req, pairings);
      } catch {
        // try the next pairing
      }
    }
    history.replaceState(null, "", location.pathname + location.search);
    await showList(pairings);
    text("list-status", "That request has expired or was already answered.");
  }

  // ----- request view (3.6) -----

  function showRequest(pairing, req, pairings) {
    clearTimers();
    show("request");
    text("req-agent", req.agent);
    text("req-title", req.title);
    text("req-where", req.where);
    text("req-category", categoryLabel(req.cat));
    text("req-tool", req.tool);
    const block = $("req-show");
    block.textContent = req.show;
    block.scrollTop = 0;
    text("req-result", "");
    text("req-hint", "Scroll to the end to read it all.");
    $("req-back").onclick = () => go("");

    const approve = $("approve");
    const deny = $("deny");
    let atEnd = false;
    let waited = false;
    let expired = false;
    let sent = false;
    const refresh = () => {
      approve.disabled = !(atEnd && waited) || expired || sent;
      deny.disabled = expired || sent;
      $("req-hint").hidden = atEnd;
    };
    const checkEnd = () => {
      atEnd = block.scrollTop + block.clientHeight >= block.scrollHeight - 2;
      refresh();
    };
    block.onscroll = checkEnd;
    refresh();
    requestAnimationFrame(checkEnd);
    later(() => {
      waited = true;
      refresh();
    }, READ_GATE_MS);

    const tick = () => {
      const left = Math.max(0, Math.floor(req.exp - Date.now() / 1000));
      expired = left === 0;
      text("req-countdown", expired ? "Expired" : `${Math.floor(left / 60)}:${String(left % 60).padStart(2, "0")} left`);
      refresh();
      if (!expired) later(tick, 1000);
    };
    tick();

    const decide = async (d) => {
      if (sent) return;
      sent = true;
      refresh();
      text("req-result", "Sending...");
      try {
        const reply = await signReply(pairing.privateKey, {
          pid: pairing.pid, rid: req.rid, d, sid: req.sid, digest: req.digest, exp: req.exp, ct: req.ct,
        });
        await publish(pairing, pairing.topics.reply, reply);
      } catch {
        sent = false;
        refresh();
        text("req-result", "Could not send. Try again.");
        return;
      }
      text("req-result", "Sent. Waiting for your Mac...");
      await awaitAck(pairing, req);
    };
    approve.onclick = () => decide("allow");
    deny.onclick = () => decide("deny");
  }

  // Three polls over six seconds (3.5).
  async function awaitAck(pairing, req) {
    const messages = {
      applied: "Applied on your Mac",
      late: "Too late: answered or expired",
      rejected: "Your Mac rejected the reply",
    };
    for (let i = 0; i < ACK_POLLS; i++) {
      await sleep(ACK_INTERVAL_MS);
      try {
        const { acks } = await readData(pairing);
        if (acks.has(req.rid)) return text("req-result", messages[acks.get(req.rid)]);
      } catch {
        // keep polling
      }
    }
    text("req-result", "No confirmation from your Mac");
  }

  // A framing page could click for the user: refuse to run at all.
  if (isFramed(globalThis)) return show("unsupported");
  addEventListener("hashchange", start);
  start().catch(() => show("bad-link"));
}

if (globalThis.document?.documentElement?.dataset.app === "bellhop-remote") boot();
