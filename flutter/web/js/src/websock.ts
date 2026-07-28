import * as message from "./message.js";
import * as rendezvous from "./rendezvous.js";
import * as globals from "./globals";

type Keys = "message" | "open" | "close" | "error";

export default class Websock {
  _websocket: WebSocket;
  _eventHandlers: { [key in Keys]: Function };
  _buf: (rendezvous.RendezvousMessage | message.Message)[];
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
    console.log("🔍 [RUSTDESK-WT:WS] FFI WebSock connecting to:", uri, "| isRendezvous:", isRendezvous);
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

  private _safeSend(sendFn: () => void) {
    if (this._websocket && this._websocket.readyState === WebSocket.OPEN) {
      sendFn();
    } else {
      console.warn("⚠️ [RUSTDESK-WT:WS] WebSocket not OPEN yet (state:", this._websocket?.readyState, "). Queueing send until OPEN...");
      this._pendingSends.push(sendFn);
    }
  }

  private _flushPendingSends() {
    if (this._pendingSends.length > 0) {
      console.log("🚀 [RUSTDESK-WT:WS] Flushing", this._pendingSends.length, "pending queued sends...");
      const pending = [...this._pendingSends];
      this._pendingSends = [];
      pending.forEach(fn => fn());
    }
  }

  sendMessage(json: message.DeepPartial<message.Message>) {
    this._safeSend(() => {
      let data = message.Message.encode(
        message.Message.fromPartial(json)
      ).finish();
      let k = this._secretKey;
      if (k) {
        k[1] += 1;
        data = globals.encrypt(data, k[1], k[0]);
      }
      console.log("📤 [RUSTDESK-WT:WS] sendMessage | size:", data.length, "bytes | payload:", json);
      this._websocket.send(data);
    });
  }

  sendRendezvous(data: rendezvous.DeepPartial<rendezvous.RendezvousMessage>) {
    this._safeSend(() => {
      const payload = rendezvous.RendezvousMessage.encode(
        rendezvous.RendezvousMessage.fromPartial(data)
      ).finish();
      console.log("📤 [RUSTDESK-WT:WS] sendRendezvous | size:", payload.length, "bytes | payload:", data);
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
      setTimeout(() => {
        if (this._status != "open") {
          reject(this._status || "Timeout");
        }
      }, timeout);
      this._websocket.onopen = () => {
        this._latency = new Date().getTime() - this._latency;
        this._status = "open";
        console.log("🎉 [RUSTDESK-WT:WS] WebSock connected in", this._latency, "ms to:", this._uri);
        if (this._websocket?.protocol) {
          console.info(
            "Server choose sub-protocol: " + this._websocket.protocol
          );
        }

        this._flushPendingSends();
        this._eventHandlers.open();
        resolve(this);
      };
      this._websocket.onclose = (e) => {
        this._status = e;
        console.error("❌ [RUSTDESK-WT:WS] WebSock.onclose:", e);
        this._eventHandlers.close(e);
        reject("Reset by the peer");
      };
      this._websocket.onerror = (e: any) => {
        if (!this._status) {
          reject("Failed to connect to " + (this._isRendezvous ? "rendezvous" : "relay") + " server");
          return;
        }
        this._status = e;
        console.error("❌ [RUSTDESK-WT:WS] WebSock.onerror:", e);
        this._eventHandlers.error(e);
      };
    });
  }

  async next(
    timeout = 12000
  ): Promise<rendezvous.RendezvousMessage | message.Message> {
    const func = (
      resolve: (value: rendezvous.RendezvousMessage | message.Message) => void,
      reject: (reason: any) => void,
      tm0: number
    ) => {
      if (this._buf.length) {
        const item = this._buf.shift()!;
        console.log("📥 [RUSTDESK-WT:WS] next() dequeued message:", item);
        resolve(item);
      } else {
        if (this._status != "open") {
          reject(this._status);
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

  close() {
    this._status = "";
    if (this._websocket) {
      if (
        this._websocket.readyState === WebSocket.OPEN ||
        this._websocket.readyState === WebSocket.CONNECTING
      ) {
        console.info("🔒 [RUSTDESK-WT:WS] Closing WebSocket connection");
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
      console.log("📥 [RUSTDESK-WT:WS] Received packet | size:", e.data.byteLength, "bytes | parsed:", parsed);
      this._buf.push(parsed);
      this._eventHandlers.message(parsed);
    }
  }
}
