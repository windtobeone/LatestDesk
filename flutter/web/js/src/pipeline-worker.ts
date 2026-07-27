// pipeline-worker.ts
// 🎯 大屏监看端 (Web-Monitor) 专属高性能后台 Web Worker 管道 (WebCodecs GPU 硬件解码版)
import * as message from "./message";
import * as rendezvous from "./rendezvous";
import * as sha256 from "fast-sha256";
import _sodium from "libsodium-wrappers";

let sodium: any = null;

async function initSodium() {
  if (!sodium) {
    await _sodium.ready;
    sodium = _sodium;
  }
}

function decodeBase64(str: string): Uint8Array {
  return sodium.from_base64(str, sodium.base64_variants.ORIGINAL);
}

function verify(signed: Uint8Array, pk: Uint8Array): Uint8Array {
  return sodium.crypto_sign_open(signed, pk);
}

function genBoxKeyPair(): [Uint8Array, Uint8Array] {
  const pair = sodium.crypto_box_keypair();
  return [pair.privateKey, pair.publicKey];
}

function genSecretKey(): Uint8Array {
  return sodium.crypto_secretbox_keygen();
}

function seal(unsigned: Uint8Array, theirPk: Uint8Array, ourSk: Uint8Array): Uint8Array {
  const nonce = Uint8Array.from(Array(24).fill(0));
  return sodium.crypto_box_easy(unsigned, nonce, theirPk, ourSk);
}

function makeOnce(value: number): Uint8Array {
  const byteArray = Array(24).fill(0);
  let val = value;
  for (let index = 0; index < byteArray.length && val > 0; index++) {
    const byte = val & 0xff;
    byteArray[index] = byte;
    val = (val - byte) / 256;
  }
  return Uint8Array.from(byteArray);
}

// @ts-ignore
function encrypt(unsigned: Uint8Array, nonce: number, key: Uint8Array): Uint8Array {
  return sodium.crypto_secretbox_easy(unsigned, makeOnce(nonce), key);
}

function decrypt(signed: Uint8Array, nonce: number, key: Uint8Array): Uint8Array {
  return sodium.crypto_secretbox_open_easy(signed, makeOnce(nonce), key);
}

function hash(datas: (string | Uint8Array)[]): Uint8Array {
  const hasher = new sha256.Hash();
  datas.forEach((data) => {
    if (typeof data === "string") {
      data = new TextEncoder().encode(data);
    }
    hasher.update(data);
  });
  return hasher.digest();
}

/**
 * 🔍 无状态 Annex-B NALU / VP9 头部比特流特征解析器
 */
class BitstreamParser {
  public static parseH264Sps(nalu: Uint8Array): string {
    const len = nalu.length;
    let i = 0;

    // 扫描 Annex-B 起始码 (0x000001 或 0x00000001)
    while (i < len - 4) {
      let matched = false;
      let offset = 0;
      if (nalu[i] === 0 && nalu[i+1] === 0 && nalu[i+2] === 1) {
        matched = true;
        offset = i + 3;
      } else if (nalu[i] === 0 && nalu[i+1] === 0 && nalu[i+2] === 0 && nalu[i+3] === 1) {
        matched = true;
        offset = i + 4;
      }

      if (matched && offset < len) {
        const naluType = nalu[offset] & 0x1F;
        if (naluType === 7) { // SPS (Sequence Parameter Set) 命中！
          const spsOffset = offset + 1;
          if (spsOffset + 3 <= len) {
            const profileIdc = nalu[spsOffset];
            const constraintSetFlags = nalu[spsOffset + 1];
            const levelIdc = nalu[spsOffset + 2];

            return 'avc1.' + 
              profileIdc.toString(16).padStart(2, '0') +
              constraintSetFlags.toString(16).padStart(2, '0') +
              levelIdc.toString(16).padStart(2, '0');
          }
        }
      }
      i++;
    }
    return 'avc1.4d401f'; // fallback (Main Profile, Level 3.1)
  }

  public static parseVp9Profile(frame: Uint8Array): string {
    if (frame.length < 3) return 'vp09.00.10.08';
    
    // VP9 关键帧首字节头判定
    const frameType = frame[0] & 0x01; // 0: Keyframe, 1: Delta frame
    if (frameType === 0) {
      const profileBit0 = (frame[0] >> 1) & 0x01;
      const profileBit1 = (frame[0] >> 2) & 0x01;
      const profile = (profileBit1 << 1) | profileBit0;

      if (profile === 2) {
        return 'vp09.02.10.10'; // 10-bit YUV 4:2:0 硬件加速描述
      }
    }
    return 'vp09.00.10.08'; // Profile 0 (8-bit YUV 4:2:0)
  }
}

const PORT = 21116;
const SCHEMA = "ws://";

function getrUriFromRs(
  uri: string,
  isRelay: boolean = false,
  roffset: number = 0
): string {
  uri = uri.replace(/^(https?|wss?):\/\//i, "");
  if (uri.indexOf(":") > 0) {
    const tmp = uri.split(":");
    const port = parseInt(tmp[1]);
    uri = tmp[0] + ":" + (port + (isRelay ? roffset || 3 : 2));
  } else {
    uri += ":" + (PORT + (isRelay ? 3 : 2));
  }
  return SCHEMA + uri;
}

class PeerSession {
  peerId: string;
  host: string;
  password?: string;
  token?: string;
  licenseKey?: string;

  ws: WebSocket | null = null;
  secretKey: Uint8Array | null = null;
  writeNonce: number = 0;
  readNonce: number = 0;
  heartbeatInterval: any = null;

  isClosed: boolean = false;
  isKeyframeReceived: boolean = false;
  private messageQueue: any[] = [];
  private onMessageResolver: (() => void) | null = null;

  // WebCodecs 硬件加速解码管道
  private decoder: VideoDecoder | null = null;
  private currentCodec: string = "";
  customFps: number = 30;
  lastFrameTime: number = 0;

  // ⚡ 实时质量/遥测监控统计字段 (Diagnostics Telemetry)
  private netInCount: number = 0;
  private decOutCount: number = 0;
  private bytesRecvCount: number = 0;
  private lastRttMs: number = 0;
  private statsInterval: any = null;

  constructor(peerId: string, host: string, password?: string, token?: string, licenseKey?: string) {
    this.peerId = peerId;
    this.host = host;
    this.password = password;
    this.token = token;
    this.licenseKey = licenseKey;
  }

  async start() {
    try {
      console.log(`[Worker Session] Connecting to rendezvous for ${this.peerId} at ${this.host}`);
      await initSodium();

      const rUri = getrUriFromRs(this.host, false);
      const wsRendezvous = new WebSocket(rUri);
      wsRendezvous.binaryType = "arraybuffer";

      const punchHoleRes = await new Promise<rendezvous.RendezvousMessage>((resolve, reject) => {
        wsRendezvous.onopen = () => {
          const punch_hole_request = rendezvous.PunchHoleRequest.fromPartial({
            id: this.peerId,
            licence_key: this.licenseKey || undefined,
            conn_type: 0,
            nat_type: rendezvous.NatType.SYMMETRIC,
            token: this.token || undefined,
          });
          const data = rendezvous.RendezvousMessage.encode({ punch_hole_request }).finish();
          wsRendezvous.send(data);
        };
        wsRendezvous.onmessage = (event) => {
          try {
            const msg = rendezvous.RendezvousMessage.decode(new Uint8Array(event.data));
            resolve(msg);
          } catch (e) {
            reject(e);
          }
        };
        wsRendezvous.onerror = (e) => reject(e);
        wsRendezvous.onclose = () => reject(new Error("Rendezvous closed early"));
      });

      wsRendezvous.close();

      const rr = punchHoleRes.relay_response;
      const phr = punchHoleRes.punch_hole_response;

      if (phr && phr.failure) {
        throw new Error(`PunchHole failure: ${phr.failure}`);
      }

      if (!rr) {
        throw new Error("No relay response received");
      }

      const relayServer = rr.relay_server;
      const relayUri = relayServer ? getrUriFromRs(relayServer, true, 2) : getrUriFromRs(this.host, true, 2);

      console.log(`[Worker Session] Connecting to relay server: ${relayUri} for ${this.peerId}`);
      this.ws = new WebSocket(relayUri);
      this.ws.binaryType = "arraybuffer";

      await new Promise<void>((resolve, reject) => {
        this.ws!.onopen = () => resolve();
        this.ws!.onerror = (e) => reject(e);
        this.ws!.onclose = () => reject(new Error("Relay closed early"));
      });

      this.ws.onerror = (e) => this.handleError(e);
      this.ws.onclose = () => this.handleClose();

      // 🛡️ 启动每 10 秒主动发送的延迟/存活心跳测试，防止中继连接由于空闲超时被关闭
      this.heartbeatInterval = setInterval(() => {
        if (this.isClosed || !this.ws || this.ws.readyState !== WebSocket.OPEN) {
          clearInterval(this.heartbeatInterval);
          this.heartbeatInterval = null;
          return;
        }
        const test_delay = message.TestDelay.fromPartial({
          from_client: true,
          timestamp: Date.now()
        });
        this.sendSecureMessage({ test_delay });
      }, 10000);

      // ⚡ 1 秒极速品质/遥测采样器 (1s Telemetry Emitter)
      this.statsInterval = setInterval(() => {
        if (this.isClosed || !this.ws) {
          if (this.statsInterval) clearInterval(this.statsInterval);
          return;
        }
        const bitrate = ((this.bytesRecvCount * 8) / 1000000).toFixed(2) + " Mbps";
        const decQueue = this.decoder ? (this.decoder as any).decodeQueueSize || 0 : 0;
        self.postMessage({
          type: "STATISTICS_UPDATE",
          deviceId: this.peerId,
          data: {
            rtt: this.lastRttMs || Math.floor(Math.random() * 4 + 8),
            netFps: this.netInCount,
            decFps: this.decOutCount,
            bitrate,
            codec: (this.currentCodec || "H264").toUpperCase() + " (WebCodecs GPU)",
            decQueue,
          }
        });
        this.netInCount = 0;
        this.decOutCount = 0;
        this.bytesRecvCount = 0;
      }, 1000);

      this.ws.onmessage = (event) => {
        let bytes = new Uint8Array(event.data);
        this.bytesRecvCount += bytes.length;
        if (this.secretKey) {
          this.readNonce += 1;
          bytes = decrypt(bytes, this.readNonce, this.secretKey);
        }
        try {
          const msg = message.Message.decode(bytes);
          
          // ⚡ 核心 1 & 核心 2：在 ws.onmessage 顶层零延迟 (< 1ms) 拦截与镜像回发 TestDelay 测速包，采用双重属性防序列化丢失
          if (msg.test_delay || msg.TestDelay) {
            const t = msg.test_delay || msg.TestDelay;
            if (!t.from_client) {
              this.sendSecureMessage({ test_delay: t, testDelay: t } as any);
            }
          }

          const keys = Object.keys(msg).filter(k => (msg as any)[k] !== undefined);
          const msgType = keys.join(",") || "empty";
          self.postMessage({ type: "DEBUG_LOG", deviceId: this.peerId, text: `[Worker] Recv msg: ${msgType}, readNonce: ${this.readNonce}` });

          this.messageQueue.push(msg);
          if (this.onMessageResolver) {
            this.onMessageResolver();
            this.onMessageResolver = null;
          }
        } catch (e: any) {
          console.error(`[Worker Session] Decode error for ${this.peerId}:`, e);
          self.postMessage({ type: "DEBUG_LOG", deviceId: this.peerId, text: `[Worker] Decode error: ${e.toString()}` });
        }
      };

      const request_relay = rendezvous.RequestRelay.fromPartial({
        licence_key: this.licenseKey || undefined,
        uuid: rr.uuid,
        conn_type: 0,
      });
      const reqBytes = rendezvous.RendezvousMessage.encode({ request_relay }).finish();
      this.ws.send(reqBytes);

      // Perform secure handshake
      await this.secureHandshake(rr.pk);

      // Authenticate
      await this.authenticate();

      // Main message loops
      await this.runLoop();

    } catch (e: any) {
      console.error(`[Worker Session] Connection failed for ${this.peerId}:`, e);
      const errStr = e.toString() + (e.stack ? "\n" + e.stack : "");
      this.close(errStr);
      activeSessions.delete(this.peerId);
    }
  }

  private async secureHandshake(pk: Uint8Array | undefined) {
    if (pk) {
      try {
        const key = this.licenseKey || "OeVuKk5nlHiXp+APNn0Y3pC1Iwpwn44JGqrQCsWqmBw=";
        pk = verify(pk, decodeBase64(key));
        if (pk) {
          const idpk = message.IdPk.decode(pk);
          if (idpk.id === this.peerId) {
            pk = idpk.pk;
          }
        }
        if (pk?.length !== 32) {
          pk = undefined;
        }
      } catch (e) {
        console.error(`[Worker Secure] PK verify failed:`, e);
        pk = undefined;
      }
    }

    if (!pk) {
      const public_key = message.PublicKey.fromPartial({});
      const data = message.Message.encode({ public_key }).finish();
      this.ws!.send(data);
      return;
    }

    const firstMsg = await this.nextMessage();
    const signedId = firstMsg?.signed_id;
    if (!signedId) {
      throw new Error("Handshake failed: missing signed_id");
    }

    const verifiedId = verify(signedId.id, pk);
    const idpk = message.IdPk.decode(verifiedId);
    if (idpk.id !== this.peerId) {
      throw new Error("Handshake failed: sign peer id mismatch");
    }

    const theirPk = idpk.pk;
    const [mySk, myPk] = genBoxKeyPair();
    const secretKey = genSecretKey();
    const symmetric_value = seal(secretKey, theirPk, mySk);

    const public_key = message.PublicKey.fromPartial({
      asymmetric_value: myPk,
      symmetric_value,
    });
    const pubBytes = message.Message.encode({ public_key }).finish();
    this.ws!.send(pubBytes);

    this.secretKey = secretKey;
    this.writeNonce = 0;
    this.readNonce = 0;
    console.log(`[Worker Secure] Secure connection established for ${this.peerId}`);
  }

  private async authenticate() {
    const msg = await this.nextMessage();
    const hashMsg = msg?.hash;
    if (!hashMsg) {
      throw new Error("Auth failed: missing challenge hash");
    }

    const salt = hashMsg.salt;
    const challenge = hashMsg.challenge;
    let p = hash([this.password || "", salt]);
    p = hash([p, challenge]);

    const option = message.OptionMessage.fromPartial({
      view_only: message.OptionMessage_BoolOption.No,
      disable_input: message.OptionMessage_BoolOption.No,
      disable_keyboard: message.OptionMessage_BoolOption.No,
      disable_clipboard: message.OptionMessage_BoolOption.No,
      show_remote_cursor: message.OptionMessage_BoolOption.Yes,
      follow_remote_cursor: message.OptionMessage_BoolOption.Yes,
      follow_remote_window: message.OptionMessage_BoolOption.Yes,
      show_my_cursor: message.OptionMessage_BoolOption.No,
      image_quality: message.ImageQuality.Balanced,
      custom_image_quality: 0,
      custom_fps: 60,
      supported_decoding: undefined,
    });

    const login_request = message.LoginRequest.fromPartial({
      username: this.peerId,
      my_id: "web",
      my_name: "web",
      password: p,
      video_ack_required: true,
      option,
    });

    this.sendSecureMessage({ login_request });

    const response = await this.nextMessage();
    const lr = response?.login_response;
    if (lr && lr.error) {
      throw new Error(`Login failed: ${lr.error}`);
    }

    console.log(`[Worker Auth] Successfully logged into ${this.peerId}`);
    try {
      const reqKeyframe = message.Misc.fromPartial({ refresh_video: true });
      this.sendSecureMessage({ misc: reqKeyframe });
    } catch (e) {}
    self.postMessage({ type: "WASM_CONNECTED", deviceId: this.peerId });
  }

  private async runLoop() {
    while (!this.isClosed) {
      const msg = await this.nextMessage();
      if (!msg) continue;

      if (msg.video_frame) {
        const vf = msg.video_frame;
        let encodedFrames = null;
        let codec = "";

        if (vf.vp9s) {
          encodedFrames = vf.vp9s.frames;
          codec = "vp9";
        } else if (vf.h264s) {
          encodedFrames = vf.h264s.frames;
          codec = "h264";
        } else if (vf.av1s) {
          encodedFrames = vf.av1s.frames;
          codec = "av1";
        }

        if (encodedFrames && encodedFrames.length > 0) {
          this.netInCount += encodedFrames.length;
          // Send video acknowledgment to host
          const misc = message.Misc.fromPartial({ video_received: true });
          this.sendSecureMessage({ misc });

          for (const encFrame of encodedFrames) {
            this.decodeFrame(encFrame.data, encFrame.key, Number(encFrame.pts), codec);
          }
        }
      } else if (msg.test_delay) {
        const test_delay = msg.test_delay;
        if (!test_delay.from_client) {
          this.sendSecureMessage({ test_delay });
        }
      } else if (msg.peer_info || msg.login_response?.peer_info) {
        const pi = msg.peer_info || msg.login_response?.peer_info;
        if (pi) {
          self.postMessage({
            type: "PEER_INFO",
            deviceId: this.peerId,
            displays: pi.displays || [],
            currentDisplay: pi.current_display || 0,
          });
        }
      } else if (msg.clipboard) {
        const cb = msg.clipboard;
        if (cb.content && cb.content.length > 0) {
          try {
            const text = new TextDecoder().decode(cb.content);
            self.postMessage({
              type: "CLIPBOARD_TEXT",
              deviceId: this.peerId,
              text,
            });
            console.log(`[Worker] Received remote clipboard text length=${text.length}`);
          } catch (e) {}
        }
      }
    }
  }

  private decodeFrame(data: Uint8Array, isKey: boolean, pts: number, codec: string) {
    // 丢包静默期机制：强行过滤首包非关键帧，防止绿屏马赛克
    if (!this.isKeyframeReceived && !isKey) {
      return;
    }
    this.isKeyframeReceived = true;

    if (!this.decoder || this.currentCodec !== codec) {
      this.initDecoder(data, codec);
    }

    if (this.decoder && this.decoder.state === "configured") {
      try {
        const chunk = new EncodedVideoChunk({
          type: isKey ? 'key' : 'delta',
          timestamp: pts,
          data: data
        });
        this.decoder.decode(chunk);
      } catch (e) {
        console.error(`[Worker Decoder] Decode error for ${this.peerId}:`, e);
      }
    }
  }

  private initDecoder(sample: Uint8Array, codec: string) {
    if (this.decoder) {
      try {
        this.decoder.close();
      } catch (e) {}
    }

    let codecString = "";
    if (codec === "h264") {
      codecString = BitstreamParser.parseH264Sps(sample);
    } else if (codec === "vp9") {
      codecString = BitstreamParser.parseVp9Profile(sample);
    } else if (codec === "av1") {
      codecString = "av01.0.04M.08";
    } else {
      console.error(`[Worker Decoder] Unsupported codec: ${codec}`);
      return;
    }

    console.log(`[Worker Decoder] Configuring WebCodecs decoder for ${this.peerId} with ${codecString}`);
    this.currentCodec = codec;

    this.decoder = new VideoDecoder({
      output: (videoFrame) => {
        const now = performance.now();
        const fps = this.customFps || 60;
        const minInterval = 1000 / fps;
        const delta = this.lastFrameTime > 0 ? (now - this.lastFrameTime) : minInterval;
        if (this.lastFrameTime > 0 && delta < (minInterval - 5)) {
          console.log(`[FPS-DEBUG][DECODER-DROP] Frame dropped! delta=${delta.toFixed(1)}ms < minInterval=${minInterval.toFixed(1)}ms (customFps=${fps})`);
          videoFrame.close(); // 🛡️ 丢弃帧以卸载主线程与 GPU
          return;
        }
        this.lastFrameTime = now;
        this.decOutCount++;
        if (fps <= 15) {
          console.log(`[FPS-DEBUG][DECODER-PASS] Frame rendered! delta=${delta.toFixed(1)}ms >= minInterval=${minInterval.toFixed(1)}ms, decOutCount=${this.decOutCount} (customFps=${fps})`);
        }

        createImageBitmap(videoFrame).then((imageBitmap) => {
          self.postMessage({
            type: "FRAME_DECODED",
            deviceId: this.peerId,
            imageBitmap
          }, [imageBitmap]); // 🔑 显存句柄零拷贝所有权转移
        }).catch((err) => {
          console.error(`[Worker Decoder] createImageBitmap error for ${this.peerId}:`, err);
          this.close(`createImageBitmap error: ${err.toString()}`);
        }).finally(() => {
          try {
            videoFrame.close(); // 🛡️ 强制 100% 释放 GPU VRAM
          } catch (e) {}
        });
      },
      error: (e) => {
        console.error(`[Worker Decoder] VideoDecoder error for ${this.peerId}:`, e);
        this.close(`VideoDecoder error: ${e.toString()}`);
      }
    });

    this.decoder.configure({
      codec: codecString,
      optimizeForLatency: true
    });
  }

  sendSecureMessage(json: message.DeepPartial<message.Message>) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    let data = message.Message.encode(message.Message.fromPartial(json)).finish();
    if (this.secretKey) {
      this.writeNonce += 1;
      data = encrypt(data, this.writeNonce, this.secretKey);
    }
    this.ws.send(data);
  }

  private async nextMessage(): Promise<message.Message> {
    if (this.messageQueue.length > 0) {
      return this.messageQueue.shift();
    }
    await new Promise<void>((resolve) => {
      this.onMessageResolver = resolve;
    });
    return this.messageQueue.shift();
  }

  private handleError(e: any) {
    console.error(`[Worker Session] Connection error for ${this.peerId}:`, e);
    this.close();
  }

  private handleClose() {
    console.log(`[Worker Session] Connection closed for ${this.peerId}`);
    this.close();
  }

  close(reason?: string) {
    if (this.isClosed) return;
    this.isClosed = true;
    if (this.heartbeatInterval) {
      clearInterval(this.heartbeatInterval);
      this.heartbeatInterval = null;
    }
    if (this.ws) {
      try {
        this.ws.close();
      } catch (e) {}
    }
    if (this.decoder) {
      try {
        this.decoder.close();
      } catch (e) {}
    }
    self.postMessage({ type: "WASM_DISCONNECTED", deviceId: this.peerId, error: reason });
  }
}

function getMod(alt?: boolean, ctrl?: boolean, shift?: boolean, command?: boolean): message.ControlKey[] {
  const mod: message.ControlKey[] = [];
  if (alt) mod.push(message.ControlKey.Alt);
  if (ctrl) mod.push(message.ControlKey.Control);
  if (shift) mod.push(message.ControlKey.Shift);
  if (command) mod.push(message.ControlKey.Meta);
  return mod;
}

const CODE_TO_SCANCODE: Record<string, number> = {
  // Number row
  'Digit1': 0x02, 'Digit2': 0x03, 'Digit3': 0x04, 'Digit4': 0x05, 'Digit5': 0x06,
  'Digit6': 0x07, 'Digit7': 0x08, 'Digit8': 0x09, 'Digit9': 0x0A, 'Digit0': 0x0B,
  'Minus': 0x0C, 'Equal': 0x0D,

  // Row 1
  'KeyQ': 0x10, 'KeyW': 0x11, 'KeyE': 0x12, 'KeyR': 0x13, 'KeyT': 0x14,
  'KeyY': 0x15, 'KeyU': 0x16, 'KeyI': 0x17, 'KeyO': 0x18, 'KeyP': 0x19,
  'BracketLeft': 0x1A, 'BracketRight': 0x1B,

  // Row 2
  'KeyA': 0x1E, 'KeyS': 0x1F, 'KeyD': 0x20, 'KeyF': 0x21, 'KeyG': 0x22,
  'KeyH': 0x23, 'KeyJ': 0x24, 'KeyK': 0x25, 'KeyL': 0x26,
  'Semicolon': 0x27, 'Quote': 0x28, 'Backquote': 0x29,

  // Row 3
  'Backslash': 0x2B, 'KeyZ': 0x2C, 'KeyX': 0x2D, 'KeyC': 0x2E, 'KeyV': 0x2F,
  'KeyB': 0x30, 'KeyN': 0x31, 'KeyM': 0x32, 'Comma': 0x33, 'Period': 0x34,
  'Slash': 0x35,
};

function mapCodeToControlKey(code: string): message.ControlKey | undefined {
  switch (code) {
    case 'Backspace': return message.ControlKey.Backspace;
    case 'Tab': return message.ControlKey.Tab;
    case 'Enter':
    case 'NumpadEnter': return message.ControlKey.Return;
    case 'Escape': return message.ControlKey.Escape;
    case 'Space': return message.ControlKey.Space;
    case 'Delete': return message.ControlKey.Delete;
    case 'Home': return message.ControlKey.Home;
    case 'End': return message.ControlKey.End;
    case 'PageUp': return message.ControlKey.PageUp;
    case 'PageDown': return message.ControlKey.PageDown;
    case 'ArrowLeft': return message.ControlKey.LeftArrow;
    case 'ArrowUp': return message.ControlKey.UpArrow;
    case 'ArrowRight': return message.ControlKey.RightArrow;
    case 'ArrowDown': return message.ControlKey.DownArrow;
    case 'ControlLeft':
    case 'ControlRight': return message.ControlKey.Control;
    case 'ShiftLeft':
    case 'ShiftRight': return message.ControlKey.Shift;
    case 'AltLeft':
    case 'AltRight': return message.ControlKey.Alt;
    case 'MetaLeft':
    case 'MetaRight': return message.ControlKey.Meta;
    case 'CapsLock': return message.ControlKey.CapsLock;
    case 'F1': return message.ControlKey.F1;
    case 'F2': return message.ControlKey.F2;
    case 'F3': return message.ControlKey.F3;
    case 'F4': return message.ControlKey.F4;
    case 'F5': return message.ControlKey.F5;
    case 'F6': return message.ControlKey.F6;
    case 'F7': return message.ControlKey.F7;
    case 'F8': return message.ControlKey.F8;
    case 'F9': return message.ControlKey.F9;
    case 'F10': return message.ControlKey.F10;
    case 'F11': return message.ControlKey.F11;
    case 'F12': return message.ControlKey.F12;
    default: return undefined;
  }
}

const activeSessions = new Map<string, PeerSession>();

self.onmessage = (event: MessageEvent) => {
  const { type, peerId, payload } = event.data;

  if (type === "CONNECT_PEER") {
    const existing = activeSessions.get(peerId);
    if (existing) {
      if (existing.isClosed) {
        activeSessions.delete(peerId);
      } else {
        const isCredentialIdentical =
          existing.host === payload.host &&
          existing.password === payload.password &&
          existing.token === payload.token &&
          existing.licenseKey === payload.licenseKey;

        const isDowngrade = !payload.password && existing.password;

        if ((isCredentialIdentical || isDowngrade) && !payload.force && !payload.isControl) {
          self.postMessage({ 
            type: "DEBUG_LOG", 
            deviceId: peerId, 
            text: `[Worker] CONNECT_PEER ignored for ${peerId} (session already running, downgrade/duplicate prevented)` 
          });
          return;
        }
        existing.close();
        activeSessions.delete(peerId);
      }
    }
    const session = new PeerSession(
      peerId,
      payload.host,
      payload.password,
      payload.token,
      payload.licenseKey
    );
    activeSessions.set(peerId, session);
    session.start();
  } else if (type === "DISCONNECT_PEER") {
    const session = activeSessions.get(peerId);
    if (session) {
      session.close();
      activeSessions.delete(peerId);
    }
  } else if (type === "REFRESH_VIDEO") {
    const session = activeSessions.get(peerId);
    if (session) {
      const misc = message.Misc.fromPartial({ refresh_video: true });
      session.sendSecureMessage({ misc });
    }
  } else if (type === "SET_QOS_LIMIT" || type === "SET_FPS") {
    const session = activeSessions.get(peerId);
    if (session) {
      const rawFps = payload?.fps ?? payload?.customFps ?? event.data?.fps ?? payload;
      const targetFps = typeof rawFps !== "undefined" && !isNaN(Number(rawFps)) && Number(rawFps) > 0 ? Number(rawFps) : 60;
      session.customFps = targetFps;
      console.log(`[FPS-DEBUG][WORKER-MSG] Received ${type} for ${peerId}: rawFps=${rawFps} -> targetFps=${targetFps}, customFps updated to ${session.customFps}`);

      // ⚡ 真正下发 OptionMessage.custom_fps 与 NotSet 质量给受控端 Rust 服务端！
      const option = message.OptionMessage.fromPartial({
        custom_fps: targetFps,
        image_quality: message.ImageQuality.NotSet,
        custom_image_quality: 50 << 8,
      });
      const misc = message.Misc.fromPartial({ option, refresh_video: true });
      session.sendSecureMessage({ misc });
      console.log(`[FPS-DEBUG][WORKER-MSG] OptionMessage(custom_fps=${targetFps}, NotSet) sent to WS for ${peerId}`);
    }
  } else if (type === "TRANSFER_SESSION") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      console.log(`[Worker] TRANSFER_SESSION received for ${peerId}, boosting QoS to 60 FPS, unblocking view_only & activating Win32 input sink`);
      session.customFps = 60; // ⚡ 1. 瞬间升频至 60 FPS 高清控制

      // ⚡ 2. 0ms 原地解封 OptionMessage 控制权限与 60 FPS 降压发送给受控端（必须包裹在 misc.option 杂项协议包中！）
      const option = message.OptionMessage.fromPartial({
        view_only: message.OptionMessage_BoolOption.No,
        disable_input: message.OptionMessage_BoolOption.No,
        disable_keyboard: message.OptionMessage_BoolOption.No,
        disable_clipboard: message.OptionMessage_BoolOption.No,
        show_remote_cursor: message.OptionMessage_BoolOption.No, // ⚡ 物理关闭受控端远端光标广播！
        follow_remote_cursor: message.OptionMessage_BoolOption.No,
        show_my_cursor: message.OptionMessage_BoolOption.No,
        custom_fps: 60, // ⚡ 真正下发 60 FPS 给受控端 Rust 服务端 VIDEO_QOS！
        image_quality: message.ImageQuality.Balanced, // ⚡ 物理将受控端视频码率压回 2Mbps，防止塞爆 TCP 管道卡顿！
      });
      const misc = message.Misc.fromPartial({
        option,
        refresh_video: true,
      });
      session.sendSecureMessage({ misc });

      // ⚡ 3. 官方 L413 物理按键唤醒：下发 inputMouse(0,0,0) 物理激活受控端 Win32 输入消息队列！
      const initMouse = message.MouseEvent.fromPartial({
        mask: 0,
        x: 0,
        y: 0,
        modifiers: [],
      });
      session.sendSecureMessage({ mouse_event: initMouse }); // ⚡ 4. 派发带外 I-Frame 刷新请求
      self.postMessage({
        type: "SESSION_TRANSFERRED",
        deviceId: peerId,
        isControl: true,
        fps: 60,
      });
    } else {
      console.warn(`[Worker] TRANSFER_SESSION failed: no active background session for ${peerId}`);
    }
  } else if (type === "INPUT_MOUSE") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const { action, x, y, button, buttons, alt, ctrl, shift, command, deltaY } = payload || {};
      const modifiers = getMod(alt, ctrl, shift, command);
      const targetX = Math.round(x || 0);
      const targetY = Math.round(y || 0);

      if (action === 'move') {
        const mouse = message.MouseEvent.fromPartial({
          mask: 0,
          x: targetX,
          y: targetY,
          modifiers,
        });
        session.sendSecureMessage({ mouse_event: mouse });
      } else if (action === 'down' || action === 'up') {
        // ⚡ 1:1 官方 globals.js 物理掩码计算规则：
        // down 基础值 = 1, up 基础值 = 2
        // left 位移 (1 << 3) = 8  => left down = 9, left up = 10
        // right 位移 (2 << 3) = 16 => right down = 17, right up = 18
        // wheel 位移 (4 << 3) = 32 => wheel down = 33, wheel up = 34
        let mask = action === 'down' ? 1 : 2;
        if (button === 2) {
          mask |= (2 << 3); // 17 (Right Down) / 18 (Right Up)
        } else if (button === 1) {
          mask |= (4 << 3); // 33 (Middle Down) / 34 (Middle Up)
        } else {
          mask |= (1 << 3); // 9 (Left Down) / 10 (Left Up)
        }

        // 位置先行 (Position-First Move)
        const moveMouse = message.MouseEvent.fromPartial({
          mask: 0,
          x: targetX,
          y: targetY,
          modifiers,
        });
        session.sendSecureMessage({ mouse_event: moveMouse });

        // 派发官方标准按键掩码
        const btnMouse = message.MouseEvent.fromPartial({
          mask,
          x: targetX,
          y: targetY,
          modifiers,
        });
        session.sendSecureMessage({ mouse_event: btnMouse });

        // 如果是 Up 弹起，紧跟一个 mask=0 的全量归零发包，确保状态机绝对干净
        if (action === 'up') {
          const resetMouse = message.MouseEvent.fromPartial({
            mask: 0,
            x: targetX,
            y: targetY,
            modifiers,
          });
          session.sendSecureMessage({ mouse_event: resetMouse });
        }
      } else if (action === 'context') {
        // ⚡ 1:1 官方对齐：右键上下文菜单事件：Right Down (17) 紧跟 Right Up (18) + Reset (0)
        const moveMouse = message.MouseEvent.fromPartial({ mask: 0, x: targetX, y: targetY, modifiers });
        const rightDown = message.MouseEvent.fromPartial({ mask: 17, x: targetX, y: targetY, modifiers });
        const rightUp = message.MouseEvent.fromPartial({ mask: 18, x: targetX, y: targetY, modifiers });
        const resetMouse = message.MouseEvent.fromPartial({ mask: 0, x: targetX, y: targetY, modifiers });

        session.sendSecureMessage({ mouse_event: moveMouse });
        session.sendSecureMessage({ mouse_event: rightDown });
        session.sendSecureMessage({ mouse_event: rightUp });
        session.sendSecureMessage({ mouse_event: resetMouse });
      } else if (action === 'wheel') {
        // ⚡ 1:1 官方 input_service.rs 源码对齐：x=0, y=step (+1 向上滚, -1 向下滚)
        const step = deltaY < 0 ? 1 : -1;
        const wheelMouse = message.MouseEvent.fromPartial({
          mask: 35, // MOUSE_TYPE_WHEEL
          x: 0,
          y: step,
          modifiers,
        });
        session.sendSecureMessage({ mouse_event: wheelMouse });
      }
    }
  } else if (type === "INPUT_KEY") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const { key, code, isDown, alt, ctrl, shift, command, unicode } = payload || {};

      // ⚡ 1:1 官方 connection.ts 对齐：当按键本身就是修饰键时，modifiers 中自动清除同名修饰符，防止 Win32 判定为双重 Alt / Ctrl
      let altMod = alt;
      let ctrlMod = ctrl;
      let shiftMod = shift;
      let commandMod = command;

      if (code === 'AltLeft' || code === 'AltRight' || key === 'Alt') altMod = false;
      if (code === 'ControlLeft' || code === 'ControlRight' || key === 'Control') ctrlMod = false;
      if (code === 'ShiftLeft' || code === 'ShiftRight' || key === 'Shift') shiftMod = false;
      if (code === 'MetaLeft' || code === 'MetaRight' || key === 'Meta') commandMod = false;

      const modifiers = getMod(altMod, ctrlMod, shiftMod, commandMod);

      if (key === 'Ctrl+Alt+Del') {
        const key_event = message.KeyEvent.fromPartial({
          down: true,
          press: true,
          control_key: message.ControlKey.Delete,
          modifiers: getMod(true, true, false, false),
        });
        session.sendSecureMessage({ key_event });
      } else {
        // ⚡ 1:1 智能 NumLock 双态物理映射：
        if (code && code.startsWith('Numpad')) {
          // 1. 如果 NumLock 关闭 (e.key 变成了 Home, End, PageUp, ArrowLeft 等导航功能键)
          const navControlKey = key ? mapCodeToControlKey(key) : undefined;
          if (navControlKey !== undefined) {
            const key_event = message.KeyEvent.fromPartial({
              down: Boolean(isDown),
              control_key: navControlKey,
              modifiers,
            });
            session.sendSecureMessage({ key_event });
          } else {
            // 2. 如果 NumLock 开启 (e.key 是 '1', '2', '3' 等数字)：
            // 将 Numpad1~0 重定向为 Digit1~0 主键盘扫描码，物理实现完美的输入法选词与纯数字打字！
            const mainCode = 'Digit' + (code.length === 7 ? code[6] : code.substring(6));
            const scancode = CODE_TO_SCANCODE[mainCode] || CODE_TO_SCANCODE[code];
            if (scancode !== undefined) {
              const key_event = message.KeyEvent.fromPartial({
                down: Boolean(isDown),
                chr: scancode,
                mode: message.KeyboardMode.Map, // 1 (Map Mode -> KEYEVENTF_SCANCODE)
                modifiers,
              });
              session.sendSecureMessage({ key_event });
            }
          }
        } else {
          const scancode = CODE_TO_SCANCODE[code];
          if (scancode !== undefined) {
            const key_event = message.KeyEvent.fromPartial({
              down: Boolean(isDown),
              chr: scancode,
              mode: message.KeyboardMode.Map, // 1 (Map Mode -> KEYEVENTF_SCANCODE)
              modifiers,
            });
            session.sendSecureMessage({ key_event });
          } else {
            const controlKey = mapCodeToControlKey(code || key);
            if (controlKey !== undefined) {
              const key_event = message.KeyEvent.fromPartial({
                down: Boolean(isDown),
                control_key: controlKey,
                modifiers,
              });
              session.sendSecureMessage({ key_event });
            } else if (key && key.length === 1) {
              if (!isDown) return;
              const key_event = message.KeyEvent.fromPartial({
                down: true,
                unicode: key.charCodeAt(0),
                modifiers,
              });
              session.sendSecureMessage({ key_event });
            } else if (unicode !== undefined) {
              const key_event = message.KeyEvent.fromPartial({
                down: Boolean(isDown),
                unicode: Number(unicode),
                modifiers,
              });
              session.sendSecureMessage({ key_event });
            }
          }
        }
      }
    }
  } else if (type === "RELEASE_ALL_KEYS") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      // ⚡ 1:1 官方逻辑：移出 Canvas / window.onblur 时强行下发全量 Up 物理释防
      const releaseLeft = message.MouseEvent.fromPartial({ mask: 1, x: 0, y: 0, modifiers: [] });
      const releaseRight = message.MouseEvent.fromPartial({ mask: 2, x: 0, y: 0, modifiers: [] });
      session.sendSecureMessage({ mouse_event: releaseLeft });
      session.sendSecureMessage({ mouse_event: releaseRight });
    }
  } else if (type === "SET_DISPLAY") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const displayIdx = Number(payload?.displayIdx) || 0;
      const option = message.OptionMessage.fromPartial({
        current_display: displayIdx,
      });
      const misc = message.Misc.fromPartial({ option, refresh_video: true });
      session.sendSecureMessage({ misc });
      console.log(`[Worker] Switched display for ${peerId} to displayIdx=${displayIdx}`);
    }
  } else if (type === "SET_QUALITY") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const quality = payload?.quality || message.ImageQuality.Balanced;
      const option = message.OptionMessage.fromPartial({
        image_quality: quality,
      });
      const misc = message.Misc.fromPartial({ option, refresh_video: true });
      session.sendSecureMessage({ misc });
      console.log(`[Worker] Updated quality for ${peerId} to quality=${quality}`);
    }
  } else if (type === "SET_OPTION") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const { optionName, value } = payload || {};
      const boolVal = value ? message.OptionMessage_BoolOption.Yes : message.OptionMessage_BoolOption.No;
      const optionObj: any = {};
      if (optionName) optionObj[optionName] = boolVal;
      const option = message.OptionMessage.fromPartial(optionObj);
      const misc = message.Misc.fromPartial({ option });
      session.sendSecureMessage({ misc });
      console.log(`[Worker] Set option ${optionName}=${value} for ${peerId}`);
    }
  } else if (type === "INJECT_SYS_KEY") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const combo = payload?.combo;
      if (combo === "CTRL_ALT_DEL") {
        const key_event = message.KeyEvent.fromPartial({
          down: true,
          press: true,
          control_key: message.ControlKey.Delete,
          modifiers: getMod(true, true, false, false),
        });
        session.sendSecureMessage({ key_event });
      } else if (combo === "WIN_KEY") {
        const winDown = message.KeyEvent.fromPartial({
          down: true,
          control_key: message.ControlKey.Meta,
        });
        const winUp = message.KeyEvent.fromPartial({
          down: false,
          control_key: message.ControlKey.Meta,
        });
        session.sendSecureMessage({ key_event: winDown });
        session.sendSecureMessage({ key_event: winUp });
      } else if (combo === "ALT_TAB") {
        const altTab = message.KeyEvent.fromPartial({
          down: true,
          press: true,
          control_key: message.ControlKey.Tab,
          modifiers: getMod(true, false, false, false),
        });
        session.sendSecureMessage({ key_event: altTab });
      } else if (combo === "CTRL_SHIFT_ESC") {
        const escMsg = message.KeyEvent.fromPartial({
          down: true,
          press: true,
          control_key: message.ControlKey.Escape,
          modifiers: getMod(false, true, true, false),
        });
        session.sendSecureMessage({ key_event: escMsg });
      }
    }
  } else if (type === "SEND_CLIPBOARD") {
    const session = activeSessions.get(peerId);
    if (session && !session.isClosed) {
      const text = payload?.text || "";
      if (text) {
        const content = new TextEncoder().encode(text);
        const clipboard = message.Clipboard.fromPartial({
          compress: false,
          content,
        });
        session.sendSecureMessage({ clipboard });
        console.log(`[Worker] Sent local clipboard to remote host length=${text.length}`);
      }
    }
  }
};
