import { parsePush, validRid } from "./push.mjs";

const scope = new URL(self.registration.scope);
const cachePrefix = `bellhop-companion:${scope.pathname}:`;
const shellCache = `${cachePrefix}v4`;
const shell = new URL("./", scope).href;
const assets = [
  "./", "app.css", "app.mjs", "theme.mjs", "push.mjs", "manifest.webmanifest",
  "icon-192.png", "icon-512.png", "worker.mjs", "camera.mjs", "pairing-qr.mjs", "companion.mjs", "../relay.mjs",
].map((asset) => new URL(asset, scope).href);

self.addEventListener("install", (event) => {
  // The HTTP cache can still hold the previous release when the worker changes.
  const refresh = assets.map((url) => new Request(url, { cache: "reload" }));
  event.waitUntil(caches.open(shellCache).then((cache) => cache.addAll(refresh)));
});

self.addEventListener("activate", (event) => {
  event.waitUntil(caches.keys().then((names) => Promise.all(names
    .filter((name) => name.startsWith(cachePrefix) && name !== shellCache)
    .map((name) => caches.delete(name)))));
});

self.addEventListener("fetch", (event) => {
  const { request } = event;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  if (request.mode === "navigate") {
    if (url.origin !== scope.origin || !["", "index.html"].some((path) => url.pathname === scope.pathname + path)) return;
    event.respondWith(caches.open(shellCache).then(async (cache) => await cache.match(shell) ?? fetch(shell)));
    return;
  }
  if (assets.includes(request.url)) {
    event.respondWith(caches.open(shellCache).then(async (cache) => await cache.match(request) ?? fetch(request)));
  }
});

self.addEventListener("push", (event) => {
  let message;
  try {
    message = parsePush(event.data?.json());
  } catch {
    // Push on iOS requires a visible notification even for malformed data.
  }
  message ??= { title: "Bellhop needs you" };
  event.waitUntil(self.registration.showNotification(message.title, { data: { rid: message.rid } }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const rid = event.notification.data?.rid;
  const target = new URL("./", scope);
  if (validRid(rid)) target.hash = `r=${rid}`;
  event.waitUntil(self.clients.openWindow(target.href));
});
