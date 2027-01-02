// Run with: node --test docs/remote/
// Vectors are the table in docs/remote/PROTOCOL.md, shared with the Swift suite (`RelayVectors` in
// Tests/BellhopTests/RelayCryptoTests.swift).
// Test input only: S is the bytes 00 01 02 ... 1f. Nothing here touches the network.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  ackMac,
  answerStore,
  deriveAll,
  drawRequest,
  drawShow,
  exportPublicKey,
  fromBase64url,
  generateSigningKey,
  importPublicKey,
  openBox,
  parseFragment,
  parseRequest,
  pairingCode,
  pairingCommitment,
  chooseCommit,
  findReveal,
  canAddPairing,
  isFramed,
  startPairing,
  sealCommit,
  sealReveal,
  sealBox,
  sealHello,
  sha256Hex,
  showLines,
  showNtfySteps,
  showRequestScreen,
  sortData,
  signReply,
  toBase32,
  toBase64url,
  toHex,
  verifyAck,
  replyMessage,
  verifyReply,
} from "./relay.mjs";

const S = Uint8Array.from({ length: 32 }, (_, i) => i);
const PID = "2f250188ab592766";
const RID = "AAECAwQFBgcICQoLDA0ODw";
const NONCE = Uint8Array.from({ length: 12 }, (_, i) => i);

const V = {
  pid: PID,
  alert: "bh4tghqz6hchxoiqbbpajhdcgsm57hxvgb",
  data: "bhmhnrvqry27342t5gfm5zqer344etqywq",
  reply: "bhs3hqweztwu5b5fxfauxvveh4xdoox5xj",
  boxPlain: `{"v":1,"t":"req","rid":"${RID}"}`,
  box: "AAECAwQFBgcICQoLX9Cs9i7SPLxs3dl08iwDlxF7iwTrw8BO34Xf9LvyFY87EVCl3mY9AYDRSXiFrvj2VHaHqSLhmXb5Ymm0FVR-nA",
  ackMac: "kj2tK4yTxNC6R2SgQXMmddLlo5GRz980iG4pvU1QoCo",
  digestInput: '{"command":"swift build"}',
  digest: "fd1c157696e244f51fc014c5adb8facb307c83a62d0eeee2b3bce56804f02473",
  pub: "BKj7e2OSpZh7jVtS6X-gFBBwdp7YMtmR7DbC9B8NUnRBF_mtQ6pXEz69SEEfANb0SAwGRGHfg7QPHQIpwPsVAA4",
  sid: "01a24721-2116-74f2-9ae4-2f61b5d05648",
  exp: "1796472000",
  ct: "0153e2d843de64488a0fafa5f0223e96142fb5ba2b456fa86a29159e98b2bfbb",
  sig: "4hcCNxq4H5labadV7Fmws6obgkRmS2b9EeuZZI3Bhq7DRmiIU08AKgSZ8ArzaVJI6GVT9keQOPbB7rWPD6W_4g",
  nMac: Uint8Array.from({ length: 32 }, (_, i) => 0x20 + i),
  nPhone: Uint8Array.from({ length: 32 }, (_, i) => 0x40 + i),
  commit: "fe9503d62f1f2788680b2a092d63da88f14992c1a16ed469fcf8f7639eabe41e",
  commitBox: "AAECAwQFBgcICQoLX9C59i7BdvshytNl5H9A0ww_y1q32cxUrqao1sq8dq1PRVeNpQ80fPCpQAWi6Lu6fYyJfHayQhSMxriuAJAgMHcEMIWyDb8UqdG3nf0ZHHXQS69UYMVg0Q",
  revealBox: "AAECAwQFBgcICQoLX9C09i7BWd1dlqov0SU43F42sj7gk7YvrrHWzbv9CaM0Rn24xAQdCa-mNk224Irhc8uQvyk_WyA6K5lh5ghuNP1P3Q",
  helloBox: "AAECAwQFBgcICQoLX9C09i7BQdtevLJm0g8g3lkQqjj_ra4pr4vOhrjXEaU3I2W6x28FC6jxLga5vYLnc8vBajD-RlXQ3JzSXJR8Z1k1JevrX_c_yzy1VatcYg98_KGLDJl2_G_Unar25iJZN9P_oO0p_MYXpABGvOkdS4joCeXRLpQUpofDyRJdFU7OMKPFDpI6Sf9rGzIJtKa0KYp3bzVXACqGa6c0QAGkfkLjGg",
  code: "576511",
};

const replyFields = (over = {}) => ({
  pid: PID, rid: RID, d: "allow", sid: V.sid, digest: V.digest, exp: V.exp, ct: V.ct, ...over,
});

const derived = await deriveAll(S);

// ---------- vectors ----------

test("vector: pid and the three topics", () => {
  assert.equal(derived.pid, V.pid);
  assert.equal(derived.topics.alert, V.alert);
  assert.equal(derived.topics.data, V.data);
  assert.equal(derived.topics.reply, V.reply);
  assert.equal(derived.topics.alert.length, 34);
});

test("vector: box seals to the expected bytes and opens back", async () => {
  const sealed = await sealBox(derived.kEnc, PID, "req", V.boxPlain, NONCE);
  assert.equal(sealed, V.box);
  assert.equal(await openBox(derived.kEnc, PID, "req", V.box), V.boxPlain);
});

test("vector: ack MAC", async () => {
  assert.equal(await ackMac(derived.kAck, PID, RID, "applied"), V.ackMac);
  const ack = { v: 1, t: "ack", p: PID, rid: RID, r: "applied", mac: V.ackMac };
  assert.equal(await verifyAck(derived.kAck, PID, ack), true);
});

test("vector: digest of the tool input", async () => {
  assert.equal(await sha256Hex(V.digestInput), V.digest);
});

test("vector: the Swift signature verifies against the pinned phone key", async () => {
  const pubRaw = fromBase64url(V.pub);
  assert.equal(pubRaw.length, 65);
  assert.equal(fromBase64url(V.sig).length, 64);
  const pub = await importPublicKey(pubRaw);
  assert.equal(await verifyReply(pub, replyFields(), V.sig), true);
});

test("vector: ct is the SHA-256 of the exact plaintext", async () => {
  assert.equal(await sha256Hex(V.boxPlain), V.ct);
});

test("vector: the same signature fails for any changed field, ct included", async () => {
  const pub = await importPublicKey(fromBase64url(V.pub));
  const changes = [
    { d: "deny" },
    { sid: "01a24721-2116-74f2-9ae4-2f61b5d05649" },
    { digest: V.digest.replace(/^f/, "e") },
    { exp: "1796472001" },
    { rid: "AAECAwQFBgcICQoLDA0ODx" },
    { pid: "2f250188ab592767" },
    { ct: V.ct.replace(/^0/, "1") },
    { ct: await sha256Hex(`{"v":1,"t":"req","rid":"${RID}","show":"harmless"}`) },
  ];
  for (const change of changes) {
    assert.equal(await verifyReply(pub, replyFields(change), V.sig), false, JSON.stringify(change));
  }
});

test("replyMessage: ct is the last line and the label is v2", () => {
  assert.equal(
    replyMessage(replyFields()),
    `bellhop-reply-v2\n${PID}\n${RID}\nallow\n${V.sid}\n${V.digest}\n1796472000\n${V.ct}`,
  );
});

// ---------- pairing code: commit, then reveal ----------

test("vector: commitment, code and the three pairing boxes", async () => {
  assert.equal(await pairingCommitment(V.nMac), V.commit);
  const pub = fromBase64url(V.pub);
  assert.equal(await pairingCode(V.nMac, V.nPhone, pub), V.code);
  assert.equal(await sealCommit(derived.kEnc, PID, V.commit, NONCE), V.commitBox);
  assert.equal(await sealReveal(derived.kEnc, PID, V.nMac, NONCE), V.revealBox);
  assert.equal((await sealHello(derived.kEnc, PID, pub, V.nPhone, NONCE)).box, V.helloBox);
});

test("pairingCode: six digits, changes with every input, rejects bad lengths", async () => {
  const pub = fromBase64url(V.pub);
  assert.match(V.code, /^\d{6}$/);
  const flip = (bytes, i = 0) => Uint8Array.from(bytes, (b, j) => (j === i ? b ^ 1 : b));
  assert.notEqual(await pairingCode(flip(V.nMac), V.nPhone, pub), V.code);
  assert.notEqual(await pairingCode(V.nMac, flip(V.nPhone), pub), V.code);
  assert.notEqual(await pairingCode(V.nMac, V.nPhone, flip(pub, 64)), V.code);
  await assert.rejects(pairingCode(V.nMac.slice(1), V.nPhone, pub));
  await assert.rejects(pairingCode(V.nMac, V.nPhone.slice(1), pub));
  await assert.rejects(pairingCode(V.nMac, V.nPhone, pub.slice(1)));
});

const dataPairing = () => ({ pid: PID, kEnc: derived.kEnc, kAck: derived.kAck });
const signerFor = async () => (await generateSigningKey()).privateKey;

test("chooseCommit: one commitment is taken; none and several are refused", async () => {
  const p = dataPairing();
  assert.deepEqual(await chooseCommit(p, [V.commitBox]), { commit: V.commit });
  assert.deepEqual(await chooseCommit(p, [V.commitBox, V.commitBox]), { commit: V.commit });
  assert.deepEqual(await chooseCommit(p, []), { error: "none" });
  assert.deepEqual(await chooseCommit(p, [V.box, V.revealBox, V.helloBox, "{}", "junk"]), { error: "none" });
  const other = await sealCommit(derived.kEnc, PID, "a".repeat(64));
  assert.deepEqual(await chooseCommit(p, [V.commitBox, other]), { error: "multiple" });
  const malformed = await sealCommit(derived.kEnc, PID, "not hex");
  assert.deepEqual(await chooseCommit(p, [malformed]), { error: "none" });
});

test("findReveal: a reveal that matches the commitment gives nMac; any other aborts", async () => {
  const p = dataPairing();
  const found = await findReveal(p, V.commit, [V.revealBox]);
  assert.deepEqual(Array.from(found.nMac), Array.from(V.nMac));
  assert.deepEqual(await findReveal(p, V.commit, []), { error: "none" });
  assert.deepEqual(await findReveal(p, V.commit, [V.commitBox, V.box]), { error: "none" });
  assert.deepEqual(await findReveal(p, "0".repeat(64), [V.revealBox]), { error: "mismatch" });
  const forged = await sealReveal(derived.kEnc, PID, Uint8Array.from(V.nMac, (b) => b ^ 1));
  assert.deepEqual(await findReveal(p, V.commit, [forged]), { error: "mismatch" });
  const short = await sealReveal(derived.kEnc, PID, V.nMac.slice(1));
  assert.deepEqual(await findReveal(p, V.commit, [short]), { error: "mismatch" });
});

test("a commit box never opens as a request, a reveal or a hello (aad binds the kind)", async () => {
  for (const kind of ["req", "reveal", "hello"]) {
    await assert.rejects(openBox(derived.kEnc, PID, kind, V.commitBox), kind);
  }
  await assert.rejects(openBox(derived.kEnc, PID, "commit", V.revealBox));
});

test("startPairing: every session has its own key pair and nonce", async () => {
  const a = await startPairing();
  const b = await startPairing();
  assert.notEqual(toBase64url(a.nPhone), toBase64url(b.nPhone));
  assert.notEqual(toBase64url(a.publicRaw), toBase64url(b.publicRaw));
  assert.equal(a.nPhone.length, 32);
  assert.equal(a.publicRaw.length, 65);
  assert.equal(a.keys.privateKey.extractable, false);
});

test("startPairing: waiting for the commitment may be retried; after the hello nothing may", async () => {
  const s = await startPairing();
  const link = dataPairing();
  assert.equal(s.canRetry(), true);
  assert.deepEqual(await s.takeCommit(link, []), { error: "none" });
  assert.equal(s.canRetry(), true);
  assert.deepEqual(await s.takeCommit(link, [V.commitBox]), { commit: V.commit });
  assert.equal(s.canRetry(), true);
  s.markHelloSent();
  assert.equal(s.canRetry(), false);
  assert.equal(s.dead, false);
});

test("startPairing: interrupt wipes the nonce and the keys and ends the session", async () => {
  const s = await startPairing();
  const nonce = s.nPhone;
  s.markHelloSent();
  s.interrupt();
  assert.equal(s.dead, true);
  assert.deepEqual(Array.from(nonce), new Array(32).fill(0));
  assert.equal(s.keys, null);
  assert.equal(s.publicRaw, null);
  assert.equal(s.canRetry(), false);
  assert.deepEqual(await s.takeCommit(dataPairing(), [V.commitBox]), { error: "dead" });
});

test("startPairing: a second, different commitment ends the session, now or on a later look", async () => {
  const link = dataPairing();
  const other = await sealCommit(derived.kEnc, PID, "a".repeat(64));
  const same = await startPairing();
  assert.deepEqual(await same.takeCommit(link, [V.commitBox]), { commit: V.commit });
  assert.deepEqual(await same.takeCommit(link, [V.commitBox, V.commitBox]), { commit: V.commit });

  const together = await startPairing();
  assert.deepEqual(await together.takeCommit(link, [V.commitBox, other]), { error: "multiple" });
  assert.equal(together.dead, true);

  // The relay shows one commitment first and only the attacker's on the next look.
  const later = await startPairing();
  assert.deepEqual(await later.takeCommit(link, [V.commitBox]), { commit: V.commit });
  assert.deepEqual(await later.takeCommit(link, [other]), { error: "multiple" });
  assert.equal(later.dead, true);
  assert.equal(later.keys, null);
});

test("canAddPairing refuses a pid that already exists", () => {
  assert.equal(canAddPairing([], PID), true);
  assert.equal(canAddPairing(["0000000000000000"], PID), true);
  assert.equal(canAddPairing([PID], PID), false);
});

test("isFramed: true inside a frame or when window.top cannot be read", () => {
  const top = {};
  assert.equal(isFramed({ top, self: top }), false);
  assert.equal(isFramed({ top: {}, self: {} }), true);
  assert.equal(isFramed({ get top() { throw new Error("cross-origin"); }, self: {} }), true);
});

// ---------- signing with a fresh key ----------

test("signReply: a fresh key signs, and its own output verifies", async () => {
  const keys = await generateSigningKey();
  assert.equal(keys.privateKey.extractable, false);
  const reply = await signReply(keys.privateKey, replyFields());
  assert.deepEqual(Object.keys(reply), ["v", "t", "p", "rid", "d", "sig"]);
  assert.equal(reply.v, 1);
  assert.equal(reply.t, "reply");
  assert.equal(reply.p, PID);
  assert.equal(reply.rid, RID);
  assert.equal(reply.d, "allow");
  assert.equal(fromBase64url(reply.sig).length, 64);
  assert.equal(await verifyReply(keys.publicKey, replyFields(), reply.sig), true);
  assert.equal(await verifyReply(keys.publicKey, replyFields({ d: "deny" }), reply.sig), false);
  assert.equal(await verifyReply(keys.publicKey, replyFields({ sid: "other" }), reply.sig), false);
  const other = await generateSigningKey();
  assert.equal(await verifyReply(other.publicKey, replyFields(), reply.sig), false);
});

test("signReply: only allow and deny are signable", async () => {
  const keys = await generateSigningKey();
  await assert.rejects(signReply(keys.privateKey, replyFields({ d: "always" })));
  const deny = await signReply(keys.privateKey, replyFields({ d: "deny" }));
  assert.equal(deny.d, "deny");
});

test("exportPublicKey gives the 65-byte X9.63 form", async () => {
  const keys = await generateSigningKey();
  const raw = await exportPublicKey(keys.publicKey);
  assert.equal(raw.length, 65);
  assert.equal(raw[0], 4);
});

// ---------- hello ----------

test("sealHello: the Mac side can open it and read the key and nonce", async () => {
  const pubRaw = fromBase64url(V.pub);
  const hello = await sealHello(derived.kEnc, PID, pubRaw, V.nPhone);
  assert.deepEqual(Object.keys(hello), ["v", "t", "p", "box"]);
  assert.equal(hello.v, 1);
  assert.equal(hello.t, "hello");
  assert.equal(hello.p, PID);
  const inner = JSON.parse(await openBox(derived.kEnc, PID, "hello", hello.box));
  assert.deepEqual(inner, { n: toBase64url(V.nPhone), pub: V.pub });
  assert.ok(JSON.stringify(hello).length < 512, "fits the 512-byte reply body limit");
});

test("sealHello: fresh nonce each time; a pinned nonce is honoured", async () => {
  const pubRaw = fromBase64url(V.pub);
  const a = await sealHello(derived.kEnc, PID, pubRaw, V.nPhone);
  const b = await sealHello(derived.kEnc, PID, pubRaw, V.nPhone);
  assert.notEqual(a.box, b.box);
  const pinned = await sealHello(derived.kEnc, PID, pubRaw, V.nPhone, NONCE);
  assert.equal(toHex(fromBase64url(pinned.box).slice(0, 12)), "000102030405060708090a0b");
});

test("a hello box does not open as a request box (aad binds the kind)", async () => {
  const hello = await sealHello(derived.kEnc, PID, fromBase64url(V.pub), V.nPhone);
  await assert.rejects(openBox(derived.kEnc, PID, "req", hello.box));
});

// ---------- negative: box ----------

test("tampered box fails to open (every region)", async () => {
  const bytes = fromBase64url(V.box);
  for (const at of [0, 11, 12, 30, bytes.length - 17, bytes.length - 1]) {
    const bad = Uint8Array.from(bytes);
    bad[at] ^= 0x01;
    await assert.rejects(openBox(derived.kEnc, PID, "req", toBase64url(bad)), `byte ${at}`);
  }
});

test("box: truncated, empty, extended, wrong pid, wrong key and bad encoding all fail", async () => {
  const bytes = fromBase64url(V.box);
  await assert.rejects(openBox(derived.kEnc, PID, "req", toBase64url(bytes.slice(0, bytes.length - 1))));
  await assert.rejects(openBox(derived.kEnc, PID, "req", toBase64url(bytes.slice(0, 20))));
  await assert.rejects(openBox(derived.kEnc, PID, "req", ""));
  await assert.rejects(openBox(derived.kEnc, PID, "req", V.box + "AA"));
  await assert.rejects(openBox(derived.kEnc, "2f250188ab592767", "req", V.box));
  await assert.rejects(openBox(derived.kEnc, PID, "req", "not base64url!"));
  const other = await deriveAll(Uint8Array.from(S, (b) => b ^ 0xff));
  await assert.rejects(openBox(other.kEnc, PID, "req", V.box));
});

// ---------- negative: ack ----------

test("tampered ack fails", async () => {
  const good = { v: 1, t: "ack", p: PID, rid: RID, r: "applied", mac: V.ackMac };
  assert.equal(await verifyAck(derived.kAck, PID, good), true);

  const flipped = fromBase64url(V.ackMac);
  flipped[0] ^= 1;
  const cases = {
    "result changed": { ...good, r: "late" },
    "rid changed": { ...good, rid: "AAECAwQFBgcICQoLDA0ODx" },
    "pairing changed": { ...good, p: "2f250188ab592767" },
    "mac bit flipped": { ...good, mac: toBase64url(flipped) },
    "mac missing": { ...good, mac: undefined },
    "mac empty": { ...good, mac: "" },
    "mac not base64url": { ...good, mac: "!!!" },
    "unknown result": { ...good, r: "approved" },
    "wrong type": { ...good, t: "req" },
    "wrong version": { ...good, v: 2 },
    "not an object": null,
  };
  for (const [name, ack] of Object.entries(cases)) {
    assert.equal(await verifyAck(derived.kAck, PID, ack), false, name);
  }
});

test("ack under another pairing's key fails", async () => {
  const other = await deriveAll(Uint8Array.from(S, (b) => b ^ 0xff));
  const ack = { v: 1, t: "ack", p: PID, rid: RID, r: "applied", mac: V.ackMac };
  assert.equal(await verifyAck(other.kAck, PID, ack), false);
});

// ---------- derived keys ----------

test("derived keys are non-extractable and deriveAll checks its input", async () => {
  assert.equal(derived.kEnc.extractable, false);
  assert.equal(derived.kAck.extractable, false);
  await assert.rejects(subtleExport(derived.kEnc));
  await assert.rejects(deriveAll(new Uint8Array(31)));
  await assert.rejects(deriveAll(new Uint8Array(33)));
  await assert.rejects(deriveAll("not bytes"));
});

function subtleExport(key) {
  return globalThis.crypto.subtle.exportKey("raw", key);
}

// ---------- parseFragment ----------

const secretParam = toBase64url(S);

test("parseFragment: pairing link with defaults", () => {
  const r = parseFragment(`#v=1&s=${secretParam}`);
  assert.equal(r.kind, "pair");
  assert.deepEqual(Array.from(r.secret), Array.from(S));
  assert.equal(r.server, "https://ntfy.sh");
  assert.equal(r.token, null);
});

test("parseFragment: custom server and token", () => {
  const u = encodeURIComponent("https://ntfy.example.org/");
  const r = parseFragment(`#v=1&s=${secretParam}&u=${u}&t=tk_abc123`);
  assert.equal(r.server, "https://ntfy.example.org");
  assert.equal(r.token, "tk_abc123");
});

test("parseFragment: request and list routes", () => {
  assert.deepEqual(parseFragment(`#r=${RID}`), { kind: "request", rid: RID });
  assert.deepEqual(parseFragment(""), { kind: "list" });
  assert.deepEqual(parseFragment("#"), { kind: "list" });
  assert.deepEqual(parseFragment(undefined), { kind: "list" });
});

test("parseFragment rejects unknown versions", () => {
  for (const v of ["0", "2", "10", "", "1.0", "01"]) {
    assert.throws(() => parseFragment(`#v=${v}&s=${secretParam}`), /version/, `v=${v}`);
  }
  assert.throws(() => parseFragment(`#s=${secretParam}`), /version/);
});

test("parseFragment rejects a wrong-length s", () => {
  for (const n of [0, 1, 16, 31, 33, 64]) {
    const s = toBase64url(new Uint8Array(n));
    assert.throws(() => parseFragment(`#v=1&s=${s}`), undefined, `${n} bytes`);
  }
  assert.throws(() => parseFragment("#v=1"), /missing secret/);
  assert.throws(() => parseFragment("#v=1&s=%%%"));
  assert.throws(() => parseFragment(`#v=1&s=${secretParam}=`));
});

test("parseFragment rejects malformed and hostile fragments", () => {
  const bad = [
    `#v=1&s=${secretParam}&x=1`,
    `#v=1&s=${secretParam}&s=${secretParam}`,
    `#v=1&s=${secretParam}&u=${encodeURIComponent("http://ntfy.sh")}`,
    `#v=1&s=${secretParam}&u=${encodeURIComponent("https://user:pw@ntfy.sh")}`,
    `#v=1&s=${secretParam}&u=${encodeURIComponent("javascript:alert(1)")}`,
    `#v=1&s=${secretParam}&u=nonsense`,
    `#r=${RID}&v=1`,
    "#r=",
    "#r=has space",
    `#r=${"a".repeat(65)}`,
    "#garbage",
    "#=1",
  ];
  for (const hash of bad) assert.throws(() => parseFragment(hash), hash);
});

// ---------- ntfy setup view ----------

function ntfyStepsView() {
  const html = readFileSync(new URL("./index.html", import.meta.url), "utf8");
  const elements = new Map();
  const get = (id) => {
    if (!elements.has(id)) {
      const markup = html.match(new RegExp(`<[^>]+\\bid="${id}"[^>]*>`))?.[0];
      assert.ok(markup, `Missing markup for ${id}`);
      elements.set(id, {
        markup,
        hidden: /\bhidden\b/.test(markup),
        removeAttribute(name) { delete this[name]; },
        select() { this.selected = true; },
      });
    }
    return elements.get(id);
  };
  return { get, html };
}

test("ntfy setup: the Android link works for a root server, with or without a port", () => {
  const { get, html } = ntfyStepsView();
  assert.equal(get("ntfy-shortcut").hidden, true);
  assert.match(html, /Subscribe in ntfy on Android/);
  assert.match(html, /subscribe manually on iPhone or Android/);

  const hosts = ["ntfy.sh", "relay.example:8443"];
  for (const host of hosts) {
    const server = `https://${host}`;
    const route = parseFragment(`#v=1&s=${secretParam}&u=${encodeURIComponent(server + "/")}`);
    showNtfySteps({ ...route, topics: derived.topics }, get);

    assert.equal(get("ntfy-shortcut").hidden, false);
    assert.equal(get("ntfy-subscribe").href, `ntfy://${host}/${V.alert}`);
    assert.equal(get("server-field").value, server);
    assert.equal(get("topic-field").value, V.alert);
  }
});

test("ntfy setup: a server prefix uses the full manual address and removes a stale shortcut", async () => {
  const { get, html } = ntfyStepsView();
  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get);

  const server = "https://relay.example:8443/services/ntfy%2Bbellhop";
  const route = parseFragment(`#v=1&s=${secretParam}&u=${encodeURIComponent(server + "/")}&t=fixture`);
  const copied = [];
  showNtfySteps({ ...route, topics: derived.topics }, get, async (value) => copied.push(value));

  assert.equal(get("ntfy-shortcut").hidden, true);
  assert.equal(get("ntfy-subscribe").href, undefined);
  assert.equal(get("server-field").value, server);
  assert.equal(get("topic-field").value, V.alert);
  for (const name of ["server", "topic"]) {
    assert.ok(html.includes(`<label for="${name}-field">`));
    assert.match(get(`${name}-field`).markup, /\breadonly\b/);
    assert.equal(get(`copy-${name}`).textContent, `Copy ${name}`);
    await get(`copy-${name}`).onclick();
    assert.equal(get(`copy-${name}`).textContent, "Copied");
  }
  assert.deepEqual(copied, [server, V.alert]);
});

test("ntfy setup: selects the server and topic if the clipboard is unavailable", async () => {
  const { get } = ntfyStepsView();
  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, async () => {
    throw new Error("Clipboard unavailable");
  });
  for (const name of ["server", "topic"]) {
    await get(`copy-${name}`).onclick();
    assert.equal(get(`${name}-field`).selected, true);
    assert.equal(get(`copy-${name}`).textContent, "Select and copy");
  }
});

// ---------- request details ----------

test("parseRequest accepts a complete request and rejects the rest", () => {
  const req = {
    v: 1, t: "req", rid: RID, sid: V.sid, agent: "Claude", title: "t", where: "~/p",
    tool: "Edit", cat: "edit", show: "swift build", digest: V.digest, exp: 1796472000,
  };
  assert.equal(parseRequest(JSON.stringify(req)).show, "swift build");
  const bad = [
    { ...req, cat: "root" },
    { ...req, cat: "shell" },  // shell commands are never sent to the phone
    { ...req, exp: "1796472000" },
    { ...req, exp: 1.5 },
    { ...req, rid: "bad rid" },
    { ...req, show: 5 },
    { ...req, t: "hello" },
    { ...req, v: 2 },
    { ...req, sid: undefined },
  ];
  for (const b of bad) assert.throws(() => parseRequest(JSON.stringify(b)), JSON.stringify(b));
  assert.throws(() => parseRequest("null"));
  assert.throws(() => parseRequest("not json"));
});

test("showLines splits on line feeds and flags the quoted lines", () => {
  const show = 'Write /p/a.txt\nmode: "x"\n> --- edit\n> \n> > nested\n>no space\n > indented';
  assert.deepEqual(showLines(show), [
    { text: "Write /p/a.txt", quoted: false },
    { text: 'mode: "x"', quoted: false },
    { text: "> --- edit", quoted: true },
    { text: "> ", quoted: true },
    { text: "> > nested", quoted: true },
    { text: ">no space", quoted: false },
    { text: " > indented", quoted: false },
  ]);
});

test("showLines breaks a line at no other character and keeps every one", () => {
  for (const c of ["\r", "\u2028", "\u2029", "\u0085", "\u000b", "\u000c"]) {
    const show = `> a${c}--- with`;
    assert.deepEqual(showLines(show), [{ text: show, quoted: true }], `U+${c.codePointAt(0).toString(16)}`);
  }
  assert.deepEqual(showLines("> a\r\n> b"), [{ text: "> a\r", quoted: true }, { text: "> b", quoted: true }]);
});

test("showLines takes a show with no quoting, and blank lines", () => {
  const unquoted = "Edit /p/a.txt\n--- replace\na\n--- with\nb";
  assert.deepEqual(showLines(unquoted).map((l) => l.quoted), [false, false, false, false, false]);
  assert.equal(showLines(unquoted).map((l) => l.text).join("\n"), unquoted);
  assert.deepEqual(showLines("a\n\nb\n").map((l) => l.text), ["a", "", "b", ""]);
});

// An element as far as drawing uses one: it makes children and takes text or children.
const fakeElement = () => ({
  ownerDocument: { createElement: (tag) => ({ tag }) },
  replaceChildren(...children) { this.children = children; },
});

test("drawShow draws one element per line, as text", () => {
  const block = fakeElement();
  drawShow(block, "Write /p/a.txt\n> <b>bold</b>  \t\n> ");
  assert.deepEqual(block.children, [
    { tag: "span", className: "line", textContent: "Write /p/a.txt" },
    { tag: "span", className: "line quoted", textContent: "> <b>bold</b>  \t" },
    { tag: "span", className: "line quoted", textContent: "> " },
  ]);
});

test("drawRequest puts every field in its own element and draws show line by line", () => {
  const elements = {};
  const $ = (id) => (elements[id] ??= fakeElement());
  drawRequest({
    agent: "Codex", title: "<b>Fix</b>", where: "proj", cat: "read", tool: "Grep",
    show: "Grep x\nin /p\n> <i>y</i>",
  }, $);
  const { "req-show": block, ...fields } = elements;
  assert.deepEqual(
    Object.fromEntries(Object.entries(fields).map(([id, element]) => [id, element.textContent])),
    {
      "req-agent": "Codex", "req-title": "<b>Fix</b>", "req-where": "proj",
      "req-category": "Reads a file in the project", "req-tool": "Grep",
    },
  );
  assert.deepEqual(block.children, [
    { tag: "span", className: "line", textContent: "Grep x" },
    { tag: "span", className: "line", textContent: "in /p" },
    { tag: "span", className: "line quoted", textContent: "> <i>y</i>" },
  ]);
  // The request's text is drawn only as lines, never set on the block as one string.
  assert.equal(block.textContent, undefined);
});

test("relay.css keeps runs of spaces in a request's fields and text, and wraps them in the page", () => {
  const read = (name) => readFileSync(new URL(name, import.meta.url), "utf8");
  const rules = [...read("./relay.css").replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g)]
    .map(([, selectors, body]) => ({
      selectors: selectors.split(",").map((s) => s.trim()),
      spacing: [...body.matchAll(/(?:^|;)\s*white-space\s*:\s*([^;]+)/g)].map((m) => m[1].trim()),
      anywhere: /overflow-wrap\s*:\s*anywhere/.test(body),
    }));
  for (const selector of [".show", "#req-title", "#req-where", "#req-tool"]) {
    const own = rules.filter((r) => r.selectors.includes(selector));
    // Not `break-spaces`: it gives a long run rows of its own, which can push text out of view.
    assert.deepEqual(own.flatMap((r) => r.spacing), ["pre-wrap"], selector);
    assert.ok(own.some((r) => r.anywhere), selector);
  }
  // The text of `.show` is in its lines, so a rule on them would override the block's.
  const lines = rules.filter((r) => r.selectors.some((s) => /^\.show |\.(line|quoted)(?![\w-])/.test(s)));
  assert.ok(lines.length > 0);
  assert.deepEqual(lines.flatMap((r) => r.spacing), []);
  // The rules reach nothing unless the page still has these elements.
  const html = read("./index.html");
  for (const id of ["req-title", "req-where", "req-tool"]) assert.ok(html.includes(`id="${id}"`), id);
  assert.match(html.match(/<[^>]+\bid="req-show"[^>]*>/)?.[0] ?? "", /\bclass="show"/);
});

// ---------- request screen ----------

// Lets every pending promise step run. No test here waits on a clock.
const settle = () => new Promise((resolve) => setImmediate(resolve));

const pending = () => {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
};

const NOW = 1_796_000_000_000;
const APPLIED = new Map([["A", "applied"]]);

// A Storage over a Map, which a test can share between pages or read back.
function fakeStorage(entries = new Map()) {
  return {
    entries,
    get length() { return entries.size; },
    key: (i) => [...entries.keys()][i] ?? null,
    getItem: (key) => entries.get(key) ?? null,
    setItem: (key, value) => { entries.set(key, String(value)); },
    removeItem: (key) => { entries.delete(key); },
  };
}

// The shared elements, a clock the test moves, and `open`, which shows a request the way the page
// does: each screen retires the one before it. Sends and ack reads stay pending until the test
// settles them.
function requestPage({ storage = fakeStorage(), answers } = {}) {
  const elements = new Map();
  const $ = (id) => {
    if (!elements.has(id)) elements.set(id, { textContent: "", hidden: false, disabled: true });
    return elements.get(id);
  };
  let now = NOW;
  let shown = 0;
  let timers = [];
  const later = (fn, ms) => timers.push({ at: now + ms, fn });
  const page = {
    $,
    storage,
    answers: answers ?? answerStore(() => storage, () => now),
    // How far the clock moves each time the screen reads it.
    creep: 0,
    sends: [],
    reads: [],
    sleeping: () => timers.length,
    leave: () => { shown += 1; },
    async advance(ms) {
      const end = now + ms;
      for (;;) {
        timers.sort((a, b) => a.at - b.at);
        if (!timers.length || timers[0].at > end) break;
        const next = timers.shift();
        now = next.at;
        next.fn();
        await settle();
      }
      now = end;
    },
    // Moves the clock without running timers, as when a phone has put the page to sleep.
    jump: (ms) => { now += ms; },
    // The scroll position stays across requests, as it does on the shared element.
    open(rid, { lifetime = 60, scrollHeight = 300, pid = PID } = {}) {
      const mine = ++shown;
      Object.assign($("req-show"), { clientHeight: 100, scrollHeight });
      showRequestScreen({ rid, exp: NOW / 1000 + lifetime }, $, {
        current: () => mine === shown,
        send: (d) => {
          const send = { rid, d, ...pending() };
          page.sends.push(send);
          return send.promise;
        },
        readAcks: () => {
          const read = pending();
          page.reads.push(read);
          return read.promise;
        },
        later,
        sleep: (ms) => new Promise((resolve) => later(resolve, ms)),
        now: () => {
          const read = now;
          now += page.creep;
          return read;
        },
        frame: (fn) => fn(),
        pid,
        answers: page.answers,
      });
    },
    scroll(top) {
      $("req-show").scrollTop = top;
      $("req-show").onscroll();
    },
    scrollToEnd() {
      page.scroll(200);
    },
    async ready() {
      page.scrollToEnd();
      await page.advance(1500);
    },
    // A browser ignores a tap on a disabled button, so calling the handler is what shows that the
    // attribute is not the only guard.
    tap(id) {
      $(id).onclick();
    },
    screen: () => ({
      approve: $("approve").disabled,
      deny: $("deny").disabled,
      hint: $("req-hint").hidden,
      countdown: $("req-countdown").textContent,
      result: $("req-result").textContent,
    }),
  };
  return page;
}

test("request screen: allow waits for both the end of the text and the wait, then sends once", async () => {
  const page = requestPage();
  page.open("A");
  assert.deepEqual(page.screen(), { approve: true, deny: false, hint: false, countdown: "1:00 left", result: "" });
  await page.advance(1500);
  assert.equal(page.$("approve").disabled, true);
  page.scrollToEnd();
  assert.equal(page.$("approve").disabled, false);
  page.tap("approve");
  page.tap("approve");
  page.tap("deny");
  assert.deepEqual(page.sends.map((s) => s.d), ["allow"]);
  assert.deepEqual([page.$("approve").disabled, page.$("deny").disabled], [true, true]);
  assert.equal(page.$("req-result").textContent, "Sending...");
});

test("request screen: a tap before the gates pass sends nothing", async () => {
  const unread = requestPage();
  unread.open("A");
  await unread.advance(1500);
  unread.tap("approve");
  assert.deepEqual(unread.sends, []);
  assert.equal(unread.$("req-result").textContent, "");

  const early = requestPage();
  early.open("A");
  early.scrollToEnd();
  await early.advance(1499);
  early.tap("approve");
  assert.deepEqual(early.sends, []);
  await early.advance(1);
  early.tap("approve");
  assert.deepEqual(early.sends.map((s) => s.d), ["allow"]);
});

test("request screen: only a position within 2 pixels of the end counts", async () => {
  const page = requestPage();
  page.open("A");
  await page.advance(1500);
  page.scroll(197);
  assert.equal(page.$("approve").disabled, true);
  page.scroll(198);
  assert.equal(page.$("approve").disabled, false);
});

test("request screen: a text that needs no scrolling can be approved after the wait", async () => {
  const page = requestPage();
  page.open("A", { scrollHeight: 100 });
  await page.advance(1500);
  assert.equal(page.$("approve").disabled, false);
  page.tap("approve");
  assert.deepEqual(page.sends.map((s) => s.d), ["allow"]);
});

test("request screen: A's scroll position does not count as reading B", async () => {
  const page = requestPage();
  page.open("A");
  page.scrollToEnd();
  page.open("B");
  await page.advance(1500);
  assert.equal(page.$("approve").disabled, true);
  page.tap("approve");
  assert.deepEqual(page.sends, []);
});

test("request screen: deny sends at once", () => {
  const page = requestPage();
  page.open("A");
  page.tap("deny");
  assert.deepEqual(page.sends.map((s) => s.d), ["deny"]);
});

test("request screen: an expired request sends nothing", async () => {
  const page = requestPage();
  page.open("A", { lifetime: 3 });
  await page.ready();
  await page.advance(1500);
  assert.deepEqual(page.screen(), { approve: true, deny: true, hint: true, countdown: "Expired", result: "" });
  page.tap("approve");
  page.tap("deny");
  assert.deepEqual(page.sends, []);
});

test("request screen: expiry counts before the countdown has caught up", async () => {
  const page = requestPage();
  page.open("A");
  await page.ready();
  page.jump(60_000);
  assert.equal(page.$("approve").disabled, false);
  page.tap("approve");
  page.tap("deny");
  assert.deepEqual(page.sends, []);
});

test("request screen: expiry once seen holds when the clock steps back", async () => {
  const seenBy = {
    countdown: (page) => page.advance(60_000),
    refresh: (page) => { page.jump(60_000); page.scrollToEnd(); },
    "tap on Approve": (page) => { page.jump(60_000); page.tap("approve"); },
    "tap on Deny": (page) => { page.jump(60_000); page.tap("deny"); },
  };
  for (const [name, see] of Object.entries(seenBy)) {
    const page = requestPage();
    const off = () => assert.deepEqual([page.$("approve").disabled, page.$("deny").disabled], [true, true], name);
    page.open("A");
    await page.ready();
    await see(page);
    off();
    page.jump(-60_000);
    page.scrollToEnd();
    off();
    page.tap("approve");
    page.tap("deny");
    assert.deepEqual(page.sends, [], name);
    await page.advance(1000);
    assert.equal(page.$("req-countdown").textContent, "Expired", name);
  }
});

test("request screen: expiry in the middle of a redraw does not split the buttons", async () => {
  const page = requestPage();
  page.open("A");
  await page.ready();
  page.jump(57_500);
  page.creep = 1000;
  page.scrollToEnd();
  assert.equal(page.$("approve").disabled, page.$("deny").disabled);
  page.scrollToEnd();
  assert.deepEqual([page.$("approve").disabled, page.$("deny").disabled], [true, true]);
});

const ANSWERS = [
  { d: "allow", name: "Approve", same: "approve", other: "deny" },
  { d: "deny", name: "Deny", same: "deny", other: "approve" },
];
const couldNotSend = (name) => `Could not send. Tap ${name} to try again. To change your answer, use your Mac.`;
const youTapped = (name) => `You tapped ${name}. You can send it again. To change your answer, use your Mac.`;
const disabled = (page, ...ids) => ids.map((id) => page.$(id).disabled);
const MAY_NOT_HAVE_ARRIVED = "This request has expired. Your answer may not have reached your Mac.";

// Sends `answer` for A and has the send fail.
async function failedSend(page, { same }) {
  page.open("A");
  await page.ready();
  page.tap(same);
  page.sends.at(-1).reject(new Error("offline"));
  await settle();
}

for (const answer of ANSWERS) {
  const { d, name, same, other } = answer;

  test(`request screen: after a failed ${d}, only ${d} can be sent again, and its ack shows`, async () => {
    const page = requestPage();
    await failedSend(page, answer);
    assert.equal(page.$("req-result").textContent, couldNotSend(name));
    assert.deepEqual(disabled(page, same, other), [false, true]);
    page.tap(other);
    assert.deepEqual(page.sends.map((s) => s.d), [d]);
    assert.equal(page.$("req-result").textContent, couldNotSend(name));
    assert.deepEqual(disabled(page, same, other), [false, true]);
    page.tap(same);
    assert.deepEqual(page.sends.map((s) => s.d), [d, d]);
    page.sends[1].resolve();
    await settle();
    await page.advance(2000);
    page.reads[0].resolve(APPLIED);
    await settle();
    assert.equal(page.$("req-result").textContent, "Applied on your Mac");
  });

  test(`request screen: a reopened ${d} that runs out no longer offers to send it`, async () => {
    const page = requestPage();
    await failedSend(page, answer);
    page.open("A");
    assert.equal(page.$("req-result").textContent, youTapped(name));
    await page.advance(57_000);
    assert.equal(page.$("req-result").textContent, youTapped(name));
    await page.advance(3000);
    assert.equal(page.$("req-result").textContent, MAY_NOT_HAVE_ARRIVED);
    assert.deepEqual(disabled(page, same, other), [true, true]);
  });

  test(`request screen: a failed ${d} that then runs out no longer offers to send it`, async () => {
    const page = requestPage();
    await failedSend(page, answer);
    assert.equal(page.$("req-result").textContent, couldNotSend(name));
    await page.advance(60_000);
    assert.equal(page.$("req-result").textContent, MAY_NOT_HAVE_ARRIVED);
    assert.deepEqual(disabled(page, same, other), [true, true]);
  });

  test(`request screen: ${d} failing after expiry does not offer to send it`, async () => {
    // The countdown saw the request run out, or the phone slept through it.
    for (const pass of ["advance", "jump"]) {
      const page = requestPage();
      page.open("A");
      await page.ready();
      page.tap(same);
      await page[pass](60_000);
      assert.equal(page.$("req-result").textContent, "Sending...", pass);
      page.sends[0].reject(new Error("offline"));
      await settle();
      assert.equal(page.$("req-result").textContent, MAY_NOT_HAVE_ARRIVED, pass);
      assert.deepEqual(disabled(page, same, other), [true, true], pass);
    }
  });

  test(`request screen: reopening keeps to ${d} after a failure, no confirmation, a closed page or a reload`, async () => {
    const ends = {
      "a failed send": async (page) => {
        page.sends[0].reject(new Error("offline"));
        await settle();
      },
      "no confirmation": async (page) => {
        page.sends[0].resolve();
        await settle();
        for (let i = 0; i < 3; i++) {
          await page.advance(2000);
          page.reads[i].resolve(new Map());
          await settle();
        }
        assert.equal(page.$("req-result").textContent, "No confirmation from your Mac");
      },
      "a send that never returned": async () => {},
    };
    for (const [how, end] of Object.entries(ends)) {
      for (const reload of [false, true]) {
        const label = `${how}, reload ${reload}`;
        const first = requestPage();
        first.open("A");
        await first.ready();
        first.tap(same);
        await end(first);
        first.leave();
        // A reload is a new page with a new store over the same storage.
        const page = reload ? requestPage({ storage: first.storage }) : first;
        const before = page.sends.length;
        page.open("A");
        assert.equal(page.$("req-result").textContent, youTapped(name), label);
        assert.equal(page.$(other).disabled, true, label);
        await page.ready();
        assert.deepEqual(disabled(page, same, other), [false, true], label);
        page.tap(other);
        assert.equal(page.sends.length, before, label);
        page.tap(same);
        assert.deepEqual(page.sends.slice(before).map((s) => s.d), [d], label);
      }
    }
  });

  test(`request screen: ${d} started in another tab holds in this one`, async () => {
    const storage = fakeStorage();
    const here = requestPage({ storage });
    const there = requestPage({ storage });
    here.open("A");
    await here.ready();
    there.open("A");
    await there.ready();
    there.tap(same);
    // Nothing has redrawn this tab: the tap itself is what finds the other answer.
    assert.equal(here.$(other).disabled, false);
    here.tap(other);
    assert.deepEqual(here.sends, []);
    assert.equal(here.$("req-result").textContent, youTapped(name));
    assert.deepEqual(disabled(here, same, other), [false, true]);
  });

  test(`request screen: the countdown's redraw shows ${d} started in another tab`, async () => {
    const storage = fakeStorage();
    const here = requestPage({ storage });
    here.open("A");
    await here.ready();
    const there = requestPage({ storage });
    there.open("A");
    await there.ready();
    there.tap(same);
    await here.advance(1000);
    assert.equal(here.$("req-result").textContent, youTapped(name));
    assert.deepEqual(disabled(here, same, other), [false, true]);
  });

  test(`request screen: ${d} is recorded before its send starts, with no request text or key`, async () => {
    const page = requestPage();
    page.open("A");
    await page.ready();
    assert.equal(page.storage.entries.size, 0);
    page.tap(same);
    assert.deepEqual([...page.storage.entries], [
      [`bellhop-answer:${PID}:A`, JSON.stringify({ d, exp: NOW / 1000 + 60 })],
    ]);
  });
}

test("request screen: a recorded answer does not touch another request or another Mac's", async () => {
  const page = requestPage();
  await failedSend(page, ANSWERS[1]);
  for (const [rid, pid] of [["B", PID], ["A", "0000000000000000"]]) {
    page.open(rid, { pid });
    assert.equal(page.$("req-result").textContent, "", `${pid} ${rid}`);
    await page.ready();
    assert.deepEqual(disabled(page, "approve", "deny"), [false, false], `${pid} ${rid}`);
  }
  page.tap("approve");
  assert.deepEqual(page.sends.map((s) => s.d), ["deny", "allow"]);
});

test("request screen: a recorded allow still needs the text read and the wait", async () => {
  const page = requestPage();
  await failedSend(page, ANSWERS[0]);
  page.open("A");
  await page.advance(1500);
  page.tap("approve");
  assert.equal(page.$("approve").disabled, true);
  page.open("A");
  page.scrollToEnd();
  await page.advance(1499);
  page.tap("approve");
  assert.equal(page.sends.length, 1);
  await page.advance(1);
  page.tap("approve");
  assert.deepEqual(page.sends.map((s) => s.d), ["allow", "allow"]);
});

test("request screen: a recorded answer on an expired request sends nothing", async () => {
  for (const { same, other, ...answer } of ANSWERS) {
    const page = requestPage();
    await failedSend(page, { same, ...answer });
    page.jump(60_000);
    page.tap(same);
    page.tap(other);
    assert.equal(page.sends.length, 1);
    assert.equal(page.$("req-result").textContent, MAY_NOT_HAVE_ARRIVED);
    assert.deepEqual(disabled(page, same, other), [true, true]);
    page.open("A", { lifetime: 0 });
    page.tap(same);
    assert.equal(page.sends.length, 1);
    // Nothing offers to send what can no longer be sent.
    assert.equal(page.$("req-result").textContent, "");
  }
});

test("request screen: expiry replaces no line that does not offer to send again", async () => {
  const sent = async (page) => {
    page.sends[0].resolve();
    await settle();
  };
  const acked = (result) => async (page) => {
    await sent(page);
    await page.advance(2000);
    page.reads[0].resolve(new Map([["A", result]]));
    await settle();
  };
  const cases = {
    "Sending...": async () => {},
    "Sent. Waiting for your Mac...": sent,
    "Applied on your Mac": acked("applied"),
    "Too late: answered or expired": acked("late"),
    "Your Mac rejected the reply": acked("rejected"),
    "No confirmation from your Mac": async (page) => {
      await sent(page);
      for (let i = 0; i < 3; i++) {
        await page.advance(2000);
        page.reads[i].resolve(new Map());
        await settle();
      }
    },
  };
  for (const [line, reach] of Object.entries(cases)) {
    const page = requestPage();
    // A failed send first, so that the line offered to send again before this one replaced it.
    await failedSend(page, ANSWERS[0]);
    page.sends.length = 0;
    page.tap("approve");
    await reach(page);
    assert.equal(page.$("req-result").textContent, line);
    await page.advance(60_000);
    assert.equal(page.$("req-countdown").textContent, "Expired", line);
    assert.equal(page.$("req-result").textContent, line);
  }
});

test("request screen: a retired screen's expired answer writes nothing on the next one", async () => {
  const page = requestPage();
  page.open("A");
  await page.ready();
  page.tap("approve");
  page.open("B", { lifetime: 600 });
  page.jump(60_000);
  page.sends[0].reject(new Error("offline"));
  await settle();
  await page.advance(1000);
  assert.equal(page.$("req-result").textContent, "");
});

test("request screen: storage that fails or is missing still holds the rule in this page", async () => {
  const refuse = () => { throw new Error("denied"); };
  const broken = {
    "getItem throws": () => ({ ...fakeStorage(), getItem: refuse }),
    "setItem throws": () => ({ ...fakeStorage(), setItem: refuse }),
    "every call throws": () => ({
      get length() { return refuse(); },
      key: refuse, getItem: refuse, setItem: refuse, removeItem: refuse,
    }),
    "no storage": () => undefined,
    "reaching for storage throws": refuse,
  };
  for (const [name, make] of Object.entries(broken)) {
    const storage = () => make();
    const page = requestPage({ answers: answerStore(storage, () => NOW) });
    await failedSend(page, ANSWERS[0]);
    assert.equal(page.$("req-result").textContent, couldNotSend("Approve"), name);
    page.open("A");
    assert.equal(page.$("req-result").textContent, youTapped("Approve"), name);
    page.tap("deny");
    assert.equal(page.sends.length, 1, name);
    await page.ready();
    page.tap("approve");
    assert.deepEqual(page.sends.map((s) => s.d), ["allow", "allow"], name);
  }
});

test("answerStore: malformed stored values are ignored", async () => {
  const values = [
    "", "nonsense", "{", "null", "5", '"allow"', "[]", "{}", '{"d":"ALLOW"}', '{"d":true}', '{"d":["allow"]}',
  ];
  for (const value of values) {
    const page = requestPage();
    page.storage.setItem(`bellhop-answer:${PID}:A`, value);
    assert.equal(page.answers.get(PID, "A"), null, value);
    page.open("A");
    assert.equal(page.$("req-result").textContent, "", value);
    await page.ready();
    assert.deepEqual(disabled(page, "approve", "deny"), [false, false], value);
    page.tap("deny");
    assert.equal(page.answers.get(PID, "A"), "deny", value);
  }
});

test("answerStore: the first answer wins, and a read answer outlasts storage", () => {
  const storage = fakeStorage();
  const exp = NOW / 1000 + 60;
  const first = answerStore(() => storage, () => NOW);
  first.set(PID, "A", "allow", exp);
  first.set(PID, "A", "deny", exp);
  assert.equal(first.get(PID, "A"), "allow");
  const second = answerStore(() => storage, () => NOW);
  second.set(PID, "A", "deny", exp);
  assert.equal(second.get(PID, "A"), "allow");
  storage.entries.clear();
  assert.equal(second.get(PID, "A"), "allow");
});

test("answerStore: creating a store drops old stored answers and keeps the rest", () => {
  const day = 86_400;
  const at = NOW / 1000;
  const entry = (exp) => JSON.stringify({ d: "allow", exp });
  const storage = fakeStorage(new Map([
    [`bellhop-answer:${PID}:old`, entry(at - day - 1)],
    ["bellhop-answer:0000000000000000:old", entry(at - day - 1)],
    [`bellhop-answer:${PID}:kept`, entry(at - day)],
    ["unrelated", entry(0)],
  ]));
  answerStore(() => storage, () => NOW);
  assert.deepEqual([...storage.entries.keys()], [`bellhop-answer:${PID}:kept`, "unrelated"]);
});

test("answerStore: storage that throws while a store is created does not stop it", () => {
  const refuse = () => { throw new Error("denied"); };
  const old = () => fakeStorage(new Map([[`bellhop-answer:${PID}:old`, JSON.stringify({ d: "allow", exp: 0 })]]));
  const stores = {
    "reaching for storage throws": refuse,
    "no storage": () => undefined,
    "length throws": () => Object.defineProperty(old(), "length", { get: refuse }),
    "key throws": () => ({ ...old(), key: refuse }),
    "getItem throws": () => ({ ...old(), getItem: refuse }),
    "removeItem throws": () => ({ ...old(), removeItem: refuse }),
  };
  for (const [name, storage] of Object.entries(stores)) {
    let answers;
    assert.doesNotThrow(() => { answers = answerStore(storage, () => NOW); }, name);
    answers.set(PID, "A", "deny", NOW / 1000 + 60);
    assert.equal(answers.get(PID, "A"), "deny", name);
  }
});

test("answerStore: recording drops old stored answers that this page never read", () => {
  const day = 86_400;
  const at = NOW / 1000;
  const storage = fakeStorage();
  const answers = answerStore(() => storage, () => NOW);
  // Written once this store exists, as by another tab.
  storage.setItem(`bellhop-answer:${PID}:old`, JSON.stringify({ d: "allow", exp: at - day - 1 }));
  storage.setItem(`bellhop-answer:${PID}:kept`, JSON.stringify({ d: "deny", exp: at - day }));
  answers.set(PID, "new", "allow", at + 60);
  assert.deepEqual([...storage.entries.keys()], [`bellhop-answer:${PID}:kept`, `bellhop-answer:${PID}:new`]);
});

// A Storage that counts more entries than it can name, as when another tab removes one midway.
function shrunkStorage() {
  const storage = fakeStorage();
  Object.defineProperty(storage, "length", { get: () => storage.entries.size + 1 });
  return storage;
}

test("answerStore: a key storage cannot name does not stop pruning or recording", () => {
  const storage = shrunkStorage();
  storage.setItem(`bellhop-answer:${PID}:stale`, JSON.stringify({ d: "allow", exp: NOW / 1000 - 86_401 }));
  const answers = answerStore(() => storage, () => NOW);
  assert.equal(storage.entries.size, 0);
  answers.set(PID, "old", "allow", NOW / 1000 - 86_401);
  answers.set(PID, "A", "deny", NOW / 1000 + 60);
  assert.deepEqual([...storage.entries.keys()], [`bellhop-answer:${PID}:A`]);
});

test("request screen: a key storage cannot name does not stop the send", async () => {
  const page = requestPage({ storage: shrunkStorage() });
  page.open("A");
  await page.ready();
  page.tap("approve");
  assert.deepEqual(page.sends.map((s) => s.d), ["allow"]);
  assert.equal(page.$("req-result").textContent, "Sending...");
});

test("answerStore: recording drops entries more than a day past their exp", () => {
  const day = 86_400;
  const at = NOW / 1000;
  for (const storage of [fakeStorage(), undefined]) {
    let now = NOW - 2 * day * 1000;
    const answers = answerStore(() => storage, () => now);
    storage?.setItem("unrelated", JSON.stringify({ d: "allow", exp: 0 }));
    answers.set(PID, "old", "allow", at - day - 1);
    answers.set(PID, "kept", "deny", at - day);
    now = NOW;
    answers.set(PID, "new", "allow", at + 60);
    assert.deepEqual(
      ["old", "kept", "new"].map((rid) => answers.get(PID, rid)),
      [null, "deny", "allow"],
    );
    if (storage) {
      assert.deepEqual([...storage.entries.keys()], [
        "unrelated", `bellhop-answer:${PID}:kept`, `bellhop-answer:${PID}:new`,
      ]);
    }
  }
});

test("request screen: the Mac's answer shows on the current screen", async () => {
  const cases = {
    applied: "Applied on your Mac",
    late: "Too late: answered or expired",
    rejected: "Your Mac rejected the reply",
  };
  for (const [result, message] of Object.entries(cases)) {
    const page = requestPage();
    page.open("A");
    page.tap("deny");
    page.sends[0].resolve();
    await settle();
    assert.equal(page.$("req-result").textContent, "Sent. Waiting for your Mac...");
    await page.advance(2000);
    page.reads[0].reject(new Error("offline"));
    await settle();
    await page.advance(2000);
    page.reads[1].resolve(new Map([["A", result]]));
    await settle();
    assert.equal(page.$("req-result").textContent, message);
  }
});

test("request screen: three polls with no answer say so", async () => {
  const page = requestPage();
  page.open("A");
  page.tap("deny");
  page.sends[0].resolve();
  await settle();
  for (let i = 0; i < 3; i++) {
    await page.advance(2000);
    page.reads[i].resolve(new Map());
    await settle();
  }
  assert.equal(page.reads.length, 3);
  assert.equal(page.$("req-result").textContent, "No confirmation from your Mac");
});

// A is sent, then B is opened while the send is still under way.
async function sentThenSwitched() {
  const page = requestPage();
  page.open("A");
  await page.ready();
  page.tap("approve");
  page.leave();
  page.open("B");
  return page;
}

test("request screen: A's failed send leaves B's buttons as they were", async () => {
  const page = await sentThenSwitched();
  page.sends[0].reject(new Error("offline"));
  await settle();
  assert.deepEqual([page.$("approve").disabled, page.$("deny").disabled], [true, false]);
  page.tap("approve");
  assert.deepEqual(page.sends.map((s) => s.rid), ["A"]);
});

test("request screen: A's failed send writes nothing under B", async () => {
  const page = await sentThenSwitched();
  page.sends[0].reject(new Error("offline"));
  await settle();
  assert.equal(page.$("req-result").textContent, "");
});

test("request screen: A's finished send says nothing under B and starts no polling", async () => {
  const page = await sentThenSwitched();
  const timers = page.sleeping();
  page.sends[0].resolve();
  await settle();
  assert.equal(page.$("req-result").textContent, "");
  assert.equal(page.sleeping(), timers);
});

test("request screen: A stops polling once B is open", async () => {
  const page = requestPage();
  page.open("A");
  page.tap("deny");
  page.sends[0].resolve();
  await settle();
  page.leave();
  page.open("B");
  await page.advance(10_000);
  assert.equal(page.reads.length, 0);
  assert.equal(page.$("req-result").textContent, "");
});

test("request screen: A's answer that arrives after B opened is not shown under B", async () => {
  const page = requestPage();
  page.open("A");
  page.tap("deny");
  page.sends[0].resolve();
  await settle();
  await page.advance(2000);
  page.leave();
  page.open("B");
  page.reads[0].resolve(APPLIED);
  await settle();
  assert.equal(page.$("req-result").textContent, "");
});

test("request screen: after Back nothing is written, sent or scheduled", async () => {
  const page = requestPage();
  page.open("A");
  await page.ready();
  page.leave();
  const ids = ["approve", "deny", "req-hint", "req-countdown", "req-result"];
  for (const id of ids) Object.assign(page.$(id), { textContent: "list", hidden: "list", disabled: "list" });
  page.tap("approve");
  page.tap("deny");
  page.scrollToEnd();
  await page.advance(10_000);
  assert.deepEqual(page.sends, []);
  assert.equal(page.sleeping(), 0);
  for (const id of ids) {
    const { textContent, hidden, disabled } = page.$(id);
    assert.deepEqual([textContent, hidden, disabled], ["list", "list", "list"], id);
  }
});

// ---------- data topic wire format ----------

test("sortData takes a request only as the bare box; a wrapper is ignored", async () => {
  const req = {
    v: 1, t: "req", rid: RID, sid: V.sid, agent: "Claude", title: "t", where: "~/p",
    tool: "Edit", cat: "edit", show: "swift build", digest: V.digest, exp: 1796472000,
  };
  const box = await sealBox(derived.kEnc, PID, "req", JSON.stringify(req), NONCE);
  const pairing = { pid: PID, kEnc: derived.kEnc, kAck: derived.kAck };
  const wrapped = JSON.stringify({ v: 1, t: "req", p: PID, box });

  const bare = await sortData(pairing, [box]);
  assert.equal(bare.requests.get(RID).show, "swift build");
  assert.equal((await sortData(pairing, [`  ${box}\n`])).requests.size, 1);

  const other = await sortData(pairing, [wrapped, JSON.stringify({ box }), JSON.stringify({ t: "req", box })]);
  assert.equal(other.requests.size, 0);
  assert.equal(other.acks.size, 0);
});

const sampleRequest = (over = {}) => ({
  v: 1, t: "req", rid: RID, sid: V.sid, agent: "Claude", title: "t", where: "~/p",
  tool: "Edit", cat: "edit", show: "swift build", digest: V.digest, exp: 1796472000, ...over,
});

test("sortData: ct is the SHA-256 of the exact plaintext, and it is what the page signs", async () => {
  const pairing = dataPairing();
  const plain = JSON.stringify(sampleRequest());
  const box = await sealBox(derived.kEnc, PID, "req", plain, NONCE);
  const req = (await sortData(pairing, [box])).requests.get(RID);
  assert.equal(req.ct, await sha256Hex(plain));
  const sig = (await signReply(await signerFor(), { pid: PID, rid: RID, d: "allow", sid: req.sid, digest: req.digest, exp: req.exp, ct: req.ct })).sig;
  assert.equal(fromBase64url(sig).length, 64);
});

test("sortData: one rid with two different plaintexts is a conflict and neither is shown", async () => {
  const pairing = dataPairing();
  const real = await sealBox(derived.kEnc, PID, "req", JSON.stringify(sampleRequest({ show: "rm -rf build" })));
  const swapped = await sealBox(derived.kEnc, PID, "req", JSON.stringify(sampleRequest({ show: "swift build" })));
  for (const bodies of [[real, swapped], [swapped, real], [real, swapped, real]]) {
    const out = await sortData(pairing, bodies);
    assert.equal(out.requests.size, 0);
    assert.deepEqual([...out.conflicts], [RID]);
  }
});

test("sortData: the same plaintext sealed twice, and other rids, are not conflicts", async () => {
  const pairing = dataPairing();
  const plain = JSON.stringify(sampleRequest());
  const a = await sealBox(derived.kEnc, PID, "req", plain);
  const b = await sealBox(derived.kEnc, PID, "req", plain);
  const other = await sealBox(derived.kEnc, PID, "req", JSON.stringify(sampleRequest({ rid: "AAECAwQFBgcICQoLDA0ODx" })));
  assert.notEqual(a, b);
  const out = await sortData(pairing, [a, b, other]);
  assert.equal(out.conflicts.size, 0);
  assert.deepEqual([...out.requests.keys()].sort(), [RID, "AAECAwQFBgcICQoLDA0ODx"].sort());
});

test("sortData: a request with a changed field cannot be signed as the original", async () => {
  const pairing = dataPairing();
  const original = (await sortData(pairing, [await sealBox(derived.kEnc, PID, "req", JSON.stringify(sampleRequest()))]))
    .requests.get(RID);
  const edited = (await sortData(pairing, [await sealBox(derived.kEnc, PID, "req", JSON.stringify(sampleRequest({ show: "x" })))]))
    .requests.get(RID);
  assert.notEqual(original.ct, edited.ct);
  const keys = await generateSigningKey();
  const fields = (r) => ({ pid: PID, rid: r.rid, d: "allow", sid: r.sid, digest: r.digest, exp: r.exp, ct: r.ct });
  const reply = await signReply(keys.privateKey, fields(original));
  assert.equal(await verifyReply(keys.publicKey, fields(original), reply.sig), true);
  assert.equal(await verifyReply(keys.publicKey, fields(edited), reply.sig), false);
});

test("signReply: ct must be a SHA-256 hex digest", async () => {
  const keys = await generateSigningKey();
  for (const ct of [undefined, "", "abc", V.ct.toUpperCase(), V.ct + "0"]) {
    await assert.rejects(signReply(keys.privateKey, replyFields({ ct })), String(ct));
  }
});

test("sortData still reads a verified ack and drops forged and junk bodies", async () => {
  const pairing = { pid: PID, kEnc: derived.kEnc, kAck: derived.kAck };
  const ack = { v: 1, t: "ack", p: PID, rid: RID, r: "applied", mac: V.ackMac };
  const forged = { ...ack, r: "rejected" };
  const { requests, acks } = await sortData(pairing, [
    JSON.stringify(ack), JSON.stringify(forged), "{not json", "not a box!", "", V.box,
  ]);
  assert.equal(requests.size, 0);
  assert.deepEqual([...acks], [[RID, "applied"]]);
});

// ---------- encodings ----------

test("base32 and base64url round trip and reject junk", () => {
  assert.equal(toBase32(new Uint8Array(0)), "");
  assert.equal(toBase32(Uint8Array.of(0x66)), "my");
  assert.equal(toBase32(new TextEncoder().encode("foobar")), "mzxw6ytboi");
  const bytes = Uint8Array.from({ length: 33 }, (_, i) => 255 - i);
  assert.deepEqual(Array.from(fromBase64url(toBase64url(bytes))), Array.from(bytes));
  assert.throws(() => fromBase64url("a+b/"));
  assert.throws(() => fromBase64url("a"));
});

// ---------- the page ----------

let boots = 0;

// Stand-ins for the browser, so `boot` runs as the page runs it. The test can hold relay and store
// reads, and `idle` returns once the page has nothing left to do but wait for the test.
async function standInPage(t, { hash = "", hold = false, second = false, storage = fakeStorage() } = {}) {
  let busy = 0;
  for (const name of ["decrypt", "digest", "sign", "verify"]) {
    const real = globalThis.crypto.subtle[name].bind(globalThis.crypto.subtle);
    t.mock.method(globalThis.crypto.subtle, name, (...args) => {
      busy += 1;
      return real(...args).finally(() => { busy -= 1; });
    });
  }
  const keys = await generateSigningKey();
  const pairing = { ...dataPairing(), server: "https://relay.example", topics: derived.topics, privateKey: keys.privateKey };
  const exp = Math.floor(Date.now() / 1000) + 600;
  const seal = (rid, show = "swift build", to = pairing) => sealBox(to.kEnc, to.pid, "req", JSON.stringify(sampleRequest({ rid, title: rid, show, exp })));
  // "C" arrives with two different texts, so it is a conflict and has no row.
  const topic = await Promise.all([seal("A"), seal("B"), seal("C", "one"), seal("C", "two")]);
  // A second Mac shares nothing with the first, its relay included, so neither can stand in for the other.
  const other = second
    ? {
      ...(await deriveAll(S.map((b) => b + 32))), ...(await generateSigningKey()),
      server: "https://second.example", token: "second",
    }
    : null;
  const otherTopic = other ? [await seal("E", "swift test", other)] : [];

  const elements = new Map();
  const element = () => ({
    children: [],
    textContent: "",
    hidden: false,
    disabled: false,
    append(...added) { this.children.push(...added); },
    replaceChildren(...children) { this.children = children; },
    get ownerDocument() { return fakes.document; },
  });
  const $ = (id) => {
    if (!elements.has(id)) elements.set(id, element());
    return elements.get(id);
  };
  const listeners = {};
  const location = { pathname: "/", search: "", hash };
  const page = {
    $,
    location,
    keys,
    pairing,
    topic,
    other,
    otherTopic,
    holdRelay: hold,
    holdStore: false,
    storage,
    forgotten: [],
    reads: [],
    stores: [],
    posts: [],
    async idle() {
      do await settle();
      while (busy > 0);
    },
    async goTo(next) {
      location.hash = next;
      listeners.hashchange();
      await page.idle();
    },
    // The list's rows are its requests, in order: A, B, the second Mac's E if paired, then the note for
    // the conflict.
    async open(n) {
      $("pending").children[n].children[0].onclick();
      await page.idle();
    },
    async tick(ms) {
      t.mock.timers.tick(ms);
      await page.idle();
    },
    async answer(read) {
      read.answer();
      await page.idle();
    },
    // What the person sees of a request.
    request: () => [$("request").hidden, $("req-title").textContent, $("approve").disabled, $("deny").disabled],
  };
  const fakes = {
    document: { documentElement: { dataset: { app: "bellhop-remote" } }, getElementById: $, createElement: element },
    location,
    history: { replaceState: (state, title, url) => { location.hash = url.slice(location.pathname.length); } },
    indexedDB: {
      open() {
        const tx = {
          objectStore: () => ({
            getAll() {
              const done = () => tx.oncomplete();
              if (page.holdStore) page.stores.push(done);
              else queueMicrotask(done);
              return { result: [pairing, other].filter((p) => p && !page.forgotten.includes(p.pid)) };
            },
            delete(pid) {
              page.forgotten.push(pid);
              queueMicrotask(() => tx.oncomplete());
              return {};
            },
          }),
        };
        const request = { result: { transaction: () => tx, close() {} } };
        queueMicrotask(() => request.onsuccess());
        return request;
      },
    },
    localStorage: storage,
    confirm: () => true,
    top: globalThis.self,
    addEventListener: (type, listener) => { listeners[type] = listener; },
    requestAnimationFrame: (fn) => fn(),
    fetch: (url, init) => {
      if (init.method !== "GET") {
        const reply = pending();
        page.posts.push({ url, headers: init.headers, body: JSON.parse(init.body), ...reply });
        return reply.promise;
      }
      const read = pending();
      const cached = other && url.startsWith(`${other.server}/${other.topics.data}/`) ? otherTopic : topic;
      const lines = () => cached.map((message) => JSON.stringify({ event: "message", message })).join("\n");
      read.answer = () => read.resolve({ ok: true, text: async () => lines() });
      page.reads.push(read);
      if (!page.holdRelay) read.answer();
      return read.promise;
    },
  };
  const before = Object.keys(fakes).map((name) => [name, Object.getOwnPropertyDescriptor(globalThis, name)]);
  t.after(() => {
    for (const [name, descriptor] of before) {
      if (descriptor) Object.defineProperty(globalThis, name, descriptor);
      else delete globalThis[name];
    }
  });
  for (const [name, value] of Object.entries(fakes)) {
    Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  }
  t.mock.timers.enable({ apis: ["setTimeout"] });

  // A module of its own for each page, so each one boots.
  await import(`./relay.mjs?page=${++boots}`);
  await page.idle();
  return page;
}

const B_ON_SCREEN = [false, "B", true, false];
const EXPIRED = "That request has expired or was already answered.";
const CONFLICT = "Conflicting request. Answer it on your Mac.";

test("page: a reply reaches its own request's screen and nothing after Back", async (t) => {
  const page = await standInPage(t);
  const { $, pairing } = page;
  await page.open(0);
  $("deny").onclick();
  await page.idle();
  const first = page.posts[0];
  assert.deepEqual([first.body.rid, first.body.d], ["A", "deny"]);
  const a = (await sortData(pairing, page.topic)).requests.get("A");
  const signed = { pid: PID, rid: "A", d: "deny", sid: a.sid, digest: a.digest, exp: a.exp, ct: a.ct };
  assert.equal(await verifyReply(page.keys.publicKey, signed, first.body.sig), true);

  $("req-back").onclick();
  await page.idle();
  first.reject(new Error("offline"));
  await page.idle();
  assert.equal($("req-result").textContent, "Sending...");
  assert.equal($("deny").disabled, true);

  await page.open(1);
  $("deny").onclick();
  await page.idle();
  const mac = await ackMac(derived.kAck, PID, "B", "applied");
  page.topic.push(JSON.stringify({ v: 1, t: "ack", p: PID, rid: "B", r: "applied", mac }));
  page.posts[1].resolve({ ok: true });
  await page.idle();
  await page.tick(2000);
  assert.equal($("req-result").textContent, "Applied on your Mac");
});

test("page: a lookup nobody interrupted opens its request, or says why not", async (t) => {
  const page = await standInPage(t, { hash: "#r=A" });
  assert.deepEqual(page.request(), [false, "A", true, false]);

  // "B" has been answered and "D" has expired.
  const mac = await ackMac(derived.kAck, PID, "B", "applied");
  const old = sampleRequest({ rid: "D", title: "D", exp: Math.floor(Date.now() / 1000) - 1 });
  page.topic.push(
    JSON.stringify({ v: 1, t: "ack", p: PID, rid: "B", r: "applied", mac }),
    await sealBox(derived.kEnc, PID, "req", JSON.stringify(old)),
  );
  for (const [rid, status] of [["gone", EXPIRED], ["B", EXPIRED], ["D", EXPIRED], ["C", CONFLICT]]) {
    await page.goTo(`#r=${rid}`);
    assert.equal(page.$("list").hidden, false, rid);
    assert.deepEqual([page.$("request").hidden, page.$("req-title").textContent], [true, "A"], rid);
    assert.equal(page.$("list-status").textContent, status, rid);
  }
  await page.goTo("#r=gone");
  assert.equal(page.location.hash, "");
});

test("page: a short request approved after the wait is signed as allow", async (t) => {
  const page = await standInPage(t);
  const { $, pairing } = page;
  Object.assign($("req-show"), { clientHeight: 100, scrollHeight: 100 });
  await page.open(0);
  assert.equal($("approve").disabled, true);
  await page.tick(1500);
  assert.equal($("approve").disabled, false);
  $("approve").onclick();
  await page.idle();
  const { body } = page.posts[0];
  assert.deepEqual([body.rid, body.d], ["A", "allow"]);
  const a = (await sortData(pairing, page.topic)).requests.get("A");
  const signed = { pid: PID, rid: "A", d: "allow", sid: a.sid, digest: a.digest, exp: a.exp, ct: a.ct };
  assert.equal(await verifyReply(page.keys.publicKey, signed, body.sig), true);
});

test("page: an open request expires by the phone's clock", async (t) => {
  const page = await standInPage(t);
  const real = Date.now;
  let ahead = 0;
  t.mock.method(Date, "now", () => real() + ahead);
  await page.open(0);
  assert.deepEqual(page.request(), [false, "A", true, false]);
  ahead = 600_000;
  await page.tick(1000);
  assert.equal(page.$("req-countdown").textContent, "Expired");
  assert.deepEqual(page.request(), [false, "A", true, true]);
});

// The list is on screen, a lookup for `rid` is held at the relay, and B is opened from its rows.
async function openedDuringLookup(t, rid) {
  const page = await standInPage(t);
  page.holdRelay = true;
  await page.goTo(`#r=${rid}`);
  await page.open(1);
  page.lookup = page.reads.at(-1);
  return page;
}

test("page: a lookup that answers after B was opened leaves B on screen", async (t) => {
  const page = await openedDuringLookup(t, "A");
  await page.answer(page.lookup);
  assert.deepEqual(page.request(), B_ON_SCREEN);
  assert.equal(page.location.hash, "#r=A");
});

test("page: a lookup that finds nothing after B was opened leaves B and the address", async (t) => {
  const page = await openedDuringLookup(t, "gone");
  const reads = page.reads.length;
  await page.answer(page.lookup);
  assert.deepEqual(page.request(), B_ON_SCREEN);
  assert.equal(page.location.hash, "#r=gone");
  assert.equal(page.reads.length, reads);
});

test("page: a lookup that fails after B was opened leaves B and the address", async (t) => {
  const page = await openedDuringLookup(t, "A");
  const reads = page.reads.length;
  page.lookup.reject(new Error("offline"));
  await page.idle();
  assert.deepEqual(page.request(), B_ON_SCREEN);
  assert.equal(page.location.hash, "#r=A");
  assert.equal(page.reads.length, reads);
});

test("page: a start still reading the store after B was opened draws nothing", async (t) => {
  const page = await standInPage(t);
  page.holdStore = true;
  await page.goTo("");
  await page.open(1);
  const reads = page.reads.length;
  page.stores[0]();
  await page.idle();
  assert.deepEqual(page.request(), B_ON_SCREEN);
  assert.equal(page.reads.length, reads);
});

test("page: an overtaken lookup writes no status on the newer list", async (t) => {
  const page = await standInPage(t);
  page.holdRelay = true;
  for (const rid of ["gone", "C"]) {
    await page.goTo(`#r=${rid}`);
    await page.answer(page.reads.at(-1));
    const fallback = page.reads.at(-1);
    await page.goTo("");
    await page.answer(page.reads.at(-1));
    await page.answer(fallback);
    assert.equal(page.$("list-status").textContent, "", rid);
  }
});

test("page: two overlapping list loads leave one refresh timer", async (t) => {
  const page = await standInPage(t, { hold: true });
  page.$("list-refresh").onclick();
  await page.idle();
  await page.answer(page.reads[1]);
  await page.answer(page.reads[0]);
  for (const reads of [3, 4]) {
    await page.tick(15000);
    assert.equal(page.reads.length, reads);
    await page.answer(page.reads.at(-1));
  }
});

// The timer of the load that Refresh replaces would empty the list and then give up on filling it.
test("page: Refresh cancels the replaced load's timer", async (t) => {
  const page = await standInPage(t);
  await page.tick(14000);
  page.$("list-refresh").onclick();
  await page.idle();
  await page.tick(1000);
  assert.equal(page.$("pending").children.length, 3);
  assert.equal(page.$("list-status").textContent, "");
});

// A Mac accepts only a reply on its own topic, signed with the key it paired.
test("page: a second Mac's request is answered as that Mac, from its row or its link", async (t) => {
  const page = await standInPage(t, { second: true });
  const { $, other } = page;
  const e = (await sortData(other, page.otherTopic)).requests.get("E");
  const signed = { pid: other.pid, rid: "E", d: "deny", sid: e.sid, digest: e.digest, exp: e.exp, ct: e.ct };
  for (const [how, open] of [["row", () => page.open(2)], ["link", () => page.goTo("#r=E")]]) {
    await open();
    assert.deepEqual(page.request(), [false, "E", true, false], how);
    $("deny").onclick();
    await page.idle();
    const { url, headers, body } = page.posts.at(-1);
    assert.equal(url, `${other.server}/${other.topics.reply}`, how);
    assert.deepEqual(headers, { Authorization: "Bearer second" }, how);
    assert.equal(await verifyReply(other.publicKey, signed, body.sig), true, how);
  }
  assert.equal(page.posts.length, 2);
  const mac = await ackMac(other.kAck, other.pid, "E", "applied");
  page.otherTopic.push(JSON.stringify({ v: 1, t: "ack", p: other.pid, rid: "E", r: "applied", mac }));
  page.posts[1].resolve({ ok: true });
  await page.idle();
  await page.tick(2000);
  assert.equal($("req-result").textContent, "Applied on your Mac");
});

test("page: an answer is recorded under the Mac whose request it answers", async (t) => {
  const storage = fakeStorage();
  const page = await standInPage(t, { storage, second: true });
  assert.notEqual(page.other.pid, PID);
  await page.open(2);
  assert.deepEqual(page.request(), [false, "E", true, false]);
  page.$("deny").onclick();
  await page.idle();
  assert.deepEqual([...storage.entries.keys()], [`bellhop-answer:${page.other.pid}:E`]);
});

test("page: a failed answer is the only one offered, also after a reload and after its Mac is forgotten", async (t) => {
  const storage = fakeStorage();
  const key = `bellhop-answer:${PID}:A`;
  const elsewhere = "bellhop-answer:0000000000000000:A";
  storage.setItem(elsewhere, JSON.stringify({ d: "deny", exp: Math.floor(Date.now() / 1000) + 600 }));
  const short = (page) => Object.assign(page.$("req-show"), { clientHeight: 100, scrollHeight: 100 });
  // Another tab's store, made before anything is answered, so it has read no record.
  const there = requestPage({ storage });

  await t.test("the first load", async (t) => {
    const page = await standInPage(t, { storage });
    const { $ } = page;
    short(page);
    await page.open(0);
    await page.tick(1500);
    $("approve").onclick();
    await page.idle();
    page.posts[0].reject(new Error("offline"));
    await page.idle();
    assert.equal($("req-result").textContent, couldNotSend("Approve"));
    assert.deepEqual(disabled(page, "approve", "deny"), [false, true]);
    assert.deepEqual(Object.keys(JSON.parse(storage.getItem(key))), ["d", "exp"]);

    $("req-back").onclick();
    await page.idle();
    await page.open(0);
    assert.equal($("req-result").textContent, youTapped("Approve"));
    $("deny").onclick();
    await page.idle();
    assert.equal(page.posts.length, 1);
  });

  await t.test("a reload", async (t) => {
    const page = await standInPage(t, { storage, hash: "#r=A" });
    const { $ } = page;
    assert.equal($("req-result").textContent, youTapped("Approve"));
    assert.deepEqual(disabled(page, "approve", "deny"), [true, true]);
    $("deny").onclick();
    await page.idle();
    assert.equal(page.posts.length, 0);
    short(page);
    $("req-back").onclick();
    await page.idle();
    await page.open(0);
    await page.tick(1500);
    $("approve").onclick();
    await page.idle();
    assert.deepEqual(page.posts.map((p) => p.body.d), ["allow"]);

    $("req-back").onclick();
    await page.idle();
    $("forget-list").children[0].onclick();
    await page.idle();
    assert.deepEqual(page.forgotten, [PID]);
    assert.deepEqual([...storage.entries.keys()], [elsewhere, key]);
  });

  there.open("A");
  await there.ready();
  assert.equal(there.$("req-result").textContent, youTapped("Approve"));
  there.tap("deny");
  assert.equal(there.sends.length, 0);
});

test("page: with storage that refuses, the page still holds the answer across its own screens", async (t) => {
  const refuse = () => { throw new Error("denied"); };
  const storage = { get length() { return refuse(); }, key: refuse, getItem: refuse, setItem: refuse, removeItem: refuse };
  const page = await standInPage(t, { storage });
  const { $ } = page;
  await page.open(0);
  $("deny").onclick();
  await page.idle();
  page.posts[0].reject(new Error("offline"));
  await page.idle();
  $("req-back").onclick();
  await page.idle();
  await page.open(0);
  assert.equal($("req-result").textContent, youTapped("Deny"));
  assert.equal($("approve").disabled, true);
});
