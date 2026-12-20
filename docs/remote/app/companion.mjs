import {
  deriveAll, findReveal, fromBase64url, needsOwnRelay, openBox, pairingCode, parseFragment, poll, publish,
  sealBox, sealHello, sha256Hex, sortData, startPairing, toBase64url,
} from "../relay.mjs";

const encoder = new TextEncoder();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const nonce = () => toBase64url(crypto.getRandomValues(new Uint8Array(16)));

export function pairingLink(input, scope) {
  const url = new URL(input.trim());
  if (url.origin !== scope.origin || url.pathname !== scope.pathname || url.search || url.username || url.password) {
    throw new Error("invalid pairing link");
  }
  const route = parseFragment(url.hash);
  if (route.kind !== "pair") throw new Error("invalid pairing link");
  return route;
}

function withStore(mode, operation, name = "mac") {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open("bellhop-companion-v1", 2);
    request.onupgradeneeded = (event) => {
      const db = request.result;
      if (event.oldVersion < 1) db.createObjectStore("mac");
      if (event.oldVersion < 2) db.createObjectStore("sent");
    };
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const tx = db.transaction(name, mode);
      const result = operation(tx.objectStore(name));
      tx.oncomplete = () => { db.close(); resolve(result.result); };
      tx.onabort = () => { db.close(); reject(tx.error); };
    };
  });
}

export const savedMac = () => withStore("readonly", (store) => store.get("pairing"));
export const saveMac = (record) => withStore("readwrite", (store) => store.add(record, "pairing"));
export const forgetMac = () => withStore("readwrite", (store) => store.delete("pairing"));
export const wasSent = (pid, rid) => withStore("readonly", (store) => store.get([pid, rid]), "sent");

export function reserveSend(pid, rid, expiry) {
  return withStore("readwrite", (store) => {
    const cursor = store.openCursor();
    cursor.onsuccess = () => {
      const item = cursor.result;
      if (!item) return;
      if (item.value <= Date.now() / 1000) item.delete();
      item.continue();
    };
    return store.add(expiry, [pid, rid]);
  }, "sent");
}

class PairingFailure extends Error {}

export function pairingFailureMessage(error) {
  const instructions = error instanceof PairingFailure ? error.message : "Pairing stopped.";
  return `${instructions} Start a fresh pairing in Bellhop on your Mac.`;
}

async function pairingRelay(request, action) {
  try {
    return await request();
  } catch (error) {
    if (error?.status === 429) throw new PairingFailure("The relay is limiting requests. Wait a moment before trying again.");
    if ([401, 403].includes(error?.status)) {
      throw new PairingFailure("The relay denied access. Check your relay settings in Bellhop on your Mac.");
    }
    if (Number.isInteger(error?.status)) {
      throw new PairingFailure("The relay returned an error. Check that your relay is available.");
    }
    throw new PairingFailure(`Couldn’t ${action}. Check your iPhone’s connection and that it can reach the relay.`);
  }
}

async function waitFor(pairing, find, signal, { duration = 20_000, pairingTimeout } = {}) {
  const deadline = Date.now() + duration;
  const read = () => poll(pairing, pairing.topics.data, "5m");
  while (Date.now() < deadline) {
    signal?.throwIfAborted();
    const bodies = await (pairingTimeout ? pairingRelay(read, "read pairing messages from the relay") : read());
    signal?.throwIfAborted();
    if (Date.now() >= deadline) break;
    const value = await find(bodies);
    if (value) return value;
    await sleep(1250);
  }
  if (pairingTimeout) throw new PairingFailure(pairingTimeout);
  throw new Error("Mac reply timed out");
}

export async function beginPairing(route, signal, status) {
  if (needsOwnRelay(route.server)) {
    route.secret.fill(0);
    throw new PairingFailure("ntfy.sh blocks replies from this app. Use a self-hosted HTTPS ntfy server for iPhone pairing.");
  }
  const deadline = Date.now() + 120_000;
  let derived;
  let session;
  try {
    try {
      derived = await deriveAll(route.secret);
    } finally {
      route.secret.fill(0);
    }
    session = await startPairing();
  } catch {
    throw new PairingFailure("This iPhone can’t prepare pairing. Update iOS and reopen Bellhop from your Home Screen.");
  }
  const pairing = { ...derived, server: route.server, token: route.token };
  try {
    status("Waiting for your Mac…");
    await waitFor(pairing, async (bodies) => {
      const commit = await session.takeCommit(pairing, bodies);
      if (commit.error === "multiple") throw new PairingFailure("Received an invalid pairing response.");
      return !commit.error;
    }, signal, { pairingTimeout: "Your iPhone waited for the first message from your Mac. Keep Bellhop open to Phone settings." });
    signal?.throwIfAborted();
    const hello = await sealHello(pairing.kEnc, pairing.pid, session.publicRaw, session.nPhone);
    signal?.throwIfAborted();
    session.markHelloSent();
    await pairingRelay(() => publish(pairing, pairing.topics.reply, hello), "send your iPhone’s pairing message to the relay");
    status("Waiting for your Mac to reply…");
    const nMac = await waitFor(pairing, async (bodies) => {
      const result = await findReveal(pairing, session.commit, bodies);
      if (result.error && result.error !== "none") throw new PairingFailure("Received an invalid pairing response.");
      return result.nMac;
    }, signal, { pairingTimeout: "Your Mac didn’t reply after your iPhone connected. Keep Bellhop open to Phone settings." });
    const code = await pairingCode(nMac, session.nPhone, session.publicRaw);
    return { code, deadline, record: { ...pairing, privateKey: session.keys.privateKey } };
  } finally {
    session.interrupt();
  }
}

export async function sendControl(pairing, fields) {
  const box = await sealBox(pairing.kEnc, pairing.pid, "companion", JSON.stringify({ v: 1, ...fields }));
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" }, pairing.privateKey,
    encoder.encode(`bellhop-companion-v1
${pairing.pid}
${box}`),
  );
  const envelope = { v: 1, t: "companion", p: pairing.pid, box, sig: toBase64url(new Uint8Array(signature)) };
  if (encoder.encode(JSON.stringify(envelope)).length > 3072) throw new Error("control message too large");
  await publish(pairing, pairing.topics.reply, envelope);
}

export function matchesControl(value, type, field, expected) {
  if (!value || value.v !== 1 || value.t !== type || value[field] !== expected) return false;
  const schemas = {
    paired: ["v", "t", "nonce", "challenge", "key"],
    subscribed: ["v", "t", "challenge"],
    theme: ["v", "t", "nonce", "palette", "finish", "light"],
  };
  const schema = schemas[type];
  return !!schema && Object.keys(value).length === schema.length && schema.every((key) => Object.hasOwn(value, key));
}

export async function waitControl(pairing, type, field, expected, signal) {
  return waitFor(pairing, async (bodies) => {
    for (const body of bodies) {
      try {
        const value = JSON.parse(await openBox(pairing.kEnc, pairing.pid, "companion", body.trim()));
        if (matchesControl(value, type, field, expected)) return value;
      } catch {
        // Control messages use a separate authenticated kind from request details.
      }
    }
    return null;
  }, signal, { duration: 28_000 });
}

export async function controlRoundTrip(pairing, type, response, signal) {
  const challenge = nonce();
  await sendControl(pairing, { t: type, nonce: challenge });
  return waitControl(pairing, response, "nonce", challenge, signal);
}

export function pushKey(value) {
  const key = fromBase64url(value);
  if (key.length !== 65 || key[0] !== 4 || toBase64url(key) !== value) throw new Error("invalid push key");
  return key;
}

export function validChallenge(value) {
  return typeof value === "string" && /^[A-Za-z0-9_-]{22}$/.test(value) &&
    toBase64url(fromBase64url(value)) === value;
}

export async function requestsFor(pairing) {
  const data = await sortData(pairing, await poll(pairing, pairing.topics.data), ["req", "practice"]);
  for (const [rid, request] of data.requests) {
    if (!["read", "edit"].includes(request.cat) ||
        (request.t === "practice" && (request.cat !== "read" || request.digest !== await sha256Hex(request.show)))) {
      data.requests.delete(rid);
    }
  }
  return data;
}
