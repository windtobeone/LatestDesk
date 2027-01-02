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

let cachedCodecClassPromise = null;
let prewarmedDecoder = null;
let prewarmInFlight = false;

function getVp9CodecClass() {
  if (cachedCodecClassPromise) return cachedCodecClassPromise;
  cachedCodecClassPromise = (async () => {
    const isSIMD = await simd();
    const canThread =
      typeof SharedArrayBuffer !== "undefined" &&
      Boolean(typeof self !== "undefined" && self.crossOriginIsolated);
    return new Promise((resolve, reject) => {
      try {
        window.OGVLoader.loadClass(
          isSIMD ? "OGVDecoderVideoVP9SIMDW" : "OGVDecoderVideoVP9W",
          (videoCodecClass) => {
            window.videoCodecClass = videoCodecClass;
            resolve(videoCodecClass);
          },
          { worker: true, threading: canThread }
        );
      } catch (err) {
        cachedCodecClassPromise = null;
        reject(err);
      }
    });
  })();
  return cachedCodecClassPromise;
}

export function prewarmVp9Decoder() {
  if (prewarmedDecoder || prewarmInFlight) return;
  prewarmInFlight = true;
  getVp9CodecClass()
    .then((videoCodecClass) => videoCodecClass({ videoFormat: {} }))
    .then((decoder) => {
      decoder.init(() => {
        prewarmedDecoder = decoder;
        prewarmInFlight = false;
      });
    })
    .catch(() => {
      prewarmInFlight = false;
    });
}

export async function loadVp9(callback) {
  if (prewarmedDecoder) {
    const ready = prewarmedDecoder;
    prewarmedDecoder = null;
    callback(ready);
    // Replenish a fresh standby VP9 WASM decoder in the background for the next connect/reconnect
    setTimeout(() => prewarmVp9Decoder(), 50);
    return;
  }
  try {
    const videoCodecClass = await getVp9CodecClass();
    const decoder = await videoCodecClass({ videoFormat: {} });
    decoder.init(() => {
      callback(decoder);
    });
  } catch (err) {
    console.error("[codec.js] Failed to initialize VP9 WASM decoder:", err);
    callback(null);
  }
}