// Bellhop Remote: crypto and protocol helpers (the wire protocol is in docs/remote/PROTOCOL.md),
// followed by the browser-only page wiring. The helpers are pure over
// globalThis.crypto.subtle so Node can run them against the test vectors in that document.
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

// ---------- pairing code ----------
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

// The lines of a request's `show`, split on U+000A alone. The Mac starts every line of a request's
// free text with "> ", so a line without it is the Mac's own.
export function showLines(show) {
  return show.split("\n").map((text) => ({ text, quoted: text.startsWith("> ") }));
}

// Each line is a block of its own, so the style can tell a line from a wrapped row.
export function drawShow(block, show) {
  block.replaceChildren(...showLines(show).map(({ text, quoted }) => {
    const line = block.ownerDocument.createElement("span");
    line.className = quoted ? "line quoted" : "line";
    line.textContent = text;
    return line;
  }));
}

// Each field of a request goes into its own element of the request view; `$` finds one by id.
export function drawRequest(req, $) {
  $("req-agent").textContent = req.agent;
  $("req-title").textContent = req.title;
  $("req-where").textContent = req.where;
  $("req-category").textContent = categoryLabel(req.cat);
  $("req-tool").textContent = req.tool;
  drawShow($("req-show"), req.show);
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
// base64url box and nothing else: a body that starts with "{" can only be an ack, so a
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

// ---------- answers already started ----------

const ANSWER_PREFIX = "bellhop-answer:";
const ANSWER_KEEP_S = 86_400;

// The answer this phone has started to send for each request. A failed publish may still have reached
// the Mac, and its acknowledgement names the request, not the answer, so only that answer may be sent
// again. localStorage, because it is synchronous and every tab reads it; the copy in memory holds the
// rule in this page when storage throws or is missing. Never the request's text or a key.
export function answerStore(storage = () => globalThis.localStorage, now = Date.now) {
  const memory = new Map();
  // Reaching for storage can itself throw.
  const stored = (use, otherwise) => {
    try {
      return use(storage());
    } catch {
      return otherwise;
    }
  };
  const keyOf = (pid, rid) => `${ANSWER_PREFIX}${pid}:${rid}`;
  const read = (key) => memory.get(key) ?? stored((s) => JSON.parse(s.getItem(key)), null);
  const keys = () => {
    const saved = stored((s) => Array.from({ length: s.length }, (_, i) => s.key(i)), []);
    return [...new Set([...memory.keys(), ...saved])].filter((key) => key?.startsWith(ANSWER_PREFIX));
  };
  const drop = (key) => {
    memory.delete(key);
    stored((s) => s.removeItem(key));
  };
  const get = (pid, rid) => {
    const key = keyOf(pid, rid);
    const entry = read(key);
    if (entry?.d !== "allow" && entry?.d !== "deny") return null;
    // Kept, so that it holds even if storage stops answering.
    memory.set(key, entry);
    return entry.d;
  };
  return {
    get,
    set(pid, rid, d, exp) {
      for (const key of keys()) {
        if (now() / 1000 - read(key)?.exp > ANSWER_KEEP_S) drop(key);
      }
      // The first answer wins: it is the one that may already be on the Mac.
      const had = get(pid, rid);
      if (had && had !== d) return;
      const key = keyOf(pid, rid);
      memory.set(key, { d, exp });
      stored((s) => s.setItem(key, JSON.stringify({ d, exp })));
    },
    forget(pid) {
      for (const key of keys()) {
        if (key.startsWith(keyOf(pid, ""))) drop(key);
      }
    },
  };
}

// ---------- browser page ----------
// Everything below runs only inside index.html. It uses textContent throughout, never innerHTML,
// and toggles the `hidden` attribute and classes, because the CSP forbids inline style.

const DB_NAME = "bellhop-remote";
const STORE = "pairings";
const READ_GATE_MS = 1500;
const ACK_POLLS = 3;
const ACK_INTERVAL_MS = 2000;
const ANSWER_NAMES = { allow: "Approve", deny: "Deny" };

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

export function showNtfySteps({ server, topics }, $, copy = (value) => navigator.clipboard.writeText(value)) {
  const url = new URL(server);
  const shortcut = $("ntfy-shortcut");
  const link = $("ntfy-subscribe");
  // The ntfy app link uses a host and topic. Use the manual fields for a reverse proxy path.
  shortcut.hidden = url.pathname !== "/";
  if (shortcut.hidden) link.removeAttribute("href");
  else link.href = `ntfy://${url.host}/${topics.alert}`;

  function copyField(name, value) {
    const field = $(`${name}-field`);
    const button = $(`copy-${name}`);
    field.value = value;
    button.textContent = `Copy ${name}`;
    button.onclick = async () => {
      try {
        await copy(value);
        button.textContent = "Copied";
      } catch {
        field.select();
        button.textContent = "Select and copy";
      }
    };
  }
  copyField("server", server);
  copyField("topic", topics.alert);
}

// The gates and replies of one request. Its buttons and status lines are shared with every other
// request, so whatever runs later asks `current` before it touches them, and a tap is checked
// against the gates itself: a disabled button is only what the person sees.
export function showRequestScreen(req, $, { current, send, readAcks, later, sleep, now, frame, pid, answers }) {
  const block = $("req-show");
  const approve = $("approve");
  const deny = $("deny");
  // Whether the status line offers to send again, which it must stop doing once the request expires.
  let offers = false;
  const status = (value, resend = false) => {
    if (!current()) return;
    offers = resend;
    $("req-result").textContent = value;
  };
  let atEnd = false;
  let waited = false;
  let sent = false;
  // Once seen, expiry holds: the countdown has stopped, and the phone's clock may step back.
  let expired = false;
  const secondsLeft = () => {
    const left = expired ? 0 : Math.max(0, Math.floor(req.exp - now() / 1000));
    expired = left === 0;
    return left;
  };
  const isOpen = () => current() && !sent && secondsLeft() > 0;
  // Read each time, so that an answer started in another tab counts.
  const started = () => answers.get(pid, req.rid);
  const may = (d, open = isOpen(), had = started()) =>
    open && (had === null || had === d) && (d !== "allow" || (atEnd && waited));
  const refresh = () => {
    if (!current()) return;
    // One look at the clock and the store, so the two buttons cannot disagree.
    const open = isOpen();
    const had = started();
    approve.disabled = !may("allow", open, had);
    deny.disabled = !may("deny", open, had);
    $("req-hint").hidden = atEnd;
    // Only on an empty line: any other text here is newer than the record.
    if (open && had && $("req-result").textContent === "") {
      status(`You tapped ${ANSWER_NAMES[had]}. You can send it again. To change your answer, use your Mac.`, true);
    } else if (offers && expired) {
      status("This request has expired. Your answer may not have reached your Mac.");
    }
  };
  const checkEnd = () => {
    atEnd = block.scrollTop + block.clientHeight >= block.scrollHeight - 2;
    refresh();
  };
  block.scrollTop = 0;
  status("");
  $("req-hint").textContent = "Scroll to the end to read it all.";
  block.onscroll = checkEnd;
  refresh();
  frame(checkEnd);
  later(() => {
    waited = true;
    refresh();
  }, READ_GATE_MS);

  const tick = () => {
    if (!current()) return;
    const left = secondsLeft();
    $("req-countdown").textContent =
      left === 0 ? "Expired" : `${Math.floor(left / 60)}:${String(left % 60).padStart(2, "0")} left`;
    refresh();
    if (left > 0) later(tick, 1000);
  };
  tick();

  const decide = async (d) => {
    // The tap may be what finds the request expired, so the buttons are redrawn.
    if (!may(d)) return refresh();
    sent = true;
    // Before the send: the page may be closed, or the reply arrive, before it returns.
    answers.set(pid, req.rid, d, req.exp);
    refresh();
    status("Sending...");
    try {
      await send(d);
    } catch {
      sent = false;
      // Written first: the redraw replaces it if the request expired during the send.
      status(`Could not send. Tap ${ANSWER_NAMES[d]} to try again. To change your answer, use your Mac.`, true);
      refresh();
      return;
    }
    status("Sent. Waiting for your Mac...");
    await awaitAck(req.rid, status, { current, sleep, readAcks });
  };
  approve.onclick = () => decide("allow");
  deny.onclick = () => decide("deny");
}

// Three polls over six seconds.
async function awaitAck(rid, status, { current, sleep, readAcks }) {
  const messages = {
    applied: "Applied on your Mac",
    late: "Too late: answered or expired",
    rejected: "Your Mac rejected the reply",
  };
  for (let i = 0; i < ACK_POLLS && current(); i++) {
    await sleep(ACK_INTERVAL_MS);
    if (!current()) return;
    try {
      const acks = await readAcks();
      if (acks.has(rid)) return status(messages[acks.get(rid)]);
    } catch {
      // keep polling
    }
  }
  status("No confirmation from your Mac");
}

function boot() {
  const $ = (id) => document.getElementById(id);
  const screens = ["unsupported", "bad-link", "unpaired", "pairing", "list", "request"];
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
  // Only the screen shown last may touch the page: each call retires the one before it.
  let screen = 0;
  const answers = answerStore();
  const nextScreen = () => {
    const mine = ++screen;
    return () => mine === screen;
  };

  // Changes the route without adding history entries or firing hashchange.
  function go(hash) {
    history.replaceState(null, "", location.pathname + location.search + hash);
    return start();
  }

  async function start() {
    const current = nextScreen();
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
    if (!current()) return;
    if (pairings.length === 0) return show("unpaired");
    if (route.kind === "request") return showRequestById(pairings, route.rid, current);
    return showList(pairings, current);
  }

  // ----- pairing -----
  // Nothing is stored until the person confirms that the two numbers match.

  const PAIR_POLLS = 8;
  const PAIR_INTERVAL_MS = 1500;

  async function pair(route) {
    show("pairing");
    text("sas-code", "......");
    text("pair-status", "Pairing...");
    for (const id of ["pair-retry", "pair-steps", "pair-confirm"]) $(id).hidden = true;

    const derived = await deriveAll(route.secret);
    route.secret.fill(0);
    // The secret travels in the fragment: remove it from the address bar and history at once.
    history.replaceState(null, "", location.pathname + location.search);

    const existing = await allPairings().catch(() => []);
    if (!canAddPairing(existing.map((p) => p.pid), derived.pid)) {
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
      text("pair-status", message);
      $("pair-retry").hidden = !session.canRetry();
    };
    // After the hello nothing is retried: wipe the keys and send the person back to the Mac.
    const interrupted = () => {
      session.interrupt();
      for (const id of ["pair-confirm", "pair-retry"]) $(id).hidden = true;
      text("sas-code", "......");
      text("pair-status", "Pairing interrupted. Start again from your Mac.");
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
      try {
        text("pair-status", "Waiting for your Mac...");
        const chosen = await waitFor((bodies) => session.takeCommit(link, bodies));
        if (chosen.error === "multiple") return interrupted();
        if (chosen.error) return fail("Your Mac did not answer. Keep Bellhop's pairing sheet open.");
      } catch {
        return fail("Could not reach the relay.");
      }

      try {
        text("pair-status", "Sending to your Mac...");
        session.markHelloSent();
        await publish(link, link.topics.reply, await sealHello(derived.kEnc, derived.pid, session.publicRaw, session.nPhone));
        text("pair-status", "Waiting for the code...");
        const revealed = await waitFor((bodies) => findReveal(link, session.commit, bodies));
        if (revealed.error) return interrupted();
        const code = await pairingCode(revealed.nMac, session.nPhone, session.publicRaw);
        text("sas-code", `${code.slice(0, 3)} ${code.slice(3)}`);
        text("pair-status", "Does your Mac show the same number?");
        $("pair-confirm").hidden = false;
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
      text("pair-status", "Paired. Press Confirm on your Mac too.");
      showNtfySteps(record, $);
      $("pair-done").onclick = () => go("");
      $("pair-steps").hidden = false;
    };
    $("pair-differ").onclick = () => {
      session.interrupt();
      $("pair-confirm").hidden = true;
      text("sas-code", "......");
      text("pair-status", "Cancelled. Nothing was saved. Cancel on your Mac and start again.");
    };
    await attempt();
  }

  // ----- list mode -----

  async function showList(pairings, current) {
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
    // The person may have opened another screen while the relay was answering.
    if (!current()) return;
    shown.sort((a, b) => (a.req?.exp ?? Infinity) - (b.req?.exp ?? Infinity));
    renderList(shown, pairings);
    text("list-status", failed ? "Could not reach the relay for some Macs." : "");
    $("list-empty").hidden = shown.length > 0 || failed > 0;
    later(() => {
      if (!$("list").hidden) showList(pairings, current);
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
    answers.forget(p.pid);
    start();
  }

  async function showRequestById(pairings, rid, current) {
    show("list");
    text("list-status", "Looking for that request...");
    for (const p of pairings) {
      try {
        const { requests, acks, conflicts } = await readData(p);
        if (!current()) return;
        if (conflicts.has(rid)) {
          await showList(pairings, current);
          if (current()) text("list-status", "Conflicting request. Answer it on your Mac.");
          return;
        }
        const req = requests.get(rid);
        if (req && !acks.has(rid) && req.exp > Date.now() / 1000) return showRequest(p, req, pairings);
      } catch {
        // try the next pairing
      }
    }
    if (!current()) return;
    history.replaceState(null, "", location.pathname + location.search);
    await showList(pairings, current);
    if (current()) text("list-status", "That request has expired or was already answered.");
  }

  // ----- request view -----

  function showRequest(pairing, req, pairings) {
    clearTimers();
    const current = nextScreen();
    show("request");
    drawRequest(req, $);
    $("req-back").onclick = () => go("");
    showRequestScreen(req, $, {
      current,
      send: async (d) => {
        const reply = await signReply(pairing.privateKey, {
          pid: pairing.pid, rid: req.rid, d, sid: req.sid, digest: req.digest, exp: req.exp, ct: req.ct,
        });
        await publish(pairing, pairing.topics.reply, reply);
      },
      readAcks: async () => (await readData(pairing)).acks,
      later,
      sleep,
      now: Date.now,
      frame: (fn) => requestAnimationFrame(fn),
      pid: pairing.pid,
      answers,
    });
  }

  // A framing page could click for the user: refuse to run at all.
  if (isFramed(globalThis)) return show("unsupported");
  addEventListener("hashchange", start);
  start().catch(() => show("bad-link"));
}

if (globalThis.document?.documentElement?.dataset.app === "bellhop-remote") boot();
