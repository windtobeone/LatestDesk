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

export default class Websock {
  _websocket: WebSocket;
  _eventHandlers: { [key in Keys]: Function };
  _buf: MsgItem[];
  _waiters: Waiter[];
  _status: any;
  _latency: number;
  _secretKey: [Uint8Array, number, number] | undefined;
  _uri: string;
  _isRendezvous: boolean;
  bytesReceived: number = 0;
  private _pendingSends: Function[] = [];

  constructor(uri: string, isRendezvous: boolean = true) {
    this._eventHandlers = {
      message: (_: any) => {},
      open: () => {},
      close: () => {},
      error: () => {},
    };
    this._uri = uri;
    this._status = "";
    this._buf = [];
    this._waiters = [];
    this._websocket = new WebSocket(uri);
    this._websocket.onmessage = this._recv_message.bind(this);
    this._websocket.binaryType = "arraybuffer";
    this._latency = new Date().getTime();
    this._isRendezvous = isRendezvous;
  }

  latency(): number {
    return this._latency;
  }

  setSecretKey(key: Uint8Array) {
    this._secretKey = [key, 0, 0];
  }

  private _rejectAllWaiters(reason: any) {
    if (!this._waiters.length) return;
    const waiters = this._waiters.splice(0, this._waiters.length);
    for (const w of waiters) {
      clearTimeout(w.timer);
      w.reject(reason);
    }
  }

  private _safeSend(sendFn: () => void) {
    if (this._websocket && this._websocket.readyState === WebSocket.OPEN) {
      sendFn();
    } else {
      this._pendingSends.push(sendFn);
    }
  }

  private _flushPendingSends() {
    if (this._pendingSends.length > 0) {
      const pending = this._pendingSends.splice(0, this._pendingSends.length);
      for (const fn of pending) {
        fn();
      }
    }
  }

  sendMessage(json: message.DeepPartial<message.Message>) {
    this._safeSend(() => {
      let data = message.Message.encode(
        message.Message.fromPartial(json)
      ).finish();
      const k = this._secretKey;
      if (k) {
        k[1] += 1;
        data = globals.encrypt(data, k[1], k[0]);
      }
      if (isDebugWs()) {
        console.log("📤 [WS] sendMessage | size:", data.length, "bytes | payload:", json);
      }
      this._websocket.send(data);
    });
  }

  sendRendezvous(data: rendezvous.DeepPartial<rendezvous.RendezvousMessage>) {
    this._safeSend(() => {
      const payload = rendezvous.RendezvousMessage.encode(
        rendezvous.RendezvousMessage.fromPartial(data)
      ).finish();
      if (isDebugWs()) {
        console.log("📤 [WS] sendRendezvous | size:", payload.length, "bytes | payload:", data);
      }
      this._websocket.send(payload);
    });
  }

  parseMessage(data: Uint8Array) {
    return message.Message.decode(data);
  }

  parseRendezvous(data: Uint8Array) {
    return rendezvous.RendezvousMessage.decode(data);
  }

  // Event Handlers
  off(evt: Keys) {
    this._eventHandlers[evt] = () => {};
  }

  on(evt: Keys, handler: Function) {
    this._eventHandlers[evt] = handler;
  }

  async open(timeout: number = 12000): Promise<Websock> {
    return new Promise((resolve, reject) => {
      let settled = false;
      const openTimer = setTimeout(() => {
        if (!settled && this._status != "open") {
          settled = true;
          reject(this._status || "Timeout");
        }
      }, timeout);
      this._websocket.onopen = () => {
        clearTimeout(openTimer);
        this._latency = new Date().getTime() - this._latency;
        this._status = "open";
        if (isDebugWs() && this._websocket?.protocol) {
          console.info("Server chose sub-protocol: " + this._websocket.protocol);
        }
        this._flushPendingSends();
        this._eventHandlers.open();
        if (!settled) {
          settled = true;
          resolve(this);
        }
      };
      this._websocket.onclose = (e) => {
        clearTimeout(openTimer);
        this._status = e;
        this._eventHandlers.close(e);
        this._rejectAllWaiters(e);
        if (!settled) {
          settled = true;
          reject("Reset by the peer");
        }
      };
      this._websocket.onerror = (e: any) => {
        if (!this._status) {
          clearTimeout(openTimer);
          if (!settled) {
            settled = true;
            reject(
              "Failed to connect to " +
                (this._isRendezvous ? "rendezvous" : "relay") +
                " server"
            );
          }
          return;
        }
        this._status = e;
        console.error("❌ [WS] error:", e);
        this._eventHandlers.error(e);
        this._rejectAllWaiters(e);
      };
    });
  }

  next(timeout = 12000): Promise<MsgItem> {
    if (this._buf.length) {
      const item = this._buf.shift()!;
      if (isDebugWs()) {
        console.log("📥 [WS] next() dequeued:", item);
      }
      return Promise.resolve(item);
    }
    if (this._status != "open") {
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

  close() {
    this._status = "";
    this._rejectAllWaiters("Connection closed");
    if (this._websocket) {
      if (
        this._websocket.readyState === WebSocket.OPEN ||
        this._websocket.readyState === WebSocket.CONNECTING
      ) {
        this._websocket.close();
      }
      this._websocket.onmessage = () => {};
    }
  }

  _recv_message(e: any) {
    if (e.data instanceof window.ArrayBuffer) {
      this.bytesReceived += e.data.byteLength;
      let bytes = new Uint8Array(e.data);
      const k = this._secretKey;
      if (k) {
        k[2] += 1;
        bytes = globals.decrypt(bytes, k[2], k[0]);
      }
      const parsed = this._isRendezvous
        ? this.parseRendezvous(bytes)
        : this.parseMessage(bytes);
      if (isDebugWs()) {
        console.log("📥 [WS] recv | size:", e.data.byteLength, "bytes | parsed:", parsed);
      }
      if (this._waiters.length > 0) {
        const waiter = this._waiters.shift()!;
        clearTimeout(waiter.timer);
        waiter.resolve(parsed);
      } else {
        this._buf.push(parsed);
      }
      this._eventHandlers.message(parsed);
    }
  }
}
