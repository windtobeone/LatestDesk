import Websock from "./websock";
import * as message from "./message.js";
import * as rendezvous from "./rendezvous.js";
import * as globals from "./globals";

type Keys = "message" | "open" | "close" | "error";
type MsgItem = rendezvous.RendezvousMessage | message.Message;
type Waiter = {
  resolve: (value: MsgItem) => void;
  reject: (reason: any) => void;
  timer: ReturnType<typeof setTimeout>;
};

function isDebugWs(): boolean {
  return Boolean((globalThis as any).__JL_DEBUG_WS__);
}

// 13-day W3C ECDSA P-256 certificate SHA-256 fingerprint for opt-in self-signed WebTransport
const DEFAULT_CERT_HASH = new Uint8Array([
  0x6a, 0x72, 0x86, 0x6a, 0x5f, 0x4b, 0xf3, 0xcc, 0x5d, 0x56, 0x69, 0xff, 0x9b, 0x1f, 0xa1, 0x16,
  0x54, 0xdd, 0xf0, 0x0b, 0x8f, 0x9b, 0xf9, 0x08, 0xd6, 0x3b, 0xb1, 0xa5, 0x47, 0x57, 0x17, 0x9f,
]);

export function getWebTransportUri(wsUri: string): string {
  try {
    const url = new URL(wsUri.replace(/^wss?:/, "http:"));
    return `https://${url.hostname}:4433/v1`;
  } catch {
    const host = wsUri.split("//")[1]?.split("/")[0]?.split(":")[0] || "127.0.0.1";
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
  private _buf: MsgItem[] = [];
  private _waiters: Waiter[] = [];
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
    this._waiters = [];
  }

  public status(): string {
    return this._status;
  }

  public isUsingFallback(): boolean {
    return this._usingFallback;
  }

  private _rejectAllWaiters(reason: any) {
    if (!this._waiters.length) return;
    const waiters = this._waiters.splice(0, this._waiters.length);
    for (const w of waiters) {
      clearTimeout(w.timer);
      w.reject(reason);
    }
  }

  async open(timeoutMs: number = 1500): Promise<WebTransportSocket> {
    // Rendezvous signals always use WebSocket (21118 / /ws/id).
    // WebTransport relay is opt-in (window.__JL_ENABLE_WT__) until server HTTP/3 bidi bridge is enabled;
    // default to 0ms WebSocket relay (21119 / /ws/relay) to avoid 1500ms connect stall.
    const enableWt =
      Boolean((globalThis as any).__JL_ENABLE_WT__) &&
      typeof (globalThis as any).WebTransport !== "undefined";
    if (this._isRendezvous || !enableWt) {
      return this._initFallback();
    }

    try {
      const options: any = {
        serverCertificateHashes: [
          {
            algorithm: "sha-256",
            value: DEFAULT_CERT_HASH,
          },
        ],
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

      const bidiStream = await this._wt.createBidirectionalStream();
      this._writer = bidiStream.writable.getWriter();
      this._reader = bidiStream.readable.getReader();

      this._startReadLoop();
      this._eventHandlers.open();
      return this;
    } catch (err) {
      console.warn("[WT] handshake failed, falling back to WebSocket:", err);
      return this._initFallback();
    }
  }

  private async _initFallback(): Promise<WebTransportSocket> {
    if (this._usingFallback) return this;
    this._usingFallback = true;

    if (this._wt) {
      try {
        this._wt.close();
      } catch {}
      this._wt = null;
    }

    this._fallbackWs = new Websock(this._wsUri, this._isRendezvous);
    if (this._secretKey) {
      this._fallbackWs.setSecretKey(this._secretKey[0]);
    }

    this._fallbackWs.on("open", () => {
      this._status = "open";
      this._eventHandlers.open();
    });
    this._fallbackWs.on("message", (msg: any) => {
      this._eventHandlers.message(msg);
    });
    this._fallbackWs.on("close", (err: any) => {
      this._status = "";
      this._rejectAllWaiters(err);
      this._eventHandlers.close(err);
    });
    this._fallbackWs.on("error", (err: any) => {
      this._rejectAllWaiters(err);
      this._eventHandlers.error(err);
    });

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
          this._recv_message_bytes(new Uint8Array(value));
          this._eventHandlers.message(value);
        }
      }
    } catch (e) {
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
      if (isDebugWs()) {
        console.log("📥 [WT] recv | size:", bytes.length, "bytes | parsed:", parsed);
      }
      if (this._waiters.length > 0) {
        const waiter = this._waiters.shift()!;
        clearTimeout(waiter.timer);
        waiter.resolve(parsed);
      } else {
        this._buf.push(parsed);
      }
    } catch (e) {
      console.error("[WT] Error parsing protobuf payload:", e);
    }
  }

  parseMessage(data: Uint8Array) {
    return message.Message.decode(data);
  }

  parseRendezvous(data: Uint8Array) {
    return rendezvous.RendezvousMessage.decode(data);
  }

  setSecretKey(key: Uint8Array) {
    this._secretKey = [key, 0, 0];
    if (this._fallbackWs) {
      this._fallbackWs.setSecretKey(key);
    }
  }

  async sendMessage(json: message.DeepPartial<message.Message>) {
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
    } catch {
      await this._initFallback();
      return this._fallbackWs?.sendMessage(json);
    }
  }

  async sendRendezvous(data: rendezvous.DeepPartial<rendezvous.RendezvousMessage>) {
    if (this._usingFallback || !this._writer) {
      if (!this._usingFallback) {
        await this._initFallback();
      }
      return this._fallbackWs?.sendRendezvous(data);
    }
    try {
      const payload = rendezvous.RendezvousMessage.encode(
        rendezvous.RendezvousMessage.fromPartial(data)
      ).finish();
      await this._writer.write(payload);
    } catch {
      await this._initFallback();
      return this._fallbackWs?.sendRendezvous(data);
    }
  }

  next(timeout = 12000): Promise<MsgItem> {
    if (this._usingFallback && this._fallbackWs) {
      return this._fallbackWs.next(timeout);
    }
    if (this._buf.length) {
      return Promise.resolve(this._buf.shift()!);
    }
    if (this._status !== "open") {
      return Promise.reject(this._status || "Connection closed");
    }
    return new Promise((resolve, reject) => {
      const waiter: Waiter = {
        resolve,
        reject,
        timer: setTimeout(() => {
          const idx = this._waiters.indexOf(waiter);
          if (idx >= 0) {
            this._waiters.splice(idx, 1);
          }
          reject("Timeout");
        }, timeout),
      };
      this._waiters.push(waiter);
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
    this._status = "";
    this._rejectAllWaiters("Connection closed");
    if (this._fallbackWs) {
      this._fallbackWs.close();
      return;
    }
    if (this._wt) {
      try {
        this._wt.close();
      } catch {}
      this._wt = null;
    }
  }
}
