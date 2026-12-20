// Medium error-correction layouts used by the default and custom relay links.
const layouts = [
  { side: 41, lengths: [27, 27, 27, 27], parity: 16, remainder: 7 },
  { side: 37, lengths: [43, 43], parity: 24, remainder: 7 },
  { side: 45, lengths: [31, 31, 31, 31], parity: 18, remainder: 0, version: 0x07c94 },
  { side: 49, lengths: [38, 38, 39, 39], parity: 22, remainder: 0, version: 0x085bc },
  { side: 53, lengths: [36, 36, 36, 37, 37], parity: 22, remainder: 0, version: 0x09a99 },
];
const minPairingLength = 98;
const maxPairingLength = 180;
const formatM = [0x5412, 0x5125, 0x5e7c, 0x5b4b, 0x45f9, 0x40ce, 0x4f97, 0x4aa0];
const masks = [
  (x, y) => (x + y) % 2 === 0,
  (_, y) => y % 2 === 0,
  (x) => x % 3 === 0,
  (x, y) => (x + y) % 3 === 0,
  (x, y) => (Math.floor(y / 2) + Math.floor(x / 3)) % 2 === 0,
  (x, y) => x * y % 2 + x * y % 3 === 0,
  (x, y) => (x * y % 2 + x * y % 3) % 2 === 0,
  (x, y) => ((x + y) % 2 + x * y % 3) % 2 === 0,
];

function binarize({ data, width, height }) {
  const pixels = new Uint8Array(width * height);
  const histogram = new Uint32Array(256);
  let sum = 0;
  for (let i = 0, p = 0; i < pixels.length; i++, p += 4) {
    const level = (77 * data[p] + 150 * data[p + 1] + 29 * data[p + 2]) >> 8;
    pixels[i] = level;
    histogram[level]++;
    sum += level;
  }
  let lowCount = 0, lowSum = 0, best = 0, threshold = 0;
  for (let i = 0; i < histogram.length; i++) {
    lowCount += histogram[i];
    lowSum += i * histogram[i];
    const highCount = pixels.length - lowCount;
    if (!lowCount || !highCount) continue;
    const contrast = (sum - lowSum) / highCount - lowSum / lowCount;
    const score = lowCount * highCount * contrast ** 2;
    if (score > best && contrast >= 32) {
      best = score;
      threshold = i;
    }
  }
  return best ? (x, y) => pixels[Math.floor(y) * width + Math.floor(x)] <= threshold : null;
}

function finderWidth(runs) {
  const unit = runs.reduce((sum, run) => sum + run, 0) / 7;
  return unit >= 2 && runs.every((run, i) => Math.abs(run / unit - (i === 2 ? 3 : 1)) < 0.72) ? unit : 0;
}

function crossCheck(read, center, length, estimate) {
  if (!read(center)) return null;
  const runs = [0, 0, 1, 0, 0];
  let innerLow, innerHigh;
  for (const step of [-1, 1]) {
    let index = 2;
    for (let p = center + step; ; p += step) {
      if (p < 0 || p >= length || Math.abs(p - center) > estimate * 5) return null;
      if (read(p) !== (index % 2 === 0)) {
        if (index === 2 && step < 0) innerLow = p + 1;
        if (index === 2 && step > 0) innerHigh = p;
        index += step;
        if (index < 0 || index > 4) break;
      }
      runs[index]++;
    }
  }
  const module = finderWidth(runs);
  return module && module > estimate * 0.55 && module < estimate * 1.8
    ? { center: (innerLow + innerHigh) / 2, module } : null;
}

function findCenters(read, width, height) {
  const points = [];
  for (let y = 0; y < height; y++) {
    const runs = [0, 0, 0, 0, 0];
    let active = read(0, y);
    for (let x = 1, start = 0; x < width; x++) {
      const dark = read(x, y);
      if (dark === active) continue;
      runs.push(x - start);
      runs.shift();
      start = x;
      active = dark;
      if (dark) continue;
      const estimate = finderWidth(runs);
      if (!estimate) continue;
      const x0 = x - runs[4] - runs[3] - runs[2] / 2;
      const vertical = crossCheck((p) => read(x0, p), y, height, estimate);
      if (!vertical) continue;
      const horizontal = crossCheck((p) => read(p, vertical.center), Math.floor(x0), width, estimate);
      if (!horizontal) continue;
      const center = { x: horizontal.center, y: vertical.center };
      const module = (horizontal.module + vertical.module) / 2;
      const known = points.find((point) => Math.hypot(point.x - center.x, point.y - center.y) < module);
      if (known) {
        known.count++;
        known.x += (center.x - known.x) / known.count;
        known.y += (center.y - known.y) / known.count;
      } else if (points.length < 64) {
        points.push({ ...center, module, count: 1 });
      }
    }
  }
  return points.filter((point) => point.count >= 2).sort((a, b) => b.count - a.count).slice(0, 8);
}

function* finderTriplets(points) {
  for (const origin of points) {
    for (const right of points) {
      const across = { x: right.x - origin.x, y: right.y - origin.y };
      const width = Math.hypot(across.x, across.y);
      if (width < origin.module * 20 || width > origin.module * 59) continue;
      for (const bottom of points) {
        const down = { x: bottom.x - origin.x, y: bottom.y - origin.y };
        const height = Math.hypot(down.x, down.y);
        if (height < width * 0.65 || height > width * 1.5) continue;
        if (Math.abs(across.x * down.x + across.y * down.y) > width * height * 0.38) continue;
        if (across.x * down.y - across.y * down.x <= 0) continue;
        yield { origin, across, down };
      }
    }
  }
}

function project({ origin, across, down }, span, g = 0, h = 0) {
  return (x, y) => {
    const u = (x - 3) / span, v = (y - 3) / span;
    const scale = 1 + g * u + h * v;
    return {
      x: origin.x + (across.x * u * (1 + g) + down.x * v * (1 + h)) / scale,
      y: origin.y + (across.y * u * (1 + g) + down.y * v * (1 + h)) / scale,
    };
  };
}

function* projections(finders, side, pixel) {
  const span = side - 7, alignment = side - 7;
  const affine = project(finders, span);
  yield affine;
  // The alignment pattern measures perspective distortion at the fourth corner.
  const candidates = [];
  const ratio = (alignment - 3) / span;
  for (let dy = -4; dy <= 4; dy += 0.35) {
    for (let dx = -4; dx <= 4; dx += 0.35) {
      const u = ratio + dx / span, v = ratio + dy / span;
      const scale = (1 - 2 * ratio) / (1 - u - v);
      if (scale < 0.65 || scale > 1.55) continue;
      const transform = project(finders, span, u * scale / ratio - 1, v * scale / ratio - 1);
      if (fitsAlignment((x, y) => pixel(transform(x, y)), alignment)) {
        candidates.push({ transform, offset: dx * dx + dy * dy });
      }
    }
  }
  for (const { transform } of candidates.sort((a, b) => a.offset - b.offset).slice(0, 32)) yield transform;
}

function fitsAlignment(read, center, row = center) {
  for (let y = -2; y <= 2; y++) {
    for (let x = -2; x <= 2; x++) {
      if (read(center + x, row + y) !== (Math.max(Math.abs(x), Math.abs(y)) !== 1)) return false;
    }
  }
  return true;
}

function reservedModules(read, { side, version }) {
  const reserved = new Uint8Array(side * side);
  const mark = (x, y) => { reserved[y * side + x] = 1; };
  for (const [left, top] of [[0, 0], [side - 7, 0], [0, side - 7]]) {
    for (let y = -1; y <= 7; y++) {
      for (let x = -1; x <= 7; x++) {
        const column = left + x, row = top + y;
        if (column < 0 || row < 0 || column >= side || row >= side) continue;
        const ring = Math.max(Math.abs(x - 3), Math.abs(y - 3));
        if (read(column, row) !== (ring !== 2 && ring !== 4)) return null;
        mark(column, row);
      }
    }
  }
  const corner = side - 7;
  const middle = (side - 1) / 2;
  const alignments = version
    ? [[corner, corner], [middle, corner], [corner, middle],
      [middle, middle], [middle, 6], [6, middle]]
    : [[corner, corner]];
  for (const [column, row] of alignments) {
    if (!fitsAlignment(read, column, row)) return null;
    for (let y = row - 2; y <= row + 2; y++) {
      for (let x = column - 2; x <= column + 2; x++) mark(x, y);
    }
  }
  for (let i = 8; i < side - 8; i++) {
    if ((!reserved[6 * side + i] && read(i, 6) !== (i % 2 === 0)) ||
        (!reserved[i * side + 6] && read(6, i) !== (i % 2 === 0))) return null;
    mark(i, 6);
    mark(6, i);
  }
  if (version) {
    for (let bit = 0; bit < 18; bit++) {
      const x = side - 11 + bit % 3, y = Math.floor(bit / 3);
      const expected = Boolean(version & (1 << bit));
      if (read(x, y) !== expected || read(y, x) !== expected) return null;
      mark(x, y);
      mark(y, x);
    }
  }
  if (read(8, side - 8) !== true) return null;
  mark(8, side - 8);
  let first = 0, second = 0;
  for (let bit = 0; bit < 15; bit++) {
    const x1 = bit < 8 ? 8 : bit === 8 ? 7 : 14 - bit;
    const y1 = bit < 6 ? bit : bit < 8 ? bit + 1 : 8;
    const x2 = bit < 8 ? side - 1 - bit : 8;
    const y2 = bit < 8 ? 8 : side - 15 + bit;
    first |= Number(read(x1, y1)) << bit;
    second |= Number(read(x2, y2)) << bit;
    mark(x1, y1);
    mark(x2, y2);
  }
  const mask = masks[formatM.indexOf(first)];
  return first === second && mask ? { reserved, mask } : null;
}

function readWords(read, side, reserved, mask, total, remainder) {
  const words = new Uint8Array(total);
  let bit = 0, up = true;
  for (let right = side - 1; right > 0; right -= 2, up = !up) {
    if (right === 6) right--;
    for (let i = 0; i < side; i++) {
      const y = up ? side - 1 - i : i;
      for (const x of [right, right - 1]) {
        if (reserved[y * side + x]) continue;
        const value = read(x, y) !== mask(x, y);
        if (bit < total * 8) words[bit >> 3] |= Number(value) << (7 - (bit % 8));
        else if (value) return null;
        bit++;
      }
    }
  }
  return bit === total * 8 + remainder ? words : null;
}

// QR Reed–Solomon parity rejects any block with a nonzero syndrome. It never repairs samples.
const power = new Uint8Array(510), log = new Uint8Array(256);
for (let i = 0, value = 1; i < 255; i++) {
  power[i] = power[i + 255] = value;
  log[value] = i;
  value <<= 1;
  if (value > 255) value ^= 0x11d;
}

function checkedData(stream, { lengths, parity }) {
  const blocks = lengths.map((length) => new Uint8Array(length + parity));
  const bytes = new Uint8Array(stream.length - blocks.length * parity);
  let offset = 0;
  for (let i = 0; i < Math.max(...lengths); i++) {
    for (const [index, block] of blocks.entries()) {
      if (i < lengths[index]) block[i] = stream[offset++];
    }
  }
  for (let i = 0; i < parity; i++) {
    for (const [index, block] of blocks.entries()) block[lengths[index] + i] = stream[offset++];
  }
  offset = 0;
  for (const [index, block] of blocks.entries()) {
    for (let root = 0; root < parity; root++) {
      let syndrome = 0;
      for (const word of block) {
        syndrome = (syndrome ? power[log[syndrome] + root] : 0) ^ word;
      }
      if (syndrome) return null;
    }
    const data = block.subarray(0, lengths[index]);
    bytes.set(data, offset);
    offset += data.length;
  }
  return bytes;
}

function pairingText(bytes) {
  let cursor = 0;
  function take(count) {
    let value = 0;
    if (cursor + count > bytes.length * 8) return NaN;
    for (let i = 0; i < count; i++, cursor++) value = value * 2 + ((bytes[cursor >> 3] >> (7 - cursor % 8)) & 1);
    return value;
  }
  let text = "";
  for (let mode; (mode = take(4)) !== 0;) {
    if (![1, 2, 4].includes(mode)) return null;
    const count = take(mode === 1 ? 10 : mode === 2 ? 9 : 8);
    if (!(count > 0) || text.length + count > maxPairingLength) return null;
    for (let left = count; left > 0;) {
      if (mode === 4) {
        const byte = take(8);
        if (!(byte >= 33 && byte <= 126)) return null;
        text += String.fromCharCode(byte);
        left--;
      } else if (mode === 1) {
        const digits = Math.min(3, left), value = take(digits * 3 + 1);
        if (!(value < 10 ** digits)) return null;
        text += String(value).padStart(digits, "0");
        left -= digits;
      } else {
        const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";
        const value = take(left === 1 ? 6 : 11);
        if (!(value < (left === 1 ? 45 : 2025))) return null;
        if (left > 1) text += alphabet[Math.floor(value / 45)];
        text += alphabet[value % 45];
        left -= 2;
      }
    }
  }
  if (text.length < minPairingLength || take((8 - cursor % 8) % 8) !== 0) return null;
  for (let pad = 0xec; cursor < bytes.length * 8; pad ^= 0xfd) {
    if (take(8) !== pad) return null;
  }
  return text;
}

export function readPairingQR(image) {
  const { width, height } = image;
  const read = binarize(image);
  if (!read) return null;
  function pixel({ x, y }) {
    if (x >= 0 && x < width && y >= 0 && y < height) return read(x, y);
  }
  for (const finders of finderTriplets(findCenters(read, width, height))) {
    for (const layout of layouts) {
      const { side, lengths, parity, remainder } = layout;
      const total = lengths.reduce((sum, length) => sum + length + parity, 0);
      for (const transform of projections(finders, side, pixel)) {
        const sample = (x, y) => pixel(transform(x, y));
        // No extrapolated data when part of the symbol lies outside the frame.
        if (![[0, 0], [side - 1, 0], [0, side - 1], [side - 1, side - 1]]
          .every(([x, y]) => sample(x, y) !== undefined)) continue;
        const structure = reservedModules(sample, layout);
        if (!structure) continue;
        const stream = readWords(sample, side, structure.reserved, structure.mask, total, remainder);
        const data = stream && checkedData(stream, layout);
        const text = data && pairingText(data);
        if (text) return text;
      }
    }
  }
  return null;
}
