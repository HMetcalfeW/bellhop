import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import vm from "node:vm";
import { pairingLink } from "./companion.mjs";
import { readPairingQR } from "./pairing-qr.mjs";

const scope = new URL("https://hmetcalfew.github.io/bellhop/remote/app/");
const link = scope.href + "#v=1&s=" + "A".repeat(43);
const rows = (hex) => hex.trim().split(/\s+/).map((row) => Number.parseInt(row, 16));

// Module rows from qrcode-terminal's independent QR encoder. The payloads are synthetic.
const defaultCode = rows(`
  1fc1c4c447f 10578b7bb41 174401d115d 17482bfef5d
  175493e6e5d 104f4e7bb41 1fd5555557f a9daf900
  154a189bb12 1939618198e 1adeb148477 10a4de9c920
  9cd8f99fc9 cb96fefb85 105f0744479 810deee49
  8e34311161 c3ce3bbb47 d9384449f 1c0702eeea0
  11c4c0511d4 151369d11cb 14576c8017f e3b28dbe23
  10c4fda9bd5 15a70999082 15745541877 1b9f0fbbd20
  9fedcd9bc9 c104abbf85 1449f44440b a395eeeee3
  16dd71111f3 151b3bb1b 1fce848455f 1042fe2ed13
  1756b5111f6 174b2c0989b 175e504913f 104a75f8f62
  1fd86698b77
`);
const numericCode = rows(`
  1fcfd6ff7f 1050469c41 175b07925d 175f6bd95d
  174e77a15d 1046c40041 1fd555557f 1c410100
  10500690ce 80289d596 255885623 1ea4b01579
  6dec32161 1b1d7b2728 c69b8937b 6af6c55ee
  44c12b276 e9bc49202 5512ff12d 13918454e9
  24b6c5ad4 1cbea66614 5d83593f9 a0e11023b
  cc59ffe41 15129898a0 11f7c85ffb 131f6114d6
  12c5c80dff 1dfb2110 1fcde3ed51 10489e1311
  1746b0b3f7 174995d5ca 174cbc5c85 1040c45751
  1fd4333329
`);
const otherSite = rows(`
  1fddb50357f 105f68f5841 1745c6cd65d 175ba5c615d
  174b8f9fa5d 10413698741 1fd5555557f 1afe25e00
  16e28f87c4b 19e9fb97b6 b5aad29806 1329f64e1c3
  ed3de5ee0e 3818c6180b 46ec058365 8a283d6071
  ae45f60d10 f02db583a4 7f54983558 101fe160d2e
  df5074d6c8 db067e1ff3 5d4f0f1d0e db1103c2c0
  17d90c6fa12 1b9eea0370c 944825cf6b 33c9183318
  187bc0a87b8 f9e7258766 13d585835cc 401bd60d6d
  9ecb60d7ff 169503513 1fd998f595e 105cc6cd510
  174ac4d61f1 17534f87b15 17531f51a23 1041fbc015a
  1fd77ae8706
`);
const badFragment = rows(`
  1fc9c4c447f 10435932941 174608f585d 174c2bfef5d
  174041afc5d 105d075f241 1fd5555557f e0fe6b00
  12d851bf2a0 1939618198e 2fa230163e c3697b8004
  194d9f99fc9 51eeda69cc 14cd4e60d5d 803deee49
  1c7f158328 8a6aa9f263 d5f84449f 152750a7ce9
  1542c9758f0 151769d11cb 1f63fec9336 aa961ff707
  14c4fda9bd5 1c839bd02cb 11e61c65153 129f0fbbd20
  11db5e90980 8133af6a1 144be44440b 31fcca7caa
  124f38359f7 151b3bb1b 1fc2d6cd756 1054f70a517
  174ef5111f6 175bfe40ad2 174c196d81b 104a75f8f62
  1fdcf4d193e
`);

function raster(code, {
  size = 360, scale = 5.2, angle = 0, stretch = 1, skew = 0, perspective = 0, shift = 0,
  noise = 0, flip = [], mirror = false,
} = {}) {
  const data = new Uint8ClampedArray(size * size * 4);
  const cos = Math.cos(angle), sin = Math.sin(angle);
  let rng = 73;
  for (let y = 0, i = 0; y < size; y++) {
    for (let x = 0; x < size; x++, i += 4) {
      const px = (x + 0.5 - size / 2 - shift) / scale;
      const py = (y + 0.5 - size / 2) / scale;
      const v = (-sin * px + cos * py) / stretch;
      const u = cos * px + sin * py - skew * v;
      const divisor = 1 - perspective * (u + 0.8 * v) / code.length;
      const row = Math.floor(v / divisor + code.length / 2);
      const col = Math.floor((mirror ? -u : u) / divisor + code.length / 2);
      let dark = row >= 0 && row < code.length && col >= 0 && col < code.length &&
        Math.floor(code[row] / 2 ** (code.length - 1 - col)) % 2 === 1;
      if (flip.some(([fx, fy]) => col === fx && row === fy)) dark = !dark;
      rng = (Math.imul(1664525, rng) + 1013904223) >>> 0;
      const level = (dark ? 39 : 212) + noise * (rng / 2 ** 32 - 0.5 + x / size - 0.5);
      data[i] = data[i + 1] = data[i + 2] = level;
      data[i + 3] = 255;
    }
  }
  return { data, width: size, height: size };
}

test("optical pairing samples centered QR frames across scale, rotation, skew and noise", () => {
  for (const [name, settings] of [
    ["straight", {}], ["small", { scale: 2.7 }], ["rotated", { angle: Math.PI / 4, scale: 4 }],
    ["quarter turn", { angle: -Math.PI / 2 }],
    ["skew and noise", { angle: .33, stretch: .86, skew: .16, noise: 60 }],
    ["perspective", { angle: -.23, skew: .12, perspective: .18, noise: 50 }],
  ]) assert.equal(readPairingQR(raster(defaultCode, settings)), link, name);
  assert.equal(readPairingQR(raster(numericCode)), scope.href + "#v=1&s=" + "0".repeat(43));
});

test("optical pairing rejects incomplete and damaged symbols", () => {
  for (const [name, settings] of [
    ["clipped", { shift: 91 }], ["mirrored", { mirror: true }],
    ["damaged format", { flip: [[8, 0]] }], ["damaged timing", { flip: [[15, 6]] }],
    ["damaged data", { flip: [[40, 40]] }], ["damaged parity", { flip: [[10, 39]] }],
  ]) assert.equal(readPairingQR(raster(defaultCode, settings)), null, name);
  assert.equal(readPairingQR(raster([0])), null);
});

const source = (await readFile(new URL("camera.mjs", import.meta.url), "utf8"))
  .replace(/^import .*;\s*/gm, "").replace("export function", "function");

function camera({ BarcodeDetector, getUserMedia, play = async () => {} } = {}) {
  const values = [], errors = [], frames = new Map();
  const events = new Map();
  let requested = 0, stopped = 0, created = 0, time = 0, next = 0, image;
  const stream = { getTracks: () => [{
    stop() { stopped++; }, addEventListener: (event, fn) => events.set(event, fn),
  }] };
  const canvas = { getContext: () => ({ drawImage() {}, getImageData: () => image }) };
  const start = {}, stop = { hidden: true };
  const video = { hidden: true, readyState: 2, videoWidth: 480, videoHeight: 640, play };
  const close = vm.runInNewContext(source + "\nbindCamera", {
    URL, location: { href: scope.href }, BarcodeDetector, readPairingQR, pairingLink,
    navigator: { mediaDevices: { getUserMedia: (options) => {
      assert.equal(options.video.facingMode.ideal, "environment");
      requested++;
      return getUserMedia ? getUserMedia(stream) : Promise.resolve(stream);
    } } },
    document: { createElement: (name) => { assert.equal(name, "canvas"); created++; return canvas; } },
    requestAnimationFrame: (callback) => { frames.set(++next, callback); return next; },
    cancelAnimationFrame: (id) => frames.delete(id),
  })({ start, stop, video, onValue: (value) => values.push(value), onError: (error) => errors.push(error) });
  function scan(data) {
    assert.equal(frames.size, 1);
    image = data;
    const [[id, callback]] = frames;
    frames.delete(id);
    return callback(time += 200);
  }
  return { start, stop, video, close, canvas, scan, values, errors, frames, events,
    counts: () => [requested, stopped, created] };
}

test("without BarcodeDetector, an explicit tap scans locally and only accepts valid pairing links in scope", async () => {
  const c = camera();
  const wrongSite = raster(otherSite);
  const malformed = raster(badFragment);
  assert.equal(readPairingQR(wrongSite), link.replace("hmetcalfew", "elsewhere0"));
  assert.equal(readPairingQR(malformed), link.slice(0, -1) + "!");
  assert.deepEqual(c.counts(), [0, 0, 0]);
  await c.start.onclick();
  assert.deepEqual(c.counts(), [1, 0, 0]);
  await c.scan(wrongSite);
  await c.scan(malformed);
  assert.deepEqual(c.values, []);
  await c.scan(raster(defaultCode));
  assert.deepEqual(c.values, [link]);
  assert.deepEqual(c.counts(), [1, 1, 1]);
  assert.equal(c.frames.size, 0);
  assert.equal(c.canvas.width, 0);
  assert.equal(c.video.srcObject, null);
  assert.equal(c.video.hidden, true);
});

test("the native path accepts only pairing links and releases the camera on success", async () => {
  class Detector {
    static async getSupportedFormats() { return ["qr_code"]; }
    async detect() { return [{ rawValue: "https://elsewhere.test/" }, { rawValue: link }]; }
  }
  const c = camera({ BarcodeDetector: Detector });
  await c.start.onclick();
  await c.scan();
  assert.deepEqual(c.values, [link]);
  assert.deepEqual(c.counts(), [1, 1, 0]);
});

test("a native scanner that throws falls back to pixels", async () => {
  class Detector {
    static async getSupportedFormats() { return ["qr_code"]; }
    async detect() { throw new Error("detector unavailable"); }
  }
  const c = camera({ BarcodeDetector: Detector });
  await c.start.onclick();
  await c.scan(raster(defaultCode));
  assert.deepEqual(c.values, [link]);
  assert.deepEqual(c.counts(), [1, 1, 1]);
});

test("stopping before permission settles disposes of late camera tracks", async () => {
  let allow;
  const c = camera({ getUserMedia: (stream) => new Promise((resolve) => { allow = () => resolve(stream); }) });
  const pending = c.start.onclick();
  c.stop.onclick();
  allow();
  await pending;
  assert.deepEqual(c.counts(), [1, 1, 0]);
  assert.equal(c.frames.size, 0);
  assert.equal(c.video.srcObject, null);
});

test("closing during native detection ignores the stale result", async () => {
  let resolve;
  class Detector {
    static async getSupportedFormats() { return ["qr_code"]; }
    detect() { return new Promise((done) => { resolve = done; }); }
  }
  const c = camera({ BarcodeDetector: Detector });
  await c.start.onclick();
  const pending = c.scan();
  c.close();
  resolve([{ rawValue: link }]);
  await pending;
  assert.deepEqual(c.values, []);
  assert.deepEqual(c.counts(), [1, 1, 0]);
  assert.equal(c.frames.size, 0);
});

test("an interrupted track stops scanning and offers paste recovery", async () => {
  const c = camera();
  await c.start.onclick();
  c.events.get("ended")();
  assert.match(c.errors.at(-1), /paste a pairing link/);
  assert.deepEqual(c.counts(), [1, 1, 0]);
  assert.equal(c.frames.size, 0);
  assert.equal(c.start.disabled, false);
});

test("camera permission denial leaves paste recovery available", async () => {
  const c = camera({ getUserMedia: async () => { throw new Error("denied"); } });
  await c.start.onclick();
  assert.match(c.errors.at(-1), /paste a pairing link/);
  assert.deepEqual(c.counts(), [1, 0, 0]);
  assert.equal(c.frames.size, 0);
  assert.equal(c.start.disabled, false);
});
