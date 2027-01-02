// example: https://github.com/rgov/js-theora-decoder/blob/main/index.html
// https://github.com/brion/ogv.js/releases, yarn add has no simd
// dev: copy decoder files from node/ogv/dist/* to project dir
// dist: .... to dist
/*
  OGVDemuxerOggW: 'ogv-demuxer-ogg-wasm.js',
  OGVDemuxerWebMW: 'ogv-demuxer-webm-wasm.js',
  OGVDecoderAudioOpusW: 'ogv-decoder-audio-opus-wasm.js',
  OGVDecoderAudioVorbisW: 'ogv-decoder-audio-vorbis-wasm.js',
  OGVDecoderVideoTheoraW: 'ogv-decoder-video-theora-wasm.js',
  OGVDecoderVideoVP8W: 'ogv-decoder-video-vp8-wasm.js',
  OGVDecoderVideoVP8MTW: 'ogv-decoder-video-vp8-mt-wasm.js',
  OGVDecoderVideoVP9W: 'ogv-decoder-video-vp9-wasm.js',
  OGVDecoderVideoVP9SIMDW: 'ogv-decoder-video-vp9-simd-wasm.js',
  OGVDecoderVideoVP9MTW: 'ogv-decoder-video-vp9-mt-wasm.js',
  OGVDecoderVideoVP9SIMDMTW: 'ogv-decoder-video-vp9-simd-mt-wasm.js',
  OGVDecoderVideoAV1W: 'ogv-decoder-video-av1-wasm.js',
  OGVDecoderVideoAV1SIMDW: 'ogv-decoder-video-av1-simd-wasm.js',
  OGVDecoderVideoAV1MTW: 'ogv-decoder-video-av1-mt-wasm.js',
  OGVDecoderVideoAV1SIMDMTW: 'ogv-decoder-video-av1-simd-mt-wasm.js',
*/
import { simd } from "wasm-feature-detect";

let cachedSimdPromise = null;
let prewarmedDecoder = null;
let prewarmPromise = null;

function detectSimdCached() {
  if (!cachedSimdPromise) {
    cachedSimdPromise = simd().catch(() => false);
  }
  return cachedSimdPromise;
}

// IMPORTANT: Never cache the `videoCodecClass` returned by `OGVLoader.loadClass(..., { worker: true })`!
// Inside ogv.js (`OGVLoaderWeb.workerProxy`), each `loadClass` call creates ONE dedicated Web Worker
// and closes over it inside `videoCodecClass`; reusing that factory across connections or prewarm
// either overwrites an active decoder's `this.target` mid-stream or posts into a terminated Worker.
async function createFreshVp9Decoder() {
  const isSIMD = await detectSimdCached();
  const canThread =
    typeof SharedArrayBuffer !== "undefined" &&
    Boolean(typeof self !== "undefined" && self.crossOriginIsolated);
  return new Promise((resolve, reject) => {
    try {
      window.OGVLoader.loadClass(
        isSIMD ? "OGVDecoderVideoVP9SIMDW" : "OGVDecoderVideoVP9W",
        (videoCodecClass) => {
          window.videoCodecClass = videoCodecClass;
          Promise.resolve(videoCodecClass({ videoFormat: {} }))
            .then((decoder) => {
              decoder.init(() => {
                resolve(decoder);
              });
            })
            .catch(reject);
        },
        { worker: true, threading: canThread }
      );
    } catch (err) {
      reject(err);
    }
  });
}

export function prewarmVp9Decoder() {
  if (prewarmedDecoder || prewarmPromise) return;
  const p = createFreshVp9Decoder()
    .then((decoder) => {
      if (prewarmPromise === p) {
        prewarmedDecoder = decoder;
        prewarmPromise = null;
      }
      return decoder;
    })
    .catch((err) => {
      if (prewarmPromise === p) {
        prewarmPromise = null;
      }
      throw err;
    });
  prewarmPromise = p;
  p.catch(() => {});
}

export async function loadVp9(callback) {
  if (prewarmedDecoder) {
    const ready = prewarmedDecoder;
    prewarmedDecoder = null;
    callback(ready);
    return;
  }
  if (prewarmPromise) {
    // Adopt the in-flight prewarm Worker instead of compiling a duplicate 1.5MB WASM module
    const inFlight = prewarmPromise;
    prewarmPromise = null;
    try {
      const ready = await inFlight;
      if (prewarmedDecoder === ready) {
        prewarmedDecoder = null;
      }
      callback(ready);
      return;
    } catch {
      // Fall through to fresh creation below
    }
  }
  try {
    const decoder = await createFreshVp9Decoder();
    callback(decoder);
  } catch (err) {
    console.error("[codec.js] Failed to initialize VP9 WASM decoder:", err);
    callback(null);
  }
}