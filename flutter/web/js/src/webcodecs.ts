// WebCodecs hardware-accelerated video decoder for H.264 / H.265 / VP9 / AV1
// Automatically degrades to ogv.js WASM VP9 when Secure Context / VideoDecoder is unavailable.

export type VideoCodecKind = "vp9" | "h264" | "h265" | "av1";

export interface WebCodecsCapabilities {
  available: boolean;
  vp9: boolean;
  h264: boolean;
  h265: boolean;
  av1: boolean;
  codecStrings: Partial<Record<VideoCodecKind, string>>;
}

const CODEC_CANDIDATES: Record<VideoCodecKind, string[]> = {
  h264: ["avc1.640028", "avc1.4D4028", "avc1.42E01F"],
  vp9: ["vp09.00.10.08", "vp09.00.41.08"],
  av1: ["av01.0.04M.08", "av01.0.08M.08"],
  h265: ["hev1.1.6.L93.B0", "hvc1.1.6.L93.B0"],
};

let cachedCapabilities: WebCodecsCapabilities | null = null;
let probePromise: Promise<WebCodecsCapabilities> | null = null;

async function testCodecCandidates(
  candidates: string[]
): Promise<string | undefined> {
  const VD = (globalThis as any).VideoDecoder;
  if (!VD || typeof VD.isConfigSupported !== "function") {
    return undefined;
  }
  for (const codec of candidates) {
    try {
      // Prefer hardware acceleration first, then accept software WebCodecs (still much faster than ogv.js WASM)
      const hw = await VD.isConfigSupported({
        codec,
        optimizeForLatency: true,
        hardwareAcceleration: "prefer-hardware",
      });
      if (hw?.supported) return codec;
      const any = await VD.isConfigSupported({
        codec,
        optimizeForLatency: true,
      });
      if (any?.supported) return codec;
    } catch {
      // Try next candidate
    }
  }
  return undefined;
}

export async function probeWebCodecsCapabilities(): Promise<WebCodecsCapabilities> {
  if (cachedCapabilities) return cachedCapabilities;
  if (probePromise) return probePromise;

  probePromise = (async () => {
    const empty: WebCodecsCapabilities = {
      available: false,
      vp9: false,
      h264: false,
      h265: false,
      av1: false,
      codecStrings: {},
    };
    if (
      typeof (globalThis as any).VideoDecoder === "undefined" ||
      typeof (globalThis as any).EncodedVideoChunk === "undefined"
    ) {
      cachedCapabilities = empty;
      return empty;
    }

    const [h264Str, vp9Str, av1Str, h265Str] = await Promise.all([
      testCodecCandidates(CODEC_CANDIDATES.h264),
      testCodecCandidates(CODEC_CANDIDATES.vp9),
      testCodecCandidates(CODEC_CANDIDATES.av1),
      testCodecCandidates(CODEC_CANDIDATES.h265),
    ]);

    const codecStrings: Partial<Record<VideoCodecKind, string>> = {};
    if (h264Str) codecStrings.h264 = h264Str;
    if (vp9Str) codecStrings.vp9 = vp9Str;
    if (av1Str) codecStrings.av1 = av1Str;
    if (h265Str) codecStrings.h265 = h265Str;

    const caps: WebCodecsCapabilities = {
      available: Boolean(h264Str || vp9Str || av1Str || h265Str),
      h264: Boolean(h264Str),
      vp9: Boolean(vp9Str),
      av1: Boolean(av1Str),
      h265: Boolean(h265Str),
      codecStrings,
    };
    cachedCapabilities = caps;
    if ((globalThis as any).__JL_DEBUG_WEBCODECS__ || (globalThis as any).__JL_DEBUG_WS__) {
      console.info("[WebCodecs] Probed capabilities:", {
        available: caps.available,
        h264: caps.h264,
        vp9: caps.vp9,
        av1: caps.av1,
        h265: caps.h265,
      });
    }
    return caps;
  })();

  return probePromise;
}

export function getCachedWebCodecsCapabilities(): WebCodecsCapabilities | null {
  return cachedCapabilities;
}

/**
 * Inspect Annex-B / VP9 bitstream headers as a secondary guard when `EncodedVideoFrame.key`
 * is unset or omitted by older peers.
 */
export function detectKeyframe(
  codec: VideoCodecKind,
  data: Uint8Array,
  explicitKey?: boolean
): boolean {
  if (explicitKey === true) return true;
  if (!data || data.length < 4) return false;

  if (codec === "h264") {
    for (let i = 0; i < data.length - 4; i++) {
      if (data[i] === 0 && data[i + 1] === 0) {
        let nalIdx = -1;
        if (data[i + 2] === 1) {
          nalIdx = i + 3;
        } else if (data[i + 2] === 0 && data[i + 3] === 1 && i + 4 < data.length) {
          nalIdx = i + 4;
        }
        if (nalIdx >= 0) {
          const nalType = data[nalIdx] & 0x1f;
          // 5 = IDR slice, 7 = SPS
          if (nalType === 5 || nalType === 7) return true;
          i = nalIdx;
        }
      }
    }
    return false;
  }

  if (codec === "h265") {
    for (let i = 0; i < data.length - 4; i++) {
      if (data[i] === 0 && data[i + 1] === 0) {
        let nalIdx = -1;
        if (data[i + 2] === 1) {
          nalIdx = i + 3;
        } else if (data[i + 2] === 0 && data[i + 3] === 1 && i + 4 < data.length) {
          nalIdx = i + 4;
        }
        if (nalIdx >= 0) {
          const nalType = (data[nalIdx] >> 1) & 0x3f;
          // 19/20 = IDR, 32 = VPS, 33 = SPS
          if (nalType === 19 || nalType === 20 || nalType === 32 || nalType === 33) {
            return true;
          }
          i = nalIdx;
        }
      }
    }
    return false;
  }

  if (codec === "vp9") {
    const b0 = data[0];
    const frameMarker = (b0 >> 6) & 0x03;
    if (frameMarker !== 2) return false;
    const profileLow = (b0 >> 5) & 0x01;
    const profileHigh = (b0 >> 4) & 0x01;
    const profile = (profileHigh << 1) | profileLow;
    if (profile === 3) {
      // 1 reserved bit after profile
      const showExisting = (b0 >> 2) & 0x01;
      if (showExisting) return false;
      const frameType = (b0 >> 1) & 0x01;
      return frameType === 0;
    }
    const showExisting = (b0 >> 3) & 0x01;
    if (showExisting) return false;
    const frameType = (b0 >> 2) & 0x01;
    return frameType === 0;
  }

  return false;
}

export class WebCodecsVideoDecoder {
  private _decoder: any = null;
  private _codec: VideoCodecKind | null = null;
  private _waitingForKey: boolean = true;
  private _errorCount: number = 0;
  private _lastKeyRequestTs: number = 0;
  private _timestampCounter: number = 0;
  private _submitTimes: Map<number, number> = new Map();
  private _closed: boolean = false;
  private _onFrame: (frame: any, codec: VideoCodecKind, decodeMs?: number) => void;
  private _onNeedKeyFrame: () => void;
  private _onFatalFallback: (codec: VideoCodecKind) => void;

  constructor(
    onFrame: (frame: any, codec: VideoCodecKind, decodeMs?: number) => void,
    onNeedKeyFrame: () => void,
    onFatalFallback: (codec: VideoCodecKind) => void
  ) {
    this._onFrame = onFrame;
    this._onNeedKeyFrame = onNeedKeyFrame;
    this._onFatalFallback = onFatalFallback;
  }

  public isCodecSupported(codec: VideoCodecKind): boolean {
    const caps = cachedCapabilities;
    return Boolean(caps?.available && caps.codecStrings[codec]);
  }

  private _requestKeyFrameThrottled() {
    const now = Date.now();
    if (now - this._lastKeyRequestTs > 500) {
      this._lastKeyRequestTs = now;
      this._onNeedKeyFrame();
    }
  }

  private _configure(codec: VideoCodecKind): boolean {
    const caps = cachedCapabilities;
    const codecString = caps?.codecStrings[codec];
    if (!caps?.available || !codecString) return false;

    this._disposeDecoder();
    const VD = (globalThis as any).VideoDecoder;
    try {
      const targetCodec = codec;
      const dec = new VD({
        output: (videoFrame: any) => {
          if (this._closed) {
            try {
              videoFrame.close();
            } catch {}
            return;
          }
          this._errorCount = 0;
          let decodeMs: number | undefined;
          const frameTs = typeof videoFrame?.timestamp === "number" ? videoFrame.timestamp : undefined;
          if (frameTs !== undefined) {
            const submittedAt = this._submitTimes.get(frameTs);
            if (submittedAt !== undefined) {
              this._submitTimes.delete(frameTs);
              const dt = performance.now() - submittedAt;
              if (dt >= 0 && dt < 5000) {
                decodeMs = dt;
              }
            }
          }
          try {
            this._onFrame(videoFrame, targetCodec, decodeMs);
          } finally {
            try {
              videoFrame.close();
            } catch {}
          }
        },
        error: (err: any) => {
          console.warn(`[WebCodecs] ${targetCodec} decode error:`, err);
          this._handleDecodeFailure(targetCodec);
        },
      });

      const config: any = {
        codec: codecString,
        optimizeForLatency: true,
        hardwareAcceleration: "prefer-hardware",
      };
      // Note: Do NOT pass `description` for H.264/H.265 so WebCodecs consumes inline Annex-B SPS/PPS directly.
      dec.configure(config);
      this._decoder = dec;
      this._codec = codec;
      this._waitingForKey = true;
      return true;
    } catch (e) {
      console.warn(`[WebCodecs] configure(${codecString}) failed:`, e);
      this._handleDecodeFailure(codec);
      return false;
    }
  }

  private _handleDecodeFailure(codec: VideoCodecKind) {
    this._disposeDecoder();
    this._waitingForKey = true;
    this._errorCount += 1;
    if (this._errorCount >= 3) {
      console.warn(
        `[WebCodecs] ${codec} failed ${this._errorCount} times, falling back to WASM VP9`
      );
      this._onFatalFallback(codec);
      return;
    }
    this._requestKeyFrameThrottled();
  }

  public decode(
    codec: VideoCodecKind,
    data: Uint8Array,
    explicitKey?: boolean,
    timestampUs?: number
  ): boolean {
    if (this._closed || !data || data.length === 0) return false;
    if (!this.isCodecSupported(codec)) return false;

    if (!this._decoder || this._codec !== codec || this._decoder.state === "closed") {
      if (!this._configure(codec)) return false;
    }

    const isKey = detectKeyframe(codec, data, explicitKey);
    if (this._waitingForKey) {
      if (!isKey) {
        this._requestKeyFrameThrottled();
        return true; // Handled (waiting for keyframe)
      }
      this._waitingForKey = false;
    }

    // Backpressure: if hardware decoder queue builds up, drop non-key delta frames and ask for fresh keyframe
    if (this._decoder.decodeQueueSize > 4 && !isKey) {
      this._waitingForKey = true;
      this._requestKeyFrameThrottled();
      return true;
    }

    try {
      const EVC = (globalThis as any).EncodedVideoChunk;
      const ts =
        typeof timestampUs === "number" && timestampUs > 0
          ? timestampUs
          : (this._timestampCounter += 16667);
      if (this._submitTimes.size >= 64) {
        const oldest = this._submitTimes.keys().next().value;
        if (oldest !== undefined) this._submitTimes.delete(oldest);
      }
      this._submitTimes.set(ts, performance.now());
      const chunk = new EVC({
        type: isKey ? "key" : "delta",
        timestamp: ts,
        data,
      });
      this._decoder.decode(chunk);
      return true;
    } catch (e) {
      console.warn(`[WebCodecs] decode(${codec}) threw:`, e);
      this._handleDecodeFailure(codec);
      return false;
    }
  }

  public reset() {
    this._disposeDecoder();
    this._waitingForKey = true;
    this._errorCount = 0;
  }

  private _disposeDecoder() {
    this._submitTimes.clear();
    if (this._decoder) {
      try {
        if (this._decoder.state !== "closed") {
          this._decoder.close();
        }
      } catch {}
      this._decoder = null;
    }
  }

  public close() {
    this._closed = true;
    this._disposeDecoder();
  }
}

