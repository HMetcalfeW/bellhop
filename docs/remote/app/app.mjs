import { isFramed, parseFragment, publish, signReply, toBase64url } from "../relay.mjs";
import {
  beginPairing, controlRoundTrip, forgetMac, pairingFailureMessage, pairingLink, pushKey, requestsFor,
  reserveSend, savedMac, saveMac, sendControl, validChallenge, waitControl, wasSent,
} from "./companion.mjs";
import { bindAppearance } from "./theme.mjs";
import { bindCamera } from "./camera.mjs";

const $ = (id) => document.getElementById(id);
const text = (id, value) => { $(id).textContent = value; };
const screens = ["install", "unsupported", "unpaired", "pairing", "inbox", "request", "unavailable"];
const scope = new URL("./", location.href);
const now = () => Date.now() / 1000;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

let mac;
let screen;
let generation = 0;
let pairingAbort;
let worker;
let registration;
let enrollment;
let countdown;
let themeBusy = false;
let alertsBusy = false;
let alertAbort;
let pollTimer;
let routeHash;

function show(next) {
  generation++;
  clearInterval(countdown);
  clearTimeout(pollTimer);
  screen = next;
  for (const id of screens) $(id).hidden = id !== next;
  $("appearance").hidden = !["unpaired", "inbox"].includes(next);
  if (next !== "unpaired") closeCamera();
  return generation;
}

const appearance = bindAppearance(document, refreshTheme);
const closeCamera = bindCamera({
  start: $("scan"), stop: $("stop-camera"), video: $("camera"),
  onValue: pair, onError: (message) => { text("scan-status", message); },
});

function removeFragment() {
  history.replaceState(null, "", scope.pathname);
  routeHash = "";
}

function readRoute() {
  routeHash = location.hash;
  let target;
  try {
    target = parseFragment(routeHash);
  } catch {
    target = null;
  }
  if (target?.kind === "request") return target;
  if (target?.kind === "pair") target.secret.fill(0);
  if (routeHash) removeFragment();
  return target;
}

function syncRoute() {
  if (routeHash === location.hash) return false;
  const target = readRoute();
  if (screen === "pairing") pairingAbort?.abort();
  route(target);
  return true;
}

function currentView(view) {
  syncRoute();
  return generation === view;
}

async function route(target) {
  if (target?.kind === "request") return openRequest(target.rid);
  if (mac) return inbox();
  show("unpaired");
}

async function pair(input) {
  if (screen !== "unpaired" || mac) return;
  let parsed;
  try {
    parsed = pairingLink(input, scope);
  } catch {
    text("scan-status", "Use a fresh pairing link from Bellhop on your Mac.");
    return;
  }
  show("pairing");
  const abort = new AbortController();
  pairingAbort = abort;
  $("match").hidden = true;
  text("pair-code", "");
  let retryMessage;
  $("cancel-pair").textContent = "Cancel";
  $("cancel-pair").onclick = () => {
    abort.abort();
    show("unpaired");
    text("scan-status", retryMessage ?? "Pairing cancelled. Start again on your Mac.");
  };
  try {
    const { record, code, deadline } = await beginPairing(parsed, abort.signal, (value) => {
      if (!abort.signal.aborted) text("pair-status", value);
    });
    abort.signal.throwIfAborted();
    text("pair-code", `${code.slice(0, 3)} ${code.slice(3)}`);
    text("pair-status", "Confirm only if your Mac shows the same six digits.");
    $("match").hidden = false;
    $("match").onclick = async () => {
      $("match").hidden = true;
      if (abort.signal.aborted || Date.now() >= deadline) {
        text("pair-code", "");
        text("pair-status", "This pairing code expired. Start again on your Mac.");
        return;
      }
      $("cancel-pair").disabled = true;
      try {
        await saveMac(record);
        mac = record;
        await inbox();
        $("alert-setup").open = true;
        prepareAlerts();
      } catch {
        text("pair-status", "Could not save this pairing. Start again on your Mac.");
      } finally {
        $("cancel-pair").disabled = false;
      }
    };
  } catch (error) {
    if (abort.signal.aborted) return;
    retryMessage = pairingFailureMessage(error);
    text("pair-status", retryMessage);
    $("cancel-pair").textContent = "Back to scanning";
  }
}

async function refreshTheme() {
  if (!mac || themeBusy || !appearance.following() || screen !== "inbox" || document.hidden) return;
  themeBusy = true;
  const activeMac = mac;
  const view = generation;
  try {
    const theme = await controlRoundTrip(activeMac, "themeRequest", "theme");
    if (view === generation && screen === "inbox" && mac === activeMac) appearance.setRemote(theme);
  } catch {
    // Keep the active appearance when the Mac is unreachable.
  } finally {
    themeBusy = false;
  }
}

async function prepareAlerts() {
  if (!mac || alertsBusy) return;
  const activeMac = mac;
  const abort = new AbortController();
  alertAbort?.abort();
  alertAbort = abort;
  enrollment = null;
  $("enable-alerts").disabled = true;
  text("alert-status", "Confirm the code on your Mac.");
  try {
    const paired = await controlRoundTrip(activeMac, "confirm", "paired", abort.signal);
    if (mac !== activeMac || abort.signal.aborted) return;
    if (!validChallenge(paired.challenge)) throw new Error("invalid subscription challenge");
    enrollment = { challenge: paired.challenge, key: paired.key, applicationServerKey: pushKey(paired.key), received: Date.now() };
    text("alert-status", "Mac paired. Enable alerts when you’re ready.");
  } catch {
    if (!abort.signal.aborted) text("alert-status", "Could not confirm pairing. Check your Mac and try again.");
  } finally {
    if (alertAbort === abort) $("enable-alerts").disabled = false;
  }
}

async function enableAlerts() {
  if (!mac || alertsBusy || screen !== "inbox") return;
  if (!worker || !("PushManager" in window) || !("Notification" in window)) {
    text("alert-status", "Notifications are unavailable here. Set up ntfy alerts on your Mac.");
    return;
  }
  if (!registration) {
    text("alert-status", "Notifications are getting ready. Try again in a moment.");
    return;
  }
  if (!enrollment || Date.now() - enrollment.received > 100_000) {
    await prepareAlerts();
    return;
  }
  const paired = enrollment;
  const activeMac = mac;
  const abort = new AbortController();
  alertAbort = abort;
  alertsBusy = true;
  $("enable-alerts").disabled = true;
  try {
    const options = { userVisibleOnly: true, applicationServerKey: paired.applicationServerKey };
    let subscription = await registration.pushManager.getSubscription();
    abort.signal.throwIfAborted();
    if (subscription && toBase64url(new Uint8Array(subscription.options.applicationServerKey)) !== paired.key) {
      text("alert-status", "This phone has a different Bellhop subscription. Forget the Mac here, then pair again.");
      return;
    }
    subscription ??= await registration.pushManager.subscribe(options);
    abort.signal.throwIfAborted();
    const { endpoint, keys } = subscription.toJSON();
    enrollment = null;
    await sendControl(activeMac, {
      t: "subscribe", challenge: paired.challenge, endpoint, p256dh: keys.p256dh, auth: keys.auth,
    });
    await waitControl(activeMac, "subscribed", "challenge", paired.challenge, abort.signal);
    text("alert-status", "Alerts enabled. Open the practice alert when it arrives.");
  } catch {
    if (!abort.signal.aborted) {
      text("alert-status", Notification.permission === "denied"
        ? "Allow Bellhop notifications in iPhone Settings, then try again."
        : "Alerts could not be confirmed. Check your Mac and try again.");
    }
  } finally {
    alertsBusy = false;
    if (alertAbort === abort) $("enable-alerts").disabled = false;
  }
}

async function inbox() {
  if (location.hash) removeFragment();
  if (!mac) {
    show("unpaired");
    return;
  }
  const view = show("inbox");
  text("inbox-status", "Checking for requests…");
  $("pending").replaceChildren();
  try {
    const { requests, acks } = await requestsFor(mac);
    if (!currentView(view)) return;
    for (const [rid, request] of requests) {
      if (acks.has(rid) || request.exp <= now()) continue;
      const li = document.createElement("li");
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = request.t === "practice" ? "Open practice request" : request.title;
      button.onclick = () => { if (currentView(view)) return openRequest(rid); };
      li.append(button);
      $("pending").append(li);
    }
    text("inbox-status", $("pending").children.length ? "" : "Nothing is waiting.");
  } catch {
    if (currentView(view)) text("inbox-status", "Could not check for requests. Try Refresh.");
  }
}

async function openRequest(rid) {
  const hash = `#r=${rid}`;
  if (location.hash !== hash) history.replaceState(null, "", scope.pathname + hash);
  routeHash = hash;
  const view = show("unavailable");
  text("unavailable-status", "Checking this request…");
  $("retry-request").onclick = () => { if (currentView(view)) return openRequest(rid); };
  try {
    const { requests, acks } = mac ? await requestsFor(mac) : { requests: new Map(), acks: new Map() };
    if (!currentView(view)) return;
    const req = requests.get(rid);
    if (req && !acks.has(rid) && req.exp > now()) {
      const pairing = mac;
      const previouslySent = await wasSent(pairing.pid, rid);
      if (currentView(view) && mac === pairing) review(req, pairing, !!previouslySent);
      return;
    }
    text("unavailable-status", acks.has(rid) ? resultText(acks.get(rid)) : "This request is expired, answered, or unavailable.");
  } catch {
    if (currentView(view)) text("unavailable-status", "Could not check this request. Try again when you are connected.");
  }
}

function replacementBoundary(lines, tool) {
  if (!lines[0].startsWith(`${tool} /`)) return -1;
  const markers = lines.flatMap((line, index) =>
    ["--- replace", "--- replace (every occurrence)", "--- with"].includes(line) ? [index] : []);
  // A literal marker is indistinguishable from a separator in the Mac's plain text format.
  const [start, withLine] = markers;
  if (markers.length !== 2 || start !== 1 || lines[start] === "--- with" ||
      withLine < 3 || withLine >= lines.length - 1 || lines[withLine] !== "--- with") return -1;
  return withLine;
}

function renderChange(block, req) {
  const lines = req.show.split("\n");
  const replacement = req.cat === "edit" && ["Edit", "MultiEdit"].includes(req.tool)
    ? replacementBoundary(lines, req.tool) : -1;
  block.replaceChildren();
  for (const [index, line] of lines.entries()) {
    const span = document.createElement("span");
    span.textContent = line;
    if (replacement !== -1) {
      if (index > 1 && index < replacement) {
        span.className = "removal";
        span.textContent = `− ${line}`;
      } else if (index > replacement) {
        span.className = "addition";
        span.textContent = `+ ${line}`;
      }
    } else if (req.cat === "edit" && req.tool === "apply_patch") {
      if (line.startsWith("+")) span.className = "addition";
      if (line.startsWith("-")) span.className = "removal";
    }
    if (block.childNodes.length) block.append("\n");
    block.append(span);
  }
}

function resultText(value) {
  return {
    applied: "Mac confirmed",
    late: "Too late. This request closed or expired.",
    rejected: "Your Mac rejected the reply.",
  }[value] ?? "No confirmation from your Mac";
}

function review(req, pairing, previouslySent = false) {
  const view = show("request");
  const block = $("change");
  const opened = Date.now();
  let sent = previouslySent;
  let statusPending = false;
  text("agent", req.t === "practice" ? "Practice" : req.agent);
  text("title", req.title);
  text("where", req.where);
  text("tool", req.tool);
  text("decision-status", previouslySent ? "No confirmation from your Mac" : "");
  text("deny-hint", req.t === "practice" ? "Deny ends the practice without marking this phone ready." : "Deny declines phone approval. The agent’s prompt stays open.");
  renderChange(block, req);
  block.scrollTop = 0;
  $("check-status").hidden = !previouslySent;
  $("check-status").disabled = false;

  function update() {
    if (!currentView(view)) return;
    const remaining = Math.max(0, Math.ceil(req.exp - now()));
    const atEnd = block.clientHeight > 0 && block.scrollTop + block.clientHeight >= block.scrollHeight - 2;
    const eligible = remaining > 0 && !sent && !document.hidden;
    $("allow").disabled = !eligible || !atEnd || Date.now() - opened < 1500;
    $("deny").disabled = !eligible;
    $("read-hint").hidden = atEnd || sent;
    text("countdown", remaining ? `${Math.floor(remaining / 60)}:${String(remaining % 60).padStart(2, "0")} left` : "Expired");
  }

  async function check() {
    if (statusPending || !currentView(view)) return;
    statusPending = true;
    $("check-status").disabled = true;
    try {
      const { acks } = await requestsFor(pairing);
      if (!currentView(view)) return;
      text("decision-status", resultText(acks.get(req.rid)));
      $("check-status").hidden = acks.has(req.rid);
    } catch {
      if (currentView(view)) text("decision-status", "Could not check status.");
    } finally {
      statusPending = false;
      if (currentView(view)) $("check-status").disabled = false;
    }
  }

  async function decide(action) {
    if (!currentView(view)) return;
    update();
    if ($(action).disabled) return;
    sent = true;
    update();
    text("decision-status", "Sending…");
    try {
      const { rid, sid, digest, exp, ct } = req;
      const state = await requestsFor(pairing);
      if (!currentView(view)) return;
      if (mac !== pairing || exp <= now() || state.acks.has(rid) || state.requests.get(rid)?.ct !== ct) {
        text("decision-status", state.acks.has(rid) ? resultText(state.acks.get(rid)) : "This request is unavailable.");
        return;
      }
      if (document.hidden) {
        sent = false;
        update();
        text("decision-status", "Return to this request to answer.");
        return;
      }
      await reserveSend(pairing.pid, rid, exp);
      if (!currentView(view)) return;
      if (mac !== pairing || exp <= now() || document.hidden) {
        text("decision-status", "This request closed before the answer could be sent.");
        return;
      }
      const reply = await signReply(pairing.privateKey, { pid: pairing.pid, rid, d: action, sid, digest, exp, ct });
      if (currentView(view) && mac === pairing && req.exp > now() && !document.hidden) {
        await publish(pairing, pairing.topics.reply, reply);
      }
    } catch {
      // A transport error can arrive after delivery. Status checks never resend.
    }
    if (!currentView(view)) return;
    text("decision-status", "Waiting for your Mac…");
    $("check-status").hidden = false;
    await sleep(1800);
    await check();
  }

  async function watch() {
    if (!currentView(view) || sent || req.exp <= now()) return;
    try {
      const { requests, acks } = await requestsFor(pairing);
      if (!currentView(view) || sent) return;
      if (acks.has(req.rid) || requests.get(req.rid)?.ct !== req.ct) {
        sent = true;
        update();
        text("decision-status", acks.has(req.rid) ? resultText(acks.get(req.rid)) : "This request is unavailable.");
        return;
      }
    } catch {
      // The countdown remains authoritative while offline.
    }
    if (currentView(view)) pollTimer = setTimeout(watch, 3000);
  }

  block.onscroll = update;
  $("allow").onclick = () => decide("allow");
  $("deny").onclick = () => decide("deny");
  $("check-status").onclick = check;
  countdown = setInterval(update, 200);
  pollTimer = setTimeout(watch, 3000);
  update();
}

async function boot() {
  if (isFramed(window)) {
    removeFragment();
    return show("unsupported");
  }
  if (!(matchMedia("(display-mode: standalone)").matches || navigator.standalone === true)) {
    removeFragment();
    return show("install");
  }
  const target = readRoute();
  if (!isSecureContext || !crypto.subtle || !indexedDB) return show("unsupported");
  if ("serviceWorker" in navigator) {
    const registrationTask = navigator.serviceWorker.register("worker.mjs", { type: "module", scope: "./" });
    worker = registrationTask.then(() => navigator.serviceWorker.ready);
    worker.then((ready) => { registration = ready; }, () => { worker = null; });
  }
  mac = await savedMac();
  $("pair-link-submit").onclick = () => {
    const input = $("pair-link");
    const value = input.value;
    input.value = "";
    return pair(value);
  };
  $("refresh").onclick = () => { if (!syncRoute()) return inbox(); };
  $("request-back").onclick = $("inbox-back").onclick = () => {
    if (!syncRoute()) inbox();
    refreshTheme();
  };
  $("enable-alerts").onclick = enableAlerts;
  $("forget").onclick = async () => {
    alertAbort?.abort();
    enrollment = null;
    try {
      await forgetMac();
      mac = null;
      appearance.setRemote(null);
      show("unpaired");
    } catch {
      text("inbox-status", "Could not forget this Mac. Try again.");
      return;
    }
    try {
      if (registration) {
        const subscription = await registration.pushManager.getSubscription();
        await subscription?.unsubscribe();
      }
    } catch {
      text("scan-status", "Disconnect this phone on your Mac to stop alerts.");
    }
  };
  document.addEventListener("visibilitychange", () => {
    syncRoute();
    if (document.hidden) closeCamera();
    else refreshTheme();
  });
  addEventListener("hashchange", () => { if (syncRoute()) refreshTheme(); });
  addEventListener("pagehide", () => { closeCamera(); pairingAbort?.abort(); alertAbort?.abort(); });
  if (!syncRoute()) await route(target);
  refreshTheme();
}

boot().catch(() => show("unsupported"));
