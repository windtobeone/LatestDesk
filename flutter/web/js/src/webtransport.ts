import Websock from "./websock";
import * as message from "./message.js";
import * as rendezvous from "./rendezvous.js";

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

  public status(): string {
    return this._status;
  }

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
  }

  public isUsingFallback(): boolean {
    return this._usingFallback;
  }

  async open(timeoutMs: number = 12000): Promise<WebTransportSocket> {
    if (typeof (globalThis as any).WebTransport === 'undefined') {
      console.warn("⚠️ [WebTransport] Browser does not support WebTransport API. Falling back to WebSocket (0ms)...");
      return this._initFallback();
    }

    try {
      console.log(`🚀 [WebTransport] Connecting to HTTP/3 endpoint: ${this._uri}`);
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
      console.log(`🎉🎉🎉 [WebTransport] Connected successfully over HTTP/3 UDP in ${this._latency}ms!`);

      const bidiStream = await this._wt.createBidirectionalStream();
      this._writer = bidiStream.writable.getWriter();
      this._reader = bidiStream.readable.getReader();

      this._startReadLoop();

      this._eventHandlers.open();
      return this;

    } catch (err) {
      console.warn(`⚠️ [WebTransport] Handshake failed (${err}). Triggering 0ms WebSocket fallback...`);
      return this._initFallback();
    }
  }

  private async _initFallback(): Promise<WebTransportSocket> {
    this._usingFallback = true;
    this._fallbackWs = new Websock(this._wsUri, this._isRendezvous);
    
    this._fallbackWs.on("open", () => this._eventHandlers.open());
    this._fallbackWs.on("message", (msg: any) => this._eventHandlers.message(msg));
    this._fallbackWs.on("close", () => this._eventHandlers.close());
    this._fallbackWs.on("error", (err: any) => this._eventHandlers.error(err));

    await this._fallbackWs.open();
    return this;
  }

  private async _startReadLoop() {
    try {
      while (this._reader) {
        const { value, done } = await this._reader.read();
        if (done) break;
        if (value) {
          this.bytesReceived += value.length;
          this._eventHandlers.message(value);
        }
      }
    } catch (e) {
      console.error("❌ [WebTransport] Read loop error:", e);
      this._eventHandlers.error(e);
    } finally {
      this._eventHandlers.close();
    }
  }

  setSecretKey(key: Uint8Array) {
    if (this._fallbackWs) {
      this._fallbackWs.setSecretKey(key);
    }
  }

  async sendMessage(json: message.DeepPartial<message.Message>) {
    if (this._fallbackWs) {
      return this._fallbackWs.sendMessage(json);
    }
    const data = message.Message.encode(message.Message.fromPartial(json)).finish();
    if (this._writer) {
      await this._writer.write(data);
    }
  }

  async sendRendezvous(data: rendezvous.DeepPartial<rendezvous.RendezvousMessage>) {
    if (this._fallbackWs) {
      return this._fallbackWs.sendRendezvous(data);
    }
    const payload = rendezvous.RendezvousMessage.encode(rendezvous.RendezvousMessage.fromPartial(data)).finish();
    if (this._writer) {
      await this._writer.write(payload);
    }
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
