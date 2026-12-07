// Run with: node --test docs/remote/
// Vectors are section 6.1 of docs/plans/bellhop-phone-relay.md, shared with the Swift suite.
// Test input only: S is the bytes 00 01 02 ... 1f. Nothing here touches the network.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  ackMac,
  deriveAll,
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
  showNtfySteps,
  showSetup,
  showPairView,
  alertSetupRows,
  ntfyPlatform,
  categoryLabel,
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

// ---------- 6.1 vectors ----------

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

const IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";
const IPAD = "Mozilla/5.0 (iPad; CPU OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
const ANDROID = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36";
const DESKTOP = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15";
const PREFIXED = "https://relay.example:8443/services/ntfy%2Bbellhop";

test("ntfyPlatform: iPhone, iPad, Android, a desktop browser and an empty string", () => {
  const table = [
    [IPHONE, "iphone"],
    [IPAD, "iphone"],
    [ANDROID, "android"],
    [DESKTOP, "both"],
    ["", "both"],
    [undefined, "both"],
  ];
  for (const [ua, want] of table) assert.equal(ntfyPlatform(ua, "https://ntfy.sh"), want, String(ua));
});

test("ntfyPlatform: a server with a path always gets both lists", () => {
  for (const ua of [IPHONE, ANDROID, DESKTOP, ""]) assert.equal(ntfyPlatform(ua, PREFIXED), "both", ua);
  assert.equal(ntfyPlatform(ANDROID, "not a url"), "both");
  // A custom host without a path still gets its own platform.
  assert.equal(ntfyPlatform(ANDROID, "https://relay.example:8443"), "android");
  assert.equal(ntfyPlatform(IPHONE, "https://relay.example:8443"), "iphone");
});

test("ntfy setup, iPhone: App Store link, topic, no ntfy:// link and no server step", () => {
  const { get, html } = ntfyStepsView();
  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, undefined, IPHONE);
  assert.equal(get("steps-iphone").hidden, false);
  assert.equal(get("steps-android").hidden, true);
  assert.equal(get("head-iphone").hidden, true);
  assert.equal(get("head-android").hidden, true);
  assert.equal(get("ios-server").hidden, true);
  assert.equal(get("topic-field").value, V.alert);
  assert.equal(get("copy-topic").textContent, "Copy Topic");
  assert.match(html, /href="https:\/\/apps\.apple\.com\/us\/app\/ntfy\/id1625396347"/);
  assert.match(html, /Open the App Store/);
});

test("ntfy setup, Android: the ntfy:// link, with or without a port, and the Google Play link", () => {
  const { get, html } = ntfyStepsView();
  assert.equal(get("ntfy-shortcut").hidden, true);
  assert.match(html, /href="https:\/\/play\.google\.com\/store\/apps\/details\?id=io\.heckel\.ntfy"/);
  assert.match(html, /Subscribe in ntfy/);

  for (const host of ["ntfy.sh", "relay.example:8443"]) {
    const server = `https://${host}`;
    const route = parseFragment(`#v=1&s=${secretParam}&u=${encodeURIComponent(server + "/")}`);
    showNtfySteps({ ...route, topics: derived.topics }, get, undefined, ANDROID);
    assert.equal(get("steps-android").hidden, false);
    assert.equal(get("steps-iphone").hidden, true);
    assert.equal(get("ntfy-shortcut").hidden, false);
    assert.equal(get("android-manual").hidden, true);
    assert.equal(get("ntfy-subscribe").href, `ntfy://${host}/${V.alert}`);
    assert.equal(get("topic-field").value, V.alert);
  }
});

test("ntfy setup, other browsers: both lists under headings", () => {
  for (const ua of [DESKTOP, ""]) {
    const { get } = ntfyStepsView();
    showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, undefined, ua);
    assert.equal(get("steps-iphone").hidden, false);
    assert.equal(get("steps-android").hidden, false);
    assert.equal(get("head-iphone").hidden, false);
    assert.equal(get("head-android").hidden, false);
    assert.equal(get("ntfy-shortcut").hidden, false);
  }
});

test("ntfy setup: a server with a path shows both lists, no ntfy:// link and the manual steps", async () => {
  const { get } = ntfyStepsView();
  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, undefined, ANDROID);
  assert.equal(get("ntfy-shortcut").hidden, false);

  const route = parseFragment(`#v=1&s=${secretParam}&u=${encodeURIComponent(PREFIXED + "/")}&t=fixture`);
  const copied = [];
  showNtfySteps({ ...route, topics: derived.topics }, get, async (value) => copied.push(value), ANDROID);

  assert.equal(get("steps-iphone").hidden, false);
  assert.equal(get("steps-android").hidden, false);
  assert.equal(get("ntfy-shortcut").hidden, true);
  assert.equal(get("android-manual").hidden, false);
  assert.equal(get("ntfy-subscribe").href, undefined);
  assert.equal(get("ios-server").hidden, false);
  assert.equal(get("server-field").value, PREFIXED);
  assert.equal(get("topic-field").value, V.alert);
  for (const name of ["server", "topic"]) {
    assert.match(get(`${name}-field`).markup, /\breadonly\b/);
    await get(`copy-${name}`).onclick();
    assert.equal(get(`copy-${name}`).textContent, "Copied");
  }
  assert.deepEqual(copied, [PREFIXED, V.alert]);
});

test("ntfy setup: a non-default server adds the server step to the iPhone list; the default does not", async () => {
  const { get } = ntfyStepsView();
  const copied = [];
  showNtfySteps({ server: "https://relay.example:8443", topics: derived.topics }, get, async (v) => copied.push(v), IPHONE);
  assert.equal(get("ios-server").hidden, false);
  assert.equal(get("server-field").value, "https://relay.example:8443");
  assert.equal(get("copy-server").textContent, "Copy Server");
  await get("copy-server").onclick();
  assert.equal(get("copy-server").textContent, "Copied");

  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, undefined, IPHONE);
  assert.equal(get("ios-server").hidden, true);
});

test("ntfy setup: selects the server and topic if the clipboard is unavailable", async () => {
  const { get } = ntfyStepsView();
  showNtfySteps({ server: "https://ntfy.sh", topics: derived.topics }, get, async () => {
    throw new Error("Clipboard unavailable");
  }, IPHONE);
  for (const name of ["server", "topic"]) {
    await get(`copy-${name}`).onclick();
    assert.equal(get(`${name}-field`).selected, true);
    assert.equal(get(`copy-${name}`).textContent, "Select and Copy");
  }
});

test("setup page: the saved card and step count appear after pairing, not in Alert setup", () => {
  const { get } = ntfyStepsView();
  const record = { server: "https://ntfy.sh", topics: derived.topics };
  showSetup(record, get, { afterPairing: true, userAgent: IPHONE });
  for (const id of ["setup-saved", "setup-step", "setup-later"]) assert.equal(get(id).hidden, false, id);
  assert.equal(get("topic-field").value, V.alert);

  showSetup(record, get, { afterPairing: false, userAgent: IPHONE });
  for (const id of ["setup-saved", "setup-step", "setup-later"]) assert.equal(get(id).hidden, true, id);
  assert.equal(get("topic-field").value, V.alert);
});

test("Alert setup: one row per stored pairing, and nothing from an empty store", () => {
  assert.deepEqual(alertSetupRows([]), []);
  assert.deepEqual(alertSetupRows([{ pid: PID }]), [{ pid: PID, label: "Alert setup" }]);
  const two = alertSetupRows([{ pid: PID }, { pid: "ab12cd34ef567890" }]);
  assert.deepEqual(two.map((r) => r.label), ["Alert setup (2f25)", "Alert setup (ab12)"]);
  assert.deepEqual(two.map((r) => r.pid), [PID, "ab12cd34ef567890"]);
});

test("pairing view: digits and the sentence about them appear only with the number", () => {
  const { get, html } = ntfyStepsView();
  showPairView("connecting", get);
  assert.equal(get("pair-title").textContent, "Pairing with your Mac");
  assert.equal(get("pair-spinner").hidden, false);
  assert.equal(get("pair-lead").hidden, false);
  assert.equal(get("sas-code").hidden, true);
  assert.equal(get("pair-explain").hidden, true);
  assert.equal(get("pair-confirm").hidden, true);
  assert.equal(get("pair-step").hidden, true);
  assert.match(html, /Keep Bellhop open on your Mac\./);

  showPairView("number", get);
  get("sas-code").textContent = "241 803";
  assert.equal(get("pair-step").textContent, "Step 1 of 2");
  assert.equal(get("pair-title").textContent, "Check this number");
  assert.equal(get("sas-code").hidden, false);
  assert.equal(get("pair-explain").hidden, false);
  assert.equal(get("pair-confirm").hidden, false);
  assert.equal(get("pair-spinner").hidden, true);
  assert.match(html, /Tap They Match only if every digit is the same\. Nothing is saved until you do\./);
  assert.match(html, />They Match</);
  assert.match(html, />They Differ</);

  // Any stop wipes the number from the page.
  showPairView("stopped", get);
  assert.equal(get("sas-code").textContent, "");
  assert.equal(get("sas-code").hidden, true);
  assert.equal(get("pair-confirm").hidden, true);

  assert.throws(() => showPairView("nonsense", get));
});

test("page copy: the not-paired text names the browser and the saved card names the Mac's button", () => {
  const { html } = ntfyStepsView();
  assert.match(html, /This browser isn’t paired/);
  assert.match(html, /If you paired in another browser on this phone, open this page there\. Otherwise pair again from Bellhop on your Mac\./);
  assert.doesNotMatch(html, /This phone isn't paired/);
  assert.match(html, /<strong>Saved on this phone\.<\/strong> Now click <strong>Confirm<\/strong> on your Mac\./);
  assert.match(html, /Step 2 of 2/);
});

test("page markup: the CSP is unchanged and nothing in the page is inline or third-party", () => {
  const { html } = ntfyStepsView();
  assert.ok(html.includes(
    `content="default-src 'none'; script-src 'self'; style-src 'self'; connect-src https:; base-uri 'none'; form-action 'none'"`,
  ));
  assert.doesNotMatch(html, /<script(?![^>]*\bsrc=)/);
  assert.doesNotMatch(html, /\sstyle=|\son[a-z]+=/);
  const hrefs = [...html.matchAll(/\bhref="([^"]+)"/g)].map((m) => m[1]).filter((h) => h !== "relay.css");
  assert.deepEqual(hrefs, [
    "https://apps.apple.com/us/app/ntfy/id1625396347",
    "https://play.google.com/store/apps/details?id=io.heckel.ntfy",
  ]);
});

// ---------- request details ----------

test("categoryLabel: the practice request is labelled; an unknown category is still refused", () => {
  assert.equal(categoryLabel("test"), "Practice. Nothing runs on your Mac.");
  assert.equal(categoryLabel("edit"), "Edits a file in the project");
  assert.equal(categoryLabel("shell"), "Unrecognised request");
  assert.equal(categoryLabel(undefined), "Unrecognised request");
});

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
  assert.equal(parseRequest(JSON.stringify({ ...req, cat: "test" })).cat, "test");
  assert.throws(() => parseRequest("null"));
  assert.throws(() => parseRequest("not json"));
});

// ---------- data topic wire format (3.4) ----------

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
