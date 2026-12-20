import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";
import * as relay from "../relay.mjs";
import * as companion from "./companion.mjs";
import { parsePush, validRid } from "./push.mjs";
import { applyTheme, bindAppearance, classic, validTheme } from "./theme.mjs";

const { deriveAll, fromBase64url, importPublicKey, openBox, sealBox, sha256Hex, sortData } = relay;
const { matchesControl, pairingLink, pushKey, requestsFor, validChallenge } = companion;
const here = (file) => new URL(file, import.meta.url);
const scope = new URL("https://example.test/bellhop/remote/app/");
const fixture = JSON.parse(await readFile(here("interop.json"), "utf8"));
const pairing = { ...await deriveAll(fromBase64url(fixture.deriveInput)), server: "https://relay.example.test" };
const appSource = (await readFile(here("app.mjs"), "utf8")).replace(/^import [\s\S]*?from "[^"]+";\s*/gm, "");

test("only the app scope accepts scanner pairing input", () => {
  const suffix = "#v=1&s=" + fixture.deriveInput;
  assert.equal(pairingLink(scope.href + suffix, scope).kind, "pair");
  for (const link of [
    new URL("../", scope).href + suffix, "https://elsewhere.test/bellhop/remote/app/" + suffix,
    scope.href + "?other=1" + suffix, scope.href + "#r=example", scope.href,
  ]) {
    assert.throws(() => pairingLink(link, scope), /invalid pairing link/);
  }
});

test("synthetic Swift interop fixture verifies the signed control and authenticated response", async () => {
  const { envelope, paired, pairedBox } = fixture;
  assert.equal(pairing.pid, fixture.pid);
  const key = await importPublicKey(fromBase64url(fixture.publicKey));
  const signed = (box) => new TextEncoder().encode(["bellhop-companion-v1", envelope.p, box].join(String.fromCharCode(10)));
  const signature = fromBase64url(envelope.sig);
  assert.equal(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, signature, signed(envelope.box)), true);
  assert.equal(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, signature, signed(pairedBox)), false);
  assert.deepEqual(JSON.parse(await openBox(pairing.kEnc, pairing.pid, "companion", envelope.box)), fixture.confirm);
  assert.deepEqual(JSON.parse(await openBox(pairing.kEnc, pairing.pid, "companion", pairedBox)), paired);
  await assert.rejects(openBox(pairing.kEnc, pairing.pid, "practice", pairedBox));
  assert.ok(matchesControl(paired, "paired", "nonce", fixture.confirm.nonce));
  assert.ok(validChallenge(paired.challenge));
  assert.equal(pushKey(paired.key).length, 65);
  assert.equal(matchesControl(paired, "paired", "nonce", paired.challenge), false);
  assert.equal(matchesControl({ ...paired, extra: 1 }, "paired", "nonce", paired.nonce), false);
  assert.equal(validChallenge(paired.challenge + "="), false);
  assert.throws(() => pushKey(paired.nonce));
});

test("practice is separate and requests reject unsupported categories and invalid practice digests", async () => {
  const base = { v: 1, t: "practice", sid: "practice", agent: "Bellhop", title: "Practice", where: "",
    tool: "Practice", show: "Read this", digest: await sha256Hex("Read this"), rid: "practice-id", cat: "read", exp: 42 };
  const box = (request) => sealBox(pairing.kEnc, pairing.pid, request.t, JSON.stringify(request));
  const bodies = await Promise.all([
    box(base), box({ ...base, rid: "bad-digest", digest: "broken" }),
    box({ ...base, t: "req", rid: "network", cat: "net" }),
    box({ ...base, rid: "wrong-session", sid: "real" }),
  ]);
  assert.equal((await sortData(pairing, bodies)).requests.has(base.rid), false);
  const original = globalThis.fetch;
  globalThis.fetch = async () => new Response(bodies.map((message) => JSON.stringify({ event: "message", message })).join(String.fromCharCode(10)));
  try {
    assert.deepEqual([...((await requestsFor(pairing)).requests.keys())], [base.rid]);
  } finally {
    globalThis.fetch = original;
  }
});

test("appearance supports every preset and falls back to Classic for unsupported values", () => {
  let accepted = 0;
  for (const palette of ["glacier", "iris", "ember", "jade", "pearl", "dune"]) {
    for (const finish of ["silk", "mist", "rim"]) {
      assert.ok(validTheme({ ...classic, palette, finish, light: 100 }));
      accepted++;
    }
  }
  assert.equal(accepted, 18);
  assert.ok(validTheme({ ...classic, palette: "focus" }));
  const values = new Map();
  const root = { dataset: {}, style: { setProperty: (name, value) => values.set(name, value) } };
  applyTheme(root, { ...classic, palette: "glacier", light: 10 });
  assert.equal(root.dataset.palette, "glacier");
  assert.equal(values.get("--strength"), "3.2%");
  for (const bad of [{ palette: "unknown" }, { finish: "unknown" }, { light: 12 }, { v: 2 }]) {
    const value = { ...classic, ...bad };
    assert.equal(validTheme(value), false);
    applyTheme(root, value);
    assert.equal(root.dataset.palette, "classic");
  }
});

test("Dune follows Pearl and can be chosen locally or matched from a Mac", async (t) => {
  const html = await readFile(here("index.html"), "utf8");
  assert.match(html, /<option value="pearl">Pearl<\/option>\s*<option value="dune">Dune<\/option>\s*<\/select>/);

  const saved = new Map();
  const originalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", { configurable: true, value: {
    getItem: (key) => saved.get(key) ?? null,
    setItem: (key, value) => saved.set(key, value),
  } });
  t.after(() => {
    if (originalStorage) Object.defineProperty(globalThis, "localStorage", originalStorage);
    else delete globalThis.localStorage;
  });

  const controls = { palette: {}, finish: {}, intensity: {}, "follow-mac": {} };
  const { palette, finish, intensity, "follow-mac": follow } = controls;
  const styles = new Map();
  const root = { dataset: {}, style: { setProperty: (key, value) => styles.set(key, value) } };
  const doc = { getElementById: (id) => controls[id], documentElement: root };
  const appearance = bindAppearance(doc, () => {});
  assert.equal(palette.value, "classic");
  palette.value = "dune";
  palette.oninput();
  assert.equal(palette.value, "dune");
  assert.equal(root.dataset.finish, "silk");
  assert.equal(finish.disabled, false);
  assert.equal(intensity.disabled, false);
  assert.deepEqual(["--base", "--light", "--shadow"].map((key) => styles.get(key)),
    ["#d0a878", "#ffe3bc", "#725a50"]);

  follow.checked = true;
  follow.onchange();
  assert.equal(root.dataset.palette, "classic");
  assert.equal(palette.disabled, true);
  appearance.setRemote({ ...classic, palette: "dune", finish: "rim", light: 80 });
  assert.equal(palette.value, "dune");
  assert.equal(root.dataset.palette, "dune");
  assert.equal(root.dataset.finish, "rim");
  assert.equal(intensity.value, 80);
  appearance.setRemote({ ...classic, palette: "dune", light: 82 });
  assert.equal(root.dataset.palette, "classic");
  assert.equal(root.dataset.finish, "");

  follow.checked = false;
  follow.onchange();
  bindAppearance(doc, () => {});
  assert.equal(root.dataset.palette, "dune");
  assert.equal(root.dataset.finish, "silk");
  assert.equal(intensity.value, classic.light);
});

test("push accepts generic categories and an exact opaque route only", () => {
  const rid = fixture.confirm.nonce;
  assert.equal(validRid(rid), true);
  assert.deepEqual(parsePush({ v: 1, kind: "practice", rid }), { title: "Bellhop practice alert", rid });
  assert.equal(parsePush({ v: 1, kind: "codex" }).title, "Codex needs you");
  assert.equal(parsePush({ v: 1, kind: "shell", rid }), null);
  assert.equal(parsePush({ v: 1, kind: "claude", rid: "../remote/" }), null);
  assert.equal(parsePush({ v: 1, kind: "claude", body: "private" }), null);
});

test("worker caches static assets only and shows a generic notification for malformed push", async () => {
  const listeners = new Map();
  const cached = [];
  const deletedCaches = [];
  const previousCache = `bellhop-companion:${scope.pathname}:v3`;
  const notifications = [];
  const opened = [];
  const source = (await readFile(here("worker.mjs"), "utf8")).replace(/^import .*;\s*/, "");
  vm.runInNewContext(source, {
    URL, Request, validRid, parsePush,
    caches: {
      open: async (name) => {
        assert.notEqual(name, previousCache);
        return {
          addAll: (assets) => {
            for (const request of assets) {
              assert.equal(request.cache, "reload");
              cached.push(request.url);
            }
          },
          match: async (url) => url,
        };
      },
      keys: async () => [previousCache, "other-app-cache"],
      delete: async (name) => deletedCaches.push(name),
    },
    self: {
      registration: { scope: scope.href, showNotification: (title, options) => notifications.push([title, options]) },
      clients: { openWindow: (url) => opened.push(url) },
      addEventListener: (event, listener) => listeners.set(event, listener),
    },
  });
  function event(name, value = {}) {
    let result;
    listeners.get(name)({ ...value, waitUntil: (response) => { result = response; }, respondWith: (response) => { result = response; } });
    return result;
  }
  await event("install");
  assert.ok(cached.includes(new URL("app.mjs", scope).href));
  assert.ok(cached.includes(new URL("theme.mjs", scope).href));
  assert.ok(cached.every((url) => new URL(url).origin === scope.origin && !url.includes("?")));
  await event("activate");
  assert.deepEqual(deletedCaches, [previousCache]);
  assert.equal(event("fetch", { request: { method: "GET", mode: "cors", url: pairing.server + "/topic/json" } }), undefined);
  assert.equal(event("fetch", { request: { method: "GET", mode: "cors", url: scope.href + "app.mjs?query" } }), undefined);
  assert.equal(await event("fetch", { request: { method: "GET", mode: "navigate", url: scope.href + "?query" } }), scope.href);
  await event("push", { data: { json() { throw new Error("malformed"); } } });
  assert.equal(notifications[0][0], "Bellhop needs you");
  assert.equal(notifications[0][1].actions, undefined);
  await event("notificationclick", { notification: { close() {}, data: { rid: fixture.confirm.nonce } } });
  await event("notificationclick", { notification: { close() {}, data: { rid: "../wrong/" } } });
  assert.deepEqual(opened, [scope.href + "#r=" + fixture.confirm.nonce, scope.href]);
});

test("client entrypoint separates Safari install, Home Screen pairing, and stale exact request", async () => {
  let polls = 0;
  const dependencies = { requestsFor: async () => {
    polls++;
    return requestState([edit("unrelated", "Unrelated")]);
  } };
  const pairingHash = "#v=1&s=" + fixture.deriveInput;
  const safari = await openApp({ installed: false, hash: pairingHash, dependencies });
  assert.equal(safari.node("install").hidden, false);
  assert.equal(safari.node("unpaired").hidden, true);
  assert.equal(safari.location.hash, "");
  assert.equal(polls, 0);

  const app = await openApp({ hash: pairingHash, dependencies });
  assert.equal(app.node("unpaired").hidden, false);
  assert.equal(app.node("pairing").hidden, true);
  assert.equal(typeof app.node("pair-link-submit").onclick, "function");
  assert.equal(app.location.hash, "");
  assert.equal(polls, 0);

  const stale = await openApp({ hash: "#r=" + fixture.confirm.nonce, mac: pairing, dependencies });
  assert.equal(stale.node("unavailable").hidden, false);
  assert.equal(stale.node("inbox").hidden, true);
  assert.equal(stale.node("request").hidden, true);
  assert.match(stale.node("unavailable-status").textContent, /expired, answered, or unavailable/);
  assert.equal(polls, 1);
});

const epoch = Math.floor(Date.now() / 1000) * 1000;

class FakeNode {
  children = [];
  clientHeight = 100;
  scrollHeight = 100;
  scrollTop = 0;
  #text = "";
  get textContent() { return this.#text; }
  set textContent(value) { this.#text = value; this.onText?.(value); }
  get childNodes() { return this.children; }
  append(child) { this.children.push(child); }
  replaceChildren() { this.children = []; }
}

async function openApp({ hash = "", mac, installed = true, browser = {}, dependencies = {} } = {}) {
  const nodes = new Map();
  const events = new Map();
  const sent = new Map();
  const location = new URL(scope.href + hash);
  let time = epoch;
  const node = (id) => {
    if (!nodes.has(id)) nodes.set(id, new FakeNode());
    return nodes.get(id);
  };
  const addEventListener = (name, callback) => events.set(name, callback);
  const document = { getElementById: node, createElement: () => new FakeNode(), addEventListener, hidden: false };
  await vm.runInNewContext(appSource, {
    ...relay, ...companion,
    URL, document, history: { replaceState: (_state, _title, path) => { location.href = new URL(path, scope); } },
    window: {}, navigator: {}, location, indexedDB: {}, crypto, isSecureContext: true, AbortController,
    Date: class extends Date { static now() { return time; } },
    setTimeout: (callback, delay) => { if (delay === 1800) queueMicrotask(callback); },
    clearTimeout() {}, clearInterval() {}, setInterval() {}, addEventListener, isFramed: () => false,
    matchMedia: () => ({ matches: installed }),
    bindCamera: () => () => {}, bindAppearance: () => ({ following: () => false }),
    savedMac: async () => mac, saveMac: async (record) => { mac = record; },
    wasSent: async (pid, rid) => sent.get(pid + "/" + rid),
    reserveSend: async (pid, rid, exp) => {
      const key = pid + "/" + rid;
      if (sent.has(key)) throw new Error("reply already reserved");
      sent.set(key, exp);
    },
    ...browser, ...dependencies,
  });
  return {
    node, location, sent, document,
    dispatch: (name) => events.get(name)?.(),
    advance: (ms) => { time += ms; },
  };
}

const requestState = (requests = [], acks = []) => ({
  requests: new Map(requests.map((req) => [req.rid, req])),
  acks: new Map(acks),
});
const edit = (rid, show, tool = "Edit", cat = "edit") => ({
  rid, show, tool, cat, t: "req", title: rid, ct: "a".repeat(64), exp: epoch / 1000 + 60,
});

test("review marks clear Mac edit boundaries and preserves all text in ambiguous or ordinary content", async () => {
  const samples = [
    [edit("single", "Edit /project/note\n--- replace (every occurrence)\n-old\n\n--- with\n+new\n"),
      [["Edit /project/note", ""], ["--- replace (every occurrence)", ""], ["− -old", "removal"], ["− ", "removal"],
        ["--- with", ""], ["+ +new", "addition"], ["+ ", "addition"]]],
    [edit("multi", "MultiEdit /project/note\n--- replace\nold\n--- with\nnew", "MultiEdit"),
      [["MultiEdit /project/note", ""], ["--- replace", ""], ["− old", "removal"],
        ["--- with", ""], ["+ new", "addition"]]],
    [edit("patch", "apply_patch /project/note\n*** Begin Patch\n*** Update File: /project/note\n-old\n+new\n*** End Patch", "apply_patch"),
      [["apply_patch /project/note", ""], ["*** Begin Patch", ""], ["*** Update File: /project/note", ""],
        ["-old", "removal"], ["+new", "addition"], ["*** End Patch", ""]]],
    [edit("ambiguous", "MultiEdit /project/note\n--- replace\nold\n--- with\nnew\n--- replace\n-old\n--- with\n+new", "MultiEdit")],
    [edit("literal", "Edit /project/note\n--- replace\n--- with\nold\n--- with\nnew")],
    [edit("incomplete", "Edit /project/note\n--- replace\nold\n--- with")],
    [edit("write", "Write /project/note\n-old\n+new", "Write")],
  ];
  for (const [req, expected] of samples) {
    const app = await openApp({ hash: "#r=" + req.rid, mac: pairing, dependencies: {
      requestsFor: async () => requestState([req]),
    } });
    assert.equal(app.node("request").hidden, false, req.rid);
    const block = app.node("change");
    assert.deepEqual(block.children.filter((line) => typeof line !== "string")
      .map((span) => [span.textContent, span.className ?? ""]),
    expected ?? req.show.split("\n").map((line) => [line, ""]), req.rid);
    if (!expected) {
      assert.equal(block.children.map((line) => typeof line === "string" ? line : line.textContent).join(""), req.show);
    }
  }
});

test("cards and inbox buttons allow long request labels to wrap", async () => {
  const css = await readFile(here("app.css"), "utf8");
  const card = css.match(/^\.card\s*\{([^}]+)\}/m)?.[1];
  const button = css.match(/^\.requests button\s*\{([^}]+)\}/m)?.[1];
  assert.match(card, /min-width:\s*0;/);
  assert.match(card, /overflow-wrap:\s*anywhere;/);
  assert.match(button, /overflow-wrap:\s*anywhere;/);
});

test("fragment navigation synchronously retires old actions and resumes only the exact target", async () => {
  const first = edit("first", "old request");
  const second = edit("second", "new request");
  const state = requestState([first, second, { ...edit("stale", "closed"), exp: epoch / 1000 }]);
  const signatures = [];
  const app = await openApp({ hash: "#r=first", mac: pairing, dependencies: {
    requestsFor: async () => state,
    signReply: async (_key, fields) => { signatures.push(fields); },
    publish: async () => assert.fail("unexpected publish"),
  } });
  const oldAnswer = app.node("allow").onclick;
  app.advance(1500);
  app.location.hash = "#r=second";
  const clicked = oldAnswer();
  assert.equal(app.node("request").hidden, true);
  await clicked;
  await new Promise(setImmediate);
  assert.equal(app.node("title").textContent, "second");
  assert.equal(app.node("allow").disabled, true);
  assert.equal(app.node("request").hidden, false);

  app.location.hash = "#r=stale";
  app.dispatch("hashchange");
  assert.equal(app.node("request").hidden, true);
  await new Promise(setImmediate);
  assert.match(app.node("unavailable-status").textContent, /expired, answered, or unavailable/);

  app.location.hash = "#r=first";
  app.dispatch("hashchange");
  await new Promise(setImmediate);
  const oldDeny = app.node("deny").onclick;
  app.location.hash = "#r=unknown";
  app.dispatch("visibilitychange");
  assert.equal(app.node("request").hidden, true);
  await oldDeny();
  await new Promise(setImmediate);
  assert.match(app.node("unavailable-status").textContent, /expired, answered, or unavailable/);
  assert.equal(app.node("inbox").hidden, true);
  assert.deepEqual(signatures, []);
  assert.equal(app.sent.size, 0);
});

test("navigation during a send reservation blocks signing even before hashchange", async () => {
  let release;
  let reserved;
  const reservation = new Promise((resolve) => { release = resolve; });
  const started = new Promise((resolve) => { reserved = resolve; });
  const calls = { sign: 0, publish: 0 };
  const app = await openApp({ hash: "#r=first", mac: pairing, dependencies: {
    requestsFor: async () => requestState([edit("first", "first")]),
    reserveSend: async () => { reserved(); await reservation; },
    signReply: async () => { calls.sign++; },
    publish: async () => { calls.publish++; },
  } });
  const answer = app.node("deny").onclick();
  await started;
  app.location.hash = "#r=unknown";
  release();
  await answer;
  assert.equal(app.node("request").hidden, true);
  assert.deepEqual(calls, { sign: 0, publish: 0 });
});

async function fakeMac(t, { invalidReveal = false, noReply = false } = {}) {
  const { kEnc, kAck, pid, server, topics } = pairing;
  const nMac = new Uint8Array(32).fill(19);
  const data = [await relay.sealCommit(kEnc, pid, await relay.pairingCommitment(nMac))];
  const posts = [];
  const practiceText = "Read a sample note to test the Bellhop connection.";
  const practice = {
    v: 1, t: "practice", rid: fixture.confirm.nonce, sid: "practice", agent: "Bellhop", title: "Practice",
    where: "", tool: "Practice", cat: "read", show: practiceText, digest: await sha256Hex(practiceText),
    exp: epoch / 1000 + 60,
  };
  const practicePlain = JSON.stringify(practice);
  const envelope = async (fields) => sealBox(kEnc, pid, "companion", JSON.stringify({ v: 1, ...fields }));
  const ack = async () => ({
    v: 1, t: "ack", p: pid, rid: practice.rid, r: "applied",
    mac: await relay.ackMac(kAck, pid, practice.rid, "applied"),
  });
  let code;
  let phoneKey;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (init.method === "GET") {
      assert.ok(url.startsWith(server + "/" + topics.data + "/json?poll=1&since="));
      return new Response(data.map((message) => JSON.stringify({ event: "message", message })).join("\n"));
    }
    assert.equal(init.method, "POST");
    assert.equal(url, server + "/" + topics.reply);
    const message = JSON.parse(init.body);
    assert.equal(message.v, 1);
    assert.equal(message.p, pid);
    if (message.t === "hello") {
      const hello = JSON.parse(await openBox(kEnc, pid, "hello", message.box));
      const publicRaw = fromBase64url(hello.pub);
      phoneKey = await importPublicKey(publicRaw);
      code = await relay.pairingCode(nMac, fromBase64url(hello.n), publicRaw);
      const reveal = invalidReveal ? new Uint8Array(32).fill(20) : nMac;
      if (!noReply) data.push(await relay.sealReveal(kEnc, pid, reveal));
      posts.push("hello");
    } else if (message.t === "companion") {
      const signed = new TextEncoder().encode(["bellhop-companion-v1", pid, message.box].join("\n"));
      assert.equal(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" },
        phoneKey, fromBase64url(message.sig), signed), true);
      const fields = JSON.parse(await openBox(kEnc, pid, "companion", message.box));
      assert.equal(fields.v, 1);
      if (fields.t === "confirm") {
        assert.ok(validChallenge(fields.nonce));
        data.push(await envelope({ ...fixture.paired, nonce: fields.nonce }));
      } else {
        assert.equal(fields.t, "subscribe");
        assert.equal(fields.challenge, fixture.paired.challenge);
        assert.equal(fields.endpoint, "https://push.example.test/subscription");
        data.push(await envelope({ t: "subscribed", challenge: fields.challenge }));
        data.push(await sealBox(kEnc, pid, "practice", practicePlain));
      }
      posts.push(fields.t);
    } else {
      assert.equal(message.t, "reply");
      assert.equal(message.rid, practice.rid);
      assert.equal(message.d, "allow");
      const fields = { ...practice, pid, d: message.d, ct: await sha256Hex(practicePlain) };
      assert.equal(await relay.verifyReply(phoneKey, fields, message.sig), true);
      data.push(JSON.stringify({ ...await ack(), mac: "invalid" }));
      posts.push(message.d);
    }
    return new Response();
  });
  return {
    code: () => code, posts, practice,
    publishReceipt: async () => data.push(JSON.stringify(await ack())),
    link: scope.href + "#v=1&s=" + fixture.deriveInput + "&u=" + encodeURIComponent(server),
  };
}

test("a real hello and reveal produce the comparison, signed enrollment and a verified practice receipt", async (t) => {
  const fake = await fakeMac(t);
  const registration = { pushManager: {
    getSubscription: async () => null,
    subscribe: async (options) => {
      assert.equal(options.userVisibleOnly, true);
      assert.equal(relay.toBase64url(options.applicationServerKey), fixture.paired.key);
      return { toJSON: () => ({
        endpoint: "https://push.example.test/subscription", keys: { p256dh: fixture.publicKey, auth: fixture.paired.challenge },
      }) };
    },
  } };
  const app = await openApp({ browser: {
    window: { PushManager: {}, Notification: {} }, Notification: { permission: "granted" },
    navigator: { serviceWorker: { register: async () => registration, ready: Promise.resolve(registration) } },
  } });
  app.node("pair-link").value = fake.link;
  await app.node("pair-link-submit").onclick();
  assert.equal(app.node("pair-link").value, "");
  assert.equal(app.node("pair-code").textContent.replace(" ", ""), fake.code());
  assert.match(app.node("pair-code").textContent, /^\d{3} \d{3}$/);
  assert.equal(app.node("match").hidden, false);
  assert.deepEqual(fake.posts, ["hello"]);

  const paired = new Promise((resolve) => {
    app.node("alert-status").onText = (value) => {
      if (/Mac paired|Could not confirm/.test(value)) resolve(value);
    };
  });
  await app.node("match").onclick();
  assert.equal(app.node("inbox").hidden, false);
  assert.match(await paired, /^Mac paired/);
  await app.node("enable-alerts").onclick();
  assert.match(app.node("alert-status").textContent, /^Alerts enabled/);
  assert.deepEqual(fake.posts, ["hello", "confirm", "subscribe"]);

  const opened = new Promise((resolve) => {
    app.node("title").onText = (value) => { if (value === fake.practice.title) resolve(); };
  });
  app.location.hash = "#r=" + fake.practice.rid;
  app.dispatch("hashchange");
  await opened;
  assert.equal(app.node("request").hidden, false);
  assert.equal(app.node("allow").disabled, true);
  app.advance(1500);
  await app.node("allow").onclick();
  assert.equal(app.node("decision-status").textContent, "No confirmation from your Mac");
  assert.deepEqual(fake.posts, ["hello", "confirm", "subscribe", "allow"]);
  assert.equal(app.sent.size, 1);
  await fake.publishReceipt();
  await app.node("check-status").onclick();
  assert.equal(app.node("decision-status").textContent, "Mac confirmed");
  assert.equal(app.node("check-status").hidden, true);
  await app.node("allow").onclick();
  assert.deepEqual(fake.posts, ["hello", "confirm", "subscribe", "allow"]);
});

test("a reveal with a mismatched commitment never offers confirmation", async (t) => {
  const fake = await fakeMac(t, { invalidReveal: true });
  const app = await openApp();
  app.node("pair-link").value = fake.link;
  await app.node("pair-link-submit").onclick();
  assert.equal(app.node("pair-code").textContent, "");
  assert.equal(app.node("match").hidden, true);
  assert.match(app.node("pair-status").textContent, /invalid pairing response/);
  assert.deepEqual(fake.posts, ["hello"]);
});

test("pairing timeouts distinguish the first Mac message from the reply after hello", async (t) => {
  for (const afterHello of [false, true]) {
    await t.test(afterHello ? "after hello" : "before hello", async (t) => {
      const fake = await fakeMac(t, { noReply: true });
      const original = globalThis.fetch;
      const clock = t.mock.method(Date, "now", () => epoch);
      t.mock.method(globalThis, "fetch", async (url, init) => {
        if (init.method === "GET" && (!afterHello || fake.posts.length)) {
          clock.mock.mockImplementation(() => epoch + 20_001);
          return new Response("");
        }
        return original(url, init);
      });
      const app = await openApp();
      app.node("pair-link").value = fake.link;
      await app.node("pair-link-submit").onclick();
      assert.match(app.node("pair-status").textContent, afterHello ? /didn’t reply after your iPhone connected/ : /waited for the first message/);
      assert.equal(app.node("match").hidden, true);
      assert.deepEqual(fake.posts, afterHello ? ["hello"] : []);
      const message = app.node("pair-status").textContent;
      app.node("cancel-pair").onclick();
      assert.equal(app.node("unpaired").hidden, false);
      assert.equal(app.node("scan-status").textContent, message);
    });
  }
});

test("pairing network and setup failures show safe instructions", async (t) => {
  for (const reason of ["network", "setup"]) {
    await t.test(reason, async (t) => {
      const fake = await fakeMac(t);
      const sensitive = "https://private.example.test/sensitive";
      if (reason === "network") {
        t.mock.method(globalThis, "fetch", async () => { throw new TypeError(sensitive); });
      } else {
        t.mock.method(crypto.subtle, "generateKey", async () => { throw new DOMException(sensitive, "NotSupportedError"); });
      }
      const app = await openApp();
      app.node("pair-link").value = fake.link;
      await app.node("pair-link-submit").onclick();
      assert.match(app.node("pair-status").textContent, reason === "network" ? /Check your iPhone’s connection/ : /can’t prepare pairing/);
      assert.ok(!app.node("pair-status").textContent.includes(sensitive));
      assert.equal(app.node("match").hidden, true);
      assert.deepEqual(fake.posts, []);
    });
  }
});

test("cancelling a pending hello keeps a later pairing message on screen", async (t) => {
  const fake = await fakeMac(t);
  const original = globalThis.fetch;
  let unblock, sending;
  const hold = new Promise((resolve) => { unblock = resolve; });
  const started = new Promise((resolve) => { sending = resolve; });
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (init.method === "POST") {
      sending();
      await hold;
    }
    return original(url, init);
  });
  const app = await openApp();
  app.node("pair-link").value = fake.link;
  const first = app.node("pair-link-submit").onclick();
  await started;
  app.node("cancel-pair").onclick();
  app.node("pair-link").value = scope.href + "#v=1&s=" + fixture.deriveInput;
  await app.node("pair-link-submit").onclick();
  unblock();
  await first;
  assert.match(app.node("pair-status").textContent, /ntfy\.sh blocks replies/);
  assert.equal(app.node("match").hidden, true);
  assert.deepEqual(fake.posts, ["hello"]);
});

test("a public ntfy QR explains the browser restriction before contacting the relay", async (t) => {
  const network = t.mock.method(globalThis, "fetch", async () => { throw new Error("unexpected request"); });
  const app = await openApp();
  for (const suffix of ["", "&u=" + encodeURIComponent("https://NTFY.sh.:443/")]) {
    app.node("pair-link").value = scope.href + "#v=1&s=" + fixture.deriveInput + suffix;
    await app.node("pair-link-submit").onclick();
    assert.match(app.node("pair-status").textContent, /ntfy\.sh.*self-hosted HTTPS ntfy/i);
    assert.equal(app.node("match").hidden, true);
    assert.equal(app.node("pair-link").value, "");
    app.node("cancel-pair").onclick();
  }
  assert.equal(network.mock.callCount(), 0);
});

test("a rejected relay read or hello shows actionable status without sending another hello", async (t) => {
  const cases = [
    ["GET", 429, /limiting requests/],
    ["GET", 401, /denied access/],
    ["POST", 403, /denied access/],
    ["POST", 503, /relay returned an error/],
  ];
  for (const [method, status, message] of cases) {
    await t.test(`${method} ${status}`, async (t) => {
      const fake = await fakeMac(t);
      const read = globalThis.fetch;
      const sensitive = "https://private.example.test/sensitive";
      const fetch = t.mock.method(globalThis, "fetch", async (url, init) => {
        if (init.method !== method) return read(url, init);
        return new Response(sensitive, { status });
      });
      const app = await openApp();
      app.node("pair-link").value = fake.link;
      await app.node("pair-link-submit").onclick();
      assert.match(app.node("pair-status").textContent, message);
      assert.ok(!app.node("pair-status").textContent.includes(sensitive));
      assert.equal(app.node("match").hidden, true);
      assert.equal(app.node("pair-link").value, "");
      assert.equal(fetch.mock.calls.filter(({ arguments: [, init] }) => init.method === method).length, 1);
    });
  }
});
