import { pairingLink } from "./companion.mjs";
import { readPairingQR } from "./pairing-qr.mjs";

async function nativeScanner() {
  try {
    if ((await globalThis.BarcodeDetector?.getSupportedFormats())?.includes("qr_code")) {
      return new globalThis.BarcodeDetector({ formats: ["qr_code"] });
    }
  } catch {
    // A browser can expose BarcodeDetector without a working QR backend.
  }
  return null;
}

export function bindCamera({ start, stop, video, onValue, onError }) {
  const scope = new URL("./", location.href);
  const interrupted = "Scanning was interrupted. Try again or paste a pairing link.";
  let run = 0;
  let stream;
  let frame;
  let canvas;

  function scanPixels() {
    if (!canvas) {
      canvas = document.createElement("canvas");
      canvas.width = canvas.height = 480;
    }
    const context = canvas.getContext("2d", { willReadFrequently: true });
    if (!context) throw new Error("camera canvas unavailable");
    const { videoWidth, videoHeight } = video;
    const side = Math.min(videoWidth, videoHeight);
    context.drawImage(video, (videoWidth - side) / 2, (videoHeight - side) / 2,
      side, side, 0, 0, canvas.width, canvas.height);
    return readPairingQR(context.getImageData(0, 0, canvas.width, canvas.height));
  }

  function valid(value) {
    try {
      pairingLink(value, scope).secret.fill(0);
      return true;
    } catch {
      return false;
    }
  }

  function close() {
    ++run;
    cancelAnimationFrame(frame);
    stream?.getTracks().forEach((track) => track.stop());
    stream = null;
    video.srcObject = null;
    if (canvas) canvas.width = canvas.height = 0;
    canvas = null;
    video.hidden = stop.hidden = true;
    start.disabled = false;
  }

  start.onclick = async () => {
    if (start.disabled) return;
    if (!navigator.mediaDevices?.getUserMedia) {
      onError("In-app scanning is unavailable. Use your iPhone Camera to copy the pairing link, then paste it here.");
      return;
    }
    const current = ++run;
    start.disabled = true;
    stop.hidden = false;
    onError("");
    try {
      const feed = await navigator.mediaDevices.getUserMedia({ video: { facingMode: { ideal: "environment" } } });
      if (current !== run) {
        feed.getTracks().forEach((track) => track.stop());
        return;
      }
      stream = feed;
      video.srcObject = stream;
      video.hidden = false;
      for (const track of stream.getTracks()) track.addEventListener("ended", () => {
        if (current !== run) return;
        close();
        onError(interrupted);
      }, { once: true });
      await video.play();
      if (current !== run) return;
      let detector = await nativeScanner();
      let previous = -Infinity;
      async function scan(timestamp) {
        if (current !== run) return;
        if (timestamp - previous < 160 || video.readyState < 2 || !video.videoWidth || !video.videoHeight) {
          frame = requestAnimationFrame(scan);
          return;
        }
        previous = timestamp;
        try {
          let value;
          if (detector) {
            try {
              value = (await detector.detect(video)).find(({ rawValue }) => valid(rawValue))?.rawValue;
            } catch {
              detector = null;
            }
          }
          if (current !== run) return;
          if (!detector) value = scanPixels();
          if (value && valid(value)) {
            close();
            onValue(value);
            return;
          }
          frame = requestAnimationFrame(scan);
        } catch {
          close();
          onError(interrupted);
        }
      }
      if (current === run) frame = requestAnimationFrame(scan);
    } catch {
      if (current !== run) return;
      close();
      onError("Camera access is unavailable. Check your iPhone settings or paste a pairing link.");
    }
  };
  stop.onclick = close;
  return close;
}
