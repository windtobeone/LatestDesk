// Browser WebRTC DataChannel transport aligned byte-for-byte with LatestDesk 1.5.5 (`hbb_common::webrtc`).
// Wire contract:
// - SDP envelope: "webrtc://" + Base64(JSON({ type, sdp, ice_policy: "all" }))
// - DataChannel label: "bootstrap" (ordered, reliable, binaryType="arraybuffer")
// - Framing: 1-byte header per SCTP message: FRAG_MORE=1 (more fragments follow), FRAG_END=0 (final fragment)
// - Security: DTLS-encrypted transport; peer signs its DTLS fingerprint in `IdPk.dtls_fingerprint`.

import * as message from "./message.js";
import { getEffectiveOption } from "./custom_config";

export const FRAG_END = 0;
export const FRAG_MORE = 1;
// 16 KiB stays universally below Chrome/Firefox/Safari/webrtc-rs SCTP maxMessageSize limits
export const MAX_FRAGMENT_PAYLOAD = 16384;
const MAX_RECV_MESSAGE = 32 * 1024 * 1024;
const MAX_PENDING_REMOTE_ICE = 64;

const DEFAULT_STUN_URLS = [
  "stun:stun.cloudflare.com:3478",
  "stun:stun.l.google.com:19302",
];

type Waiter = {
  resolve: (value: message.Message) => void;
  reject: (reason: any) => void;
  timer: ReturnType<typeof setTimeout>;
};

function isDebugWebRtc(): boolean {
  return Boolean((globalThis as any).__JL_DEBUG_WS__ || (globalThis as any).__JL_DEBUG_WEBRTC__);
}

function encodeBase64Utf8(str: string): string {
  const bytes = new TextEncoder().encode(str);
  let bin = "";
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin);
}

function decodeBase64Utf8(b64: string): string {
  const bin = atob(b64.replace(/\s+/g, ""));
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    bytes[i] = bin.charCodeAt(i);
  }
  return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}

export function isWebRtcSupported(): boolean {
  if ((globalThis as any).__JL_DISABLE_WEBRTC__ === true) {
    return false;
  }
  return typeof (globalThis as any).RTCPeerConnection !== "undefined";
}

export function stripCandidatesFromSdp(sdp: string): string {
  const lines = sdp.split(/\r?\n/);
  const kept: string[] = [];
  for (const line of lines) {
    if (!line) continue;
    if (line.startsWith("a=candidate:") || line.startsWith("a=end-of-candidates")) {
      continue;
    }
    kept.push(line);
  }
  return kept.join("\r\n") + "\r\n";
}

export function extractDtlsFingerprint(sdp: string): string {
  if (!sdp) return "";
  const lines = sdp.split(/\r?\n/);
  let inApplication = false;
  let mediaFallback = "";
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (line.startsWith("m=")) {
      inApplication = line.startsWith("m=application ");
      continue;
    }
    if (line.startsWith("a=fingerprint:")) {
      const value = line.slice("a=fingerprint:".length).trim();
      if (!inApplication) {
        // Session-level fingerprint takes precedence (matches webrtc.rs get_key_for_sdp)
        return value;
      }
      if (!mediaFallback) {
        mediaFallback = value;
      }
    }
  }
  return mediaFallback;
}

export function encodeWebRtcEndpoint(
  type: "offer" | "answer",
  sdp: string,
  relayOnly: boolean = false
): string {
  const stripped = stripCandidatesFromSdp(sdp);
  const envelope: Record<string, string> = { type, sdp: stripped };
  if (!relayOnly) {
    envelope.ice_policy = "all";
  }
  return "webrtc://" + encodeBase64Utf8(JSON.stringify(envelope));
}

export function decodeWebRtcEndpoint(endpoint: string): {
  type: RTCSdpType;
  sdp: string;
  fingerprint: string;
} {
  if (!endpoint || !endpoint.startsWith("webrtc://")) {
    throw new Error("Invalid WebRTC endpoint prefix");
  }
  const jsonStr = decodeBase64Utf8(endpoint.slice("webrtc://".length));
  const parsed = JSON.parse(jsonStr);
  if (!parsed || typeof parsed.sdp !== "string" || typeof parsed.type !== "string") {
    throw new Error("Malformed WebRTC SDP envelope");
  }
  return {
    type: parsed.type as RTCSdpType,
    sdp: parsed.sdp,
    fingerprint: extractDtlsFingerprint(parsed.sdp),
  };
}

export function fragmentMessage(
  data: Uint8Array,
  maxPayload: number = MAX_FRAGMENT_PAYLOAD
): Uint8Array[] {
  const chunks: Uint8Array[] = [];
  if (data.length === 0) {
    chunks.push(new Uint8Array([FRAG_END]));
    return chunks;
  }
  let offset = 0;
  while (offset < data.length) {
    const end = Math.min(offset + maxPayload, data.length);
    const isLast = end >= data.length;
    const len = end - offset;
    const framed = new Uint8Array(1 + len);
    framed[0] = isLast ? FRAG_END : FRAG_MORE;
    framed.set(data.subarray(offset, end), 1);
    chunks.push(framed);
    offset = end;
  }
  return chunks;
}

export class FragmentReassembler {
  private _parts: Uint8Array[] = [];
  private _totalLen: number = 0;

  push(frame: Uint8Array): Uint8Array | null {
    if (!frame || frame.length === 0) {
      throw new Error("Empty WebRTC DataChannel frame");
    }
    const flag = frame[0];
    if (flag !== FRAG_END && flag !== FRAG_MORE) {
      throw new Error(`Unknown WebRTC fragment flag: ${flag}`);
    }
    const payload = frame.subarray(1);
    if (this._totalLen + payload.length > MAX_RECV_MESSAGE) {
      this.reset();
      throw new Error("WebRTC message exceeds MAX_RECV_MESSAGE");
    }
    if (flag === FRAG_MORE) {
      // Copy slice out of underlying ArrayBuffer so retention stays bounded
      const copy = new Uint8Array(payload.length);
      copy.set(payload);
      this._parts.push(copy);
      this._totalLen += copy.length;
      return null;
    }
    // FRAG_END: fast path when message fit in a single SCTP frame
    if (this._parts.length === 0) {
      return payload;
    }
    const full = new Uint8Array(this._totalLen + payload.length);
    let offset = 0;
    for (const part of this._parts) {
      full.set(part, offset);
      offset += part.length;
    }
    full.set(payload, offset);
    this.reset();
    return full;
  }

  reset() {
    this._parts = [];
    this._totalLen = 0;
  }
}

function isPrivateLanHostname(hostname: string): boolean {
  const h = (hostname || "").trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!h || h === "localhost" || h === "127.0.0.1" || h === "::1") return true;
  if (/^10\./.test(h) || /^192\.168\./.test(h)) return true;
  const m172 = /^172\.(\d{1,3})\./.exec(h);
  if (m172) {
    const second = parseInt(m172[1], 10);
    if (second >= 16 && second <= 31) return true;
  }
  return false;
}

function parseIceServersFromConfig(): RTCIceServer[] {
  const servers: RTCIceServer[] = [];
  let hasStun = false;
  const raw = getEffectiveOption("ice-servers") || getEffectiveOption("turn-servers") || "";
  if (raw) {
    const trimmedRaw = raw.trim().toLowerCase();
    if (trimmedRaw === "none" || trimmedRaw === "[]") {
      return [];
    }
    for (const entry of raw.split(",")) {
      const url = entry.trim();
      if (!url) continue;
      if (/^stuns?:/i.test(url)) {
        hasStun = true;
        servers.push({ urls: url });
      } else if (/^turns?:/i.test(url)) {
        // Support turns://user:pass@host:port or plain turn:host:port
        try {
          const parsed = new URL(url);
          if (parsed.username || parsed.password) {
            const cleanUrl = `${parsed.protocol}${parsed.host}${parsed.pathname}${parsed.search}`;
            servers.push({
              urls: cleanUrl,
              username: decodeURIComponent(parsed.username),
              credential: decodeURIComponent(parsed.password),
            });
          } else {
            servers.push({ urls: url });
          }
        } catch {
          servers.push({ urls: url });
        }
      }
    }
  }
  if (!hasStun) {
    // Pure LAN / private-IP deployments gather host candidates directly in <10ms
    // without stalling on unreachable external STUN servers.
    const pageHost = typeof window !== "undefined" ? window.location?.hostname || "" : "";
    if (!isPrivateLanHostname(pageHost)) {
      servers.unshift({ urls: DEFAULT_STUN_URLS });
    }
  }
  return servers;
}

export default class WebRtcSocket {
  public readonly isWebRtc: boolean = true;
  public bytesReceived: number = 0;
  public sessionKey: string = "";
  public offerEndpoint: string = "";
  public remoteDtlsFingerprint: string = "";

  private _pc: RTCPeerConnection | null = null;
  private _dc: RTCDataChannel | null = null;
  private _status: any = "";
  private _latency: number = 0;
  private _startTs: number = 0;
  private _buf: message.Message[] = [];
  private _waiters: Waiter[] = [];
  private _reassembler = new FragmentReassembler();
  private _remoteDescSet: boolean = false;
  private _pendingRemoteIce: string[] = [];
  private _pendingLocalIce: string[] = [];
  private _onLocalCandidate: ((candidateJson: string) => void) | null = null;
  private _openWaiters: Array<{ resolve: () => void; reject: (err: any) => void }> = [];
  private _closed: boolean = false;

  async prepareOffer(): Promise<{ offerEndpoint: string; sessionKey: string }> {
    this._startTs = Date.now();
    const pc = new RTCPeerConnection({
      iceServers: parseIceServersFromConfig(),
      iceTransportPolicy: "all",
    });
    this._pc = pc;

    const dc = pc.createDataChannel("bootstrap", { ordered: true });
    dc.binaryType = "arraybuffer";
    this._dc = dc;

    dc.onopen = () => {
      if (this._closed) return;
      this._latency = Date.now() - this._startTs;
      this._status = "open";
      if (isDebugWebRtc()) {
        console.info(`[WebRTC] DataChannel "bootstrap" OPEN in ${this._latency}ms`);
      }
      const waiters = this._openWaiters.splice(0, this._openWaiters.length);
      for (const w of waiters) w.resolve();
    };

    dc.onmessage = (ev: MessageEvent) => {
      if (this._closed) return;
      this._handleDcMessage(ev.data);
    };

    dc.onclose = (ev: Event) => {
      const reason = ev || { type: "close" };
      this._status = { type: "close" };
      this._failOpenWaiters(new Error("WebRTC DataChannel closed"));
      this._rejectAllWaiters(reason);
    };

    dc.onerror = (ev: Event) => {
      this._status = ev;
      this._failOpenWaiters(ev);
      this._rejectAllWaiters(ev);
    };

    pc.onicecandidate = (ev: RTCPeerConnectionIceEvent) => {
      if (this._closed || !ev.candidate || !ev.candidate.candidate) return;
      const init: Record<string, any> = {
        candidate: ev.candidate.candidate,
      };
      if (ev.candidate.sdpMid !== null && ev.candidate.sdpMid !== undefined) {
        init.sdpMid = ev.candidate.sdpMid;
      }
      if (ev.candidate.sdpMLineIndex !== null && ev.candidate.sdpMLineIndex !== undefined) {
        init.sdpMLineIndex = ev.candidate.sdpMLineIndex;
      }
      if (ev.candidate.usernameFragment !== null && ev.candidate.usernameFragment !== undefined) {
        init.usernameFragment = ev.candidate.usernameFragment;
      }
      const json = JSON.stringify(init);
      if (this._onLocalCandidate) {
        this._onLocalCandidate(json);
      } else {
        this._pendingLocalIce.push(json);
      }
    };

    pc.onconnectionstatechange = () => {
      if (this._closed || !this._pc) return;
      const state = this._pc.connectionState;
      if (state === "failed" || state === "closed") {
        const err = { type: "close", reason: `WebRTC ${state}` };
        this._status = err;
        this._failOpenWaiters(new Error(`WebRTC connection ${state}`));
        this._rejectAllWaiters(err);
      }
    };

    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);

    const localSdp = pc.localDescription?.sdp || offer.sdp || "";
    const fp = extractDtlsFingerprint(localSdp);
    if (!fp) {
      this.close();
      throw new Error("Local WebRTC offer missing DTLS fingerprint");
    }
    this.sessionKey = fp;
    this.offerEndpoint = encodeWebRtcEndpoint("offer", localSdp, false);
    return {
      offerEndpoint: this.offerEndpoint,
      sessionKey: this.sessionKey,
    };
  }

  setLocalCandidateHandler(cb: (candidateJson: string) => void) {
    this._onLocalCandidate = cb;
    if (this._pendingLocalIce.length > 0) {
      const queued = this._pendingLocalIce.splice(0, this._pendingLocalIce.length);
      for (const c of queued) {
        cb(c);
      }
    }
  }

  async addRemoteCandidate(candidateJson: string): Promise<void> {
    if (this._closed || !candidateJson) return;
    if (!this._remoteDescSet) {
      if (this._pendingRemoteIce.length >= MAX_PENDING_REMOTE_ICE) {
        this._pendingRemoteIce.shift();
      }
      this._pendingRemoteIce.push(candidateJson);
      return;
    }
    await this._applySingleRemoteCandidate(candidateJson);
  }

  private async _applySingleRemoteCandidate(candidateJson: string): Promise<void> {
    if (this._closed || !this._pc) return;
    try {
      const parsed = JSON.parse(candidateJson);
      if (!parsed || typeof parsed.candidate !== "string" || !parsed.candidate) {
        return;
      }
      // webrtc-rs emits `sdpMid: ""` with `sdpMLineIndex: 0`; Chrome rejects empty-string sdpMid
      // against `a=mid:0`, so normalize empty sdpMid to `null` to match by sdpMLineIndex.
      const init: RTCIceCandidateInit = {
        candidate: parsed.candidate,
        sdpMid: parsed.sdpMid ? String(parsed.sdpMid) : null,
        sdpMLineIndex:
          typeof parsed.sdpMLineIndex === "number" ? parsed.sdpMLineIndex : 0,
      };
      if (parsed.usernameFragment) {
        init.usernameFragment = String(parsed.usernameFragment);
      }
      await this._pc.addIceCandidate(init);
    } catch (e) {
      if (isDebugWebRtc()) {
        console.warn("[WebRTC] addIceCandidate ignored:", e);
      }
    }
  }

  async applyAnswerAndWaitOpen(
    answerEndpoint: string,
    timeoutMs: number = 2800
  ): Promise<WebRtcSocket> {
    if (this._closed || !this._pc) {
      throw new Error("WebRTC peer connection is closed");
    }
    const decoded = decodeWebRtcEndpoint(answerEndpoint);
    if (!decoded.fingerprint) {
      throw new Error("Remote WebRTC answer missing DTLS fingerprint");
    }
    this.remoteDtlsFingerprint = decoded.fingerprint;
    await this._pc.setRemoteDescription({
      type: decoded.type,
      sdp: decoded.sdp,
    });
    this._remoteDescSet = true;

    // Drain any ICE candidates that arrived before the SDP answer was applied
    if (this._pendingRemoteIce.length > 0) {
      const queued = this._pendingRemoteIce.splice(0, this._pendingRemoteIce.length);
      for (const c of queued) {
        await this._applySingleRemoteCandidate(c);
      }
    }

    if (this._dc?.readyState === "open") {
      return this;
    }

    await new Promise<void>((resolve, reject) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          reject(new Error("WebRTC DataChannel open timeout"));
        }
      }, timeoutMs);
      this._openWaiters.push({
        resolve: () => {
          if (!settled) {
            settled = true;
            clearTimeout(timer);
            resolve();
          }
        },
        reject: (err: any) => {
          if (!settled) {
            settled = true;
            clearTimeout(timer);
            reject(err);
          }
        },
      });
    });

    return this;
  }

  async isDirectConnection(): Promise<boolean> {
    if (!this._pc || typeof this._pc.getStats !== "function") {
      return true;
    }
    try {
      const stats = await this._pc.getStats();
      let activePair: any = null;
      stats.forEach((report: any) => {
        if (
          report.type === "candidate-pair" &&
          (report.nominated || report.state === "succeeded")
        ) {
          activePair = report;
        }
      });
      if (!activePair) return true;
      const statsMap = stats as any;
      const local = statsMap.get(activePair.localCandidateId);
      const remote = statsMap.get(activePair.remoteCandidateId);
      return local?.candidateType !== "relay" && remote?.candidateType !== "relay";
    } catch {
      return true;
    }
  }

  private _prevStatsSent: number = 0;
  private _prevStatsDiscarded: number = 0;
  private _hasPrevLossStats: boolean = false;

  async getPacketLossRate(): Promise<number | null> {
    if (!this._pc || typeof this._pc.getStats !== "function") {
      return null;
    }
    try {
      const stats = await this._pc.getStats();
      let activePair: any = null;
      stats.forEach((report: any) => {
        if (
          report.type === "candidate-pair" &&
          (report.nominated || report.state === "succeeded")
        ) {
          activePair = report;
        }
      });
      if (!activePair) return null;
      const sent = typeof activePair.packetsSent === "number" ? activePair.packetsSent : null;
      const discarded =
        typeof activePair.packetsDiscardedOnSend === "number"
          ? activePair.packetsDiscardedOnSend
          : 0;
      if (sent === null) return null;
      let rate = 0;
      if (this._hasPrevLossStats) {
        const dSent = Math.max(0, sent - this._prevStatsSent);
        const dLost = Math.max(0, discarded - this._prevStatsDiscarded);
        if (dSent > 0) {
          rate = Math.min(100, (dLost * 100) / dSent);
        }
      }
      this._prevStatsSent = sent;
      this._prevStatsDiscarded = discarded;
      this._hasPrevLossStats = true;
      return rate;
    } catch {
      return null;
    }
  }

  private _handleDcMessage(raw: any) {
    if (!(raw instanceof ArrayBuffer)) return;
    this.bytesReceived += raw.byteLength;
    const frame = new Uint8Array(raw);
    let assembled: Uint8Array | null;
    try {
      assembled = this._reassembler.push(frame);
    } catch (e) {
      console.error("[WebRTC] Fragment reassembly error:", e);
      this.close();
      return;
    }
    if (!assembled) return;
    let parsed: message.Message;
    try {
      parsed = message.Message.decode(assembled);
    } catch (e) {
      console.error("[WebRTC] Message protobuf decode error:", e);
      return;
    }
    if (this._waiters.length > 0) {
      const waiter = this._waiters.shift()!;
      clearTimeout(waiter.timer);
      waiter.resolve(parsed);
    } else {
      this._buf.push(parsed);
    }
  }

  sendMessage(json: message.DeepPartial<message.Message>) {
    if (this._closed || !this._dc || this._dc.readyState !== "open") {
      return;
    }
    const encoded = message.Message.encode(
      message.Message.fromPartial(json)
    ).finish();
    const fragments = fragmentMessage(encoded);
    for (let i = 0; i < fragments.length; i++) {
      this._dc.send(fragments[i] as any);
    }
  }

  // Intentional no-op matching Rust `WebRTCStream::set_key`: DTLS already encrypts the channel.
  setSecretKey(_key: Uint8Array) {}

  latency(): number {
    return this._latency;
  }

  next(timeout = 12000): Promise<message.Message> {
    if (this._buf.length) {
      return Promise.resolve(this._buf.shift()!);
    }
    if (this._status !== "open") {
      return Promise.reject(this._status || { type: "close" });
    }
    return new Promise((resolve, reject) => {
      const waiter: Waiter = {
        resolve,
        reject,
        timer: setTimeout(() => {
          const idx = this._waiters.indexOf(waiter);
          if (idx >= 0) this._waiters.splice(idx, 1);
          reject("Timeout");
        }, timeout),
      };
      this._waiters.push(waiter);
    });
  }

  private _failOpenWaiters(err: any) {
    if (!this._openWaiters.length) return;
    const waiters = this._openWaiters.splice(0, this._openWaiters.length);
    for (const w of waiters) w.reject(err);
  }

  private _rejectAllWaiters(reason: any) {
    if (!this._waiters.length) return;
    const waiters = this._waiters.splice(0, this._waiters.length);
    for (const w of waiters) {
      clearTimeout(w.timer);
      w.reject(reason);
    }
  }

  close() {
    if (this._closed) return;
    this._closed = true;
    this._status = { type: "close" };
    this._onLocalCandidate = null;
    this._pendingLocalIce = [];
    this._pendingRemoteIce = [];
    this._reassembler.reset();
    this._failOpenWaiters(new Error("WebRTC closed"));
    this._rejectAllWaiters({ type: "close" });
    const wasOpen = this._dc?.readyState === "open";
    if (this._dc) {
      try {
        this._dc.onmessage = null;
        this._dc.onopen = null;
        this._dc.onclose = null;
        this._dc.onerror = null;
        this._dc.close();
      } catch {}
      this._dc = null;
    }
    if (this._pc) {
      const pc = this._pc;
      this._pc = null;
      try {
        pc.onicecandidate = null;
        pc.onconnectionstatechange = null;
      } catch {}
      if (wasOpen) {
        // Allow queued Misc.CloseReason + SCTP close frames to flush over UDP before tearing down ICE/DTLS
        setTimeout(() => {
          try {
            pc.close();
          } catch {}
        }, 120);
      } else {
        try {
          pc.close();
        } catch {}
      }
    }
  }
}
