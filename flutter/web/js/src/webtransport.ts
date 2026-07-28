import Websock from "./websock";
import * as message from "./message.js";
import * as rendezvous from "./rendezvous.js";
import * as globals from "./globals";

type Keys = "message" | "open" | "close" | "error";

// 13-day W3C ECDSA P-256 certificate SHA-256 fingerprint for self-signed WebTransport
const DEFAULT_CERT_HASH = new Uint8Array([
  0x6a, 0x72, 0x86, 0x6a, 0x5f, 0x4b, 0xf3, 0xcc, 0x5d, 0x56, 0x69, 0xff, 0x9b, 0x1f, 0xa1, 0x16,
  0x54, 0xdd, 0xf0, 0x0b, 0x8f, 0x9b, 0xf9, 0x08, 0xd6, 0x3b, 0xb1, 0xa5, 0x47, 0x57, 0x17, 0x9f
]);

export function getWebTransportUri(wsUri: string): string {
  try {
    const url = new URL(wsUri.replace(/^wss?:/, 'http:'));
    return `https://${url.hostname}:4433/v1`;
  } catch (e) {
    const host = wsUri.split('//')[1]?.split('/')[0]?.split(':')[0] || '192.168.201.131';
    return `https://${host}:4433/v1`;
  }
}

export default class WebTransportSocket {
  private _wt: any = null;
  private _fallbackWs: Websock | null = null;
  private _writer: any = null;
  private _reader: any = null;
  private _eventHandlers: { [key in Keys]: Function };
  private _isRendezvous: boolean;
  private _status: string = "";
  private _latency: number = 0;
  private _uri: string;
  private _wsUri: string;
  public bytesReceived: number = 0;
  private _usingFallback: boolean = false;
  private _buf: (rendezvous.RendezvousMessage | message.Message)[] = [];
  private _secretKey: [Uint8Array, number, number] | undefined;

  constructor(wsUri: string, isRendezvous: boolean = true) {
    this._eventHandlers = {
      message: (_: any) => {},
      open: () => {},
      close: () => {},
      error: () => {},
    };
    this._wsUri = wsUri;
    this._uri = getWebTransportUri(wsUri);
    this._isRendezvous = isRendezvous;
    this._latency = new Date().getTime();
    this._buf = [];
    console.log(`🔍 [RUSTDESK-WT] Socket Created | Target WS: ${wsUri} | Target WT: ${this._uri} | isRendezvous: ${isRendezvous}`);
  }

  public status(): string {
    return this._status;
  }

  public isUsingFallback(): boolean {
    return this._usingFallback;
  }

  async open(timeoutMs: number = 12000): Promise<WebTransportSocket> {
    // Rendezvous signals (hbbs) go over WebSocket (21118). Relay audio/video data (hbbr) goes over HTTP/3 WebTransport (4433) with 0ms WebSocket fallback (21119).
    if (this._isRendezvous) {
      console.log(`ℹ️ [RUSTDESK-WT] Rendezvous signal socket -> Routing via WebSocket fallback to hbbs signal server (21118)...`);
      return this._initFallback();
    }

    if (typeof (globalThis as any).WebTransport === 'undefined') {
      console.warn("⚠️ [RUSTDESK-WT] Browser does not support WebTransport API. Falling back to WebSocket (0ms)...");
      return this._initFallback();
    }

    try {
      console.log(`🚀 [RUSTDESK-WT] Connecting Relay data engine to HTTP/3 endpoint: ${this._uri}`);
      const options: any = {
        serverCertificateHashes: [{
          algorithm: "sha-256",
          value: DEFAULT_CERT_HASH
        }]
      };

      const WT = (globalThis as any).WebTransport;
      this._wt = new WT(this._uri, options);

      const readyPromise = this._wt.ready;
      const timeoutPromise = new Promise((_, reject) => {
        setTimeout(() => reject(new Error("WebTransport connect timeout")), timeoutMs);
      });

      await Promise.race([readyPromise, timeoutPromise]);

      this._latency = new Date().getTime() - this._latency;
      this._status = "open";
      console.log(`🎉🎉🎉 [RUSTDESK-WT] Relay connected successfully over HTTP/3 UDP in ${this._latency}ms!`);

      const bidiStream = await this._wt.createBidirectionalStream();
      this._writer = bidiStream.writable.getWriter();
      this._reader = bidiStream.readable.getReader();

      this._startReadLoop();

      this._eventHandlers.open();
      return this;

    } catch (err) {
      console.warn(`⚠️ [RUSTDESK-WT] QUIC WebTransport handshake failed (${err}). Triggering 0ms WebSocket fallback...`);
      return this._initFallback();
    }
  }

  private async _initFallback(): Promise<WebTransportSocket> {
    if (this._usingFallback) return this;
    this._usingFallback = true;
    console.log(`🔄 [RUSTDESK-WT] Dual-Track Fallback Activated -> Switching to WebSocket: ${this._wsUri} (isRendezvous: ${this._isRendezvous})`);
    
    // Clean up any failed QUIC handles
    if (this._wt) {
      try { this._wt.close(); } catch (e) {}
      this._wt = null;
    }

    this._fallbackWs = new Websock(this._wsUri, this._isRendezvous);
    if (this._secretKey) {
      this._fallbackWs.setSecretKey(this._secretKey[0]);
    }
    
    this._fallbackWs.on("open", () => {
      console.log(`🎉 [RUSTDESK-WT] Fallback WebSocket OPENED | URI: ${this._wsUri}`);
      this._status = "open";
      this._eventHandlers.open();
    });
    this._fallbackWs.on("message", (msg: any) => {
      console.log(`📥 [RUSTDESK-WT] Fallback WebSocket MESSAGE received:`, msg);
      this._eventHandlers.message(msg);
    });
    this._fallbackWs.on("close", (err: any) => {
      console.warn(`🔒 [RUSTDESK-WT] Fallback WebSocket CLOSED:`, err);
      this._eventHandlers.close(err);
    });
    this._fallbackWs.on("error", (err: any) => {
      console.error(`❌ [RUSTDESK-WT] Fallback WebSocket ERROR:`, err);
      this._eventHandlers.error(err);
    });

    await this._fallbackWs.open();
    return this;
  }

  private async _startReadLoop() {
    try {
      console.log(`🔄 [RUSTDESK-WT] WebTransport Read Loop started.`);
      while (this._reader) {
        const { value, done } = await this._reader.read();
        if (done) {
          console.log(`🔒 [RUSTDESK-WT] WebTransport Stream done.`);
          break;
        }
        if (value) {
          this.bytesReceived += value.length;
          this._recv_message_bytes(new Uint8Array(value));
          this._eventHandlers.message(value);
        }
      }
    } catch (e) {
      console.warn("⚠️ [RUSTDESK-WT] WebTransport Stream read interrupted, triggering dual-track WebSocket fallback:", e);
      if (!this._usingFallback) {
        this._initFallback();
      }
    }
  }

  private _recv_message_bytes(bytes: Uint8Array) {
    let payload = bytes;
    const k = this._secretKey;
    if (k) {
      k[2] += 1;
      payload = globals.decrypt(payload, k[2], k[0]);
    }
    try {
      const parsed = this._isRendezvous
        ? this.parseRendezvous(payload)
        : this.parseMessage(payload);
      console.log(`📥 [RUSTDESK-WT] Received WebTransport packet | size: ${bytes.length} bytes | parsed:`, parsed);
      this._buf.push(parsed);
    } catch (e) {
      console.error("❌ [RUSTDESK-WT] Error parsing protobuf payload:", e);
    }
  }

  parseMessage(data: Uint8Array) {
    return message.Message.decode(data);
  }

  parseRendezvous(data: Uint8Array) {
    return rendezvous.RendezvousMessage.decode(data);
  }

  setSecretKey(key: Uint8Array) {
    console.log("🔑 [RUSTDESK-WT] Secret Key set.");
    this._secretKey = [key, 0, 0];
    if (this._fallbackWs) {
      this._fallbackWs.setSecretKey(key);
    }
  }

  async sendMessage(json: message.DeepPartial<message.Message>) {
    console.log(`📤 [RUSTDESK-WT] sendMessage | usingFallback: ${this._usingFallback} | payload:`, json);
    if (this._usingFallback || !this._writer) {
      if (!this._usingFallback) {
        await this._initFallback();
      }
      return this._fallbackWs?.sendMessage(json);
    }
    try {
      let data = message.Message.encode(message.Message.fromPartial(json)).finish();
      const k = this._secretKey;
      if (k) {
        k[1] += 1;
        data = globals.encrypt(data, k[1], k[0]);
      }
      await this._writer.write(data);
    } catch (err) {
      console.warn("⚠️ [RUSTDESK-WT] sendMessage write failed over QUIC, switching to WebSocket fallback:", err);
      await this._initFallback();
      return this._fallbackWs?.sendMessage(json);
    }
  }

  async sendRendezvous(data: rendezvous.DeepPartial<rendezvous.RendezvousMessage>) {
    console.log(`📤 [RUSTDESK-WT] sendRendezvous | usingFallback: ${this._usingFallback} | payload:`, data);
    if (this._usingFallback || !this._writer) {
      if (!this._usingFallback) {
        await this._initFallback();
      }
      return this._fallbackWs?.sendRendezvous(data);
    }
    try {
      const payload = rendezvous.RendezvousMessage.encode(rendezvous.RendezvousMessage.fromPartial(data)).finish();
      await this._writer.write(payload);
    } catch (err) {
      console.warn("⚠️ [RUSTDESK-WT] sendRendezvous write failed over QUIC, switching to WebSocket fallback:", err);
      await this._initFallback();
      return this._fallbackWs?.sendRendezvous(data);
    }
  }

  async next(timeout = 12000): Promise<rendezvous.RendezvousMessage | message.Message> {
    if (this._usingFallback && this._fallbackWs) {
      return this._fallbackWs.next(timeout);
    }

    const func = (
      resolve: (value: rendezvous.RendezvousMessage | message.Message) => void,
      reject: (reason: any) => void,
      tm0: number
    ) => {
      if (this._buf.length) {
        const item = this._buf.shift()!;
        console.log(`📥 [RUSTDESK-WT] next() dequeued message:`, item);
        resolve(item);
      } else {
        if (this._usingFallback && this._fallbackWs) {
          this._fallbackWs.next(timeout).then(resolve).catch(reject);
          return;
        }
        if (this._status !== "open") {
          reject(this._status || "Connection closed");
          return;
        }
        if (new Date().getTime() > tm0 + timeout) {
          reject("Timeout");
        } else {
          setTimeout(() => func(resolve, reject, tm0), 1);
        }
      }
    };

    return new Promise((resolve, reject) => {
      func(resolve, reject, new Date().getTime());
    });
  }

  latency(): number {
    if (this._fallbackWs) {
      return this._fallbackWs.latency();
    }
    return this._latency;
  }

  off(evt: Keys) {
    this._eventHandlers[evt] = () => {};
    if (this._fallbackWs) {
      this._fallbackWs.off(evt);
    }
  }

  on(evt: Keys, handler: Function) {
    this._eventHandlers[evt] = handler;
    if (this._fallbackWs) {
      this._fallbackWs.on(evt, handler);
    }
  }

  close() {
    console.log(`🔒 [RUSTDESK-WT] WebTransportSocket close() called.`);
    this._status = "";
    if (this._fallbackWs) {
      this._fallbackWs.close();
      return;
    }
    if (this._wt) {
      try {
        this._wt.close();
      } catch (e) {}
      this._wt = null;
    }
  }
}
