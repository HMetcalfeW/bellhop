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

const versionSevenLink = link + "&u=" + encodeURIComponent("https://r.test");
const versionSevenCode = rows(`
  1fc2478ff17f 1054a80ae241 174eddfe425d 174f538e235d
  175a95f4ef5d 1044e31c6841 1fd55555557f be913ad00
  154a47fbf512 2a269b30095 10663ad25397 1124b43636a2
  10c82e5ffc70 c3f7e6b908a 3cd9539a31f 1d02000a78a0
  1b666f9f7cf5 faefa90100a 16599515165f ca870919d90
  19fd0fff77f5 31f4b192113 175529599957 d1a1f1fa710
  bf1b9fdfffb 1f2679e10307 4c8cc6b5167 dbdc609b7d0
  469a2dd9820 170605b802ca aeba063795f 4201f0a39e0
  16d359cf3d95 cacb380204a 15210d535ff f39528b9060
  135469f175f5 12bf11a113 1fcf4d563b57 1048c111a113
  1750e1f7fff9 174fcc0001ad 175651135bf7 104bcf53b302
  1fdc2b31f753
`);
const customRelayLink = link + "&u=" + encodeURIComponent("https://relay.example.org");
const customRelayCode = rows(`
  1fc7a1d77e17f 1042ca9b01f41 1744975e4f35d 17464c248c25d
  1743077cdb05d 105d19447cc41 1fd555555557f 894c78dc00
  12d4977f69ca0 1a21b2880b88b 8c0f9d87fa2b 14bd453f09e72
  d68a55fffd37 108d3b09a69ad d440d1094381 1682cd626b672
  1608a3f075b4 e240767e1693 17fac45a62937 e93d67cc6bb7
  7e0e017ed849 d22908600016 5f6357dbd1fb 131b374635f12
  1b507857fd951 716a8452491f bf2cc7dc7dfd c94ce8b3b9a3
  4d011121b481 12844bf382651 15660bceb57ff a224d5a72c6
  1ce8b0614b001 182690e088242 1a48f624f3953 6ab334fb0571
  dfdcd57fb549 2af66c12cb22 8d7129a83549 e27d2a6a9140
  1c50f07ed99fd 18f1c492d1b 1fc87ad556b5f 105bc7c61f115
  174b78fd6dbf4 17594dbbb1196 1748f6b481ed0 104f841ef50b0
  1fdd8a5e23753
`);
const versionNineLink = customRelayLink + "x".repeat(175 - customRelayLink.length);
const versionNineCode = rows(`
  1fd9af15e0a47f 105ec0c6959e41 174233413b825d 17581e2fe38d5d
  1749295f3ad45d 1043165105ec41 1fd5555555557f 1f64b123cc00
  16e2b4dfcef34b 90c88dc10ead 1571bc18428cea 112b2e6378a2b1
  1f48cf146b8c7f e9df0c408f3a7 10cf2d03e09c93 3a49eb84eb48a
  6585d84f2e0a5 1bf01840f28d9 13500c4a05e7b8 711f14f9b32a7
  19e3538e88bbed 70a4aa5e2aeb6 f4d4666949ee6 4b20371174513
  3f3611fe327fe 111d46511ae31d 1b50df7535cd59 d1a55313ae91a
  1dfe4c9fb8e1f8 1b92ac74aeba68 15027959ae334 e109ae6ea5adf
  37bd4710e123e 1c3d23effb9ff1 2732d6766752e f86645fe3c301
  12dfee1b2b0d23 163a9cf23bc10f 19fa98596af2c1 122328184e5ac0
  1ccf8c2e38682a 140939f98e1bed 1bc6cac747f000 c27ca3681ff2e
  252c2df8ef3f5 127e51418f19 1fd98cf5f30756 105c0811559912
  174f725f638ffd 175ef62e18622d 175fadd4f4dc20 1044a2e515343a
  1fd85806b4c822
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

test("optical pairing decodes longer links in QR versions 7 through 9", () => {
  for (const [code, expected] of [
    [versionSevenCode, versionSevenLink], [customRelayCode, customRelayLink],
    [versionNineCode, versionNineLink],
  ]) {
    assert.equal(readPairingQR(raster(code)), expected);
    const last = code.length - 1;
    assert.equal(readPairingQR(raster(code, { flip: [[last, last]] })), null, "damaged data");
    assert.equal(readPairingQR(raster(code, { flip: [[code.length - 11, 0]] })), null, "damaged version");
    assert.equal(readPairingQR(raster(code, { flip: [[6, (code.length - 1) / 2]] })), null, "damaged alignment");
  }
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

test("the fallback camera hands off a valid custom relay QR and rejects a damaged scan", async () => {
  const c = camera();
  await c.start.onclick();
  await c.scan(raster(customRelayCode, { flip: [[48, 48]] }));
  assert.deepEqual(c.values, []);
  await c.scan(raster(customRelayCode));
  assert.deepEqual(c.values, [customRelayLink]);
  assert.equal(pairingLink(c.values[0], scope).server, "https://relay.example.org");
  assert.deepEqual(c.counts(), [1, 1, 1]);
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
