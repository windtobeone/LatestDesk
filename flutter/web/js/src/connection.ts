import WebTransportSocket from "./webtransport";
import WebRtcSocket, { isWebRtcSupported } from "./webrtc";
import * as message from "./message.js";
import * as rendezvous from "./rendezvous.js";
import { loadVp9, prewarmVp9Decoder } from "./codec";
import {
  WebCodecsVideoDecoder,
  VideoCodecKind,
  detectKeyframe,
  getCachedWebCodecsCapabilities,
  probeWebCodecsCapabilities,
} from "./webcodecs";
import * as sha256 from "fast-sha256";
import * as globals from "./globals";
import { decompress, mapKey, sleep } from "./common";
import { getDefaultRendezvousHost, getEffectiveOption, resolveWsUrl } from "./custom_config";

type MsgboxCallback = (type: string, title: string, text: string) => void;
type DrawCallback = (data: Uint8Array) => void;
let iframeViewOnly = false;
let iframeDisableAudio = false;
const cursorCanvas = typeof document !== "undefined" ? document.createElement("canvas") : null;

if (typeof window !== "undefined") {
  window.addEventListener('message', (event) => {
    const data = event.data;
    if (data && data.type === 'INIT_CONN') {
      if (data.viewOnly !== undefined) {
        iframeViewOnly = !!data.viewOnly;
      }
      if (data.disableAudio !== undefined) {
        iframeDisableAudio = !!data.disableAudio;
      }
    }
  });
}

export default class Connection {
  _ws: any;
  _rzWs: any;
  _pendingWebRtc: WebRtcSocket | undefined;
  _iceResendTimers: ReturnType<typeof setTimeout>[] = [];
  _id: string;
  _hash: message.Hash | undefined;
  _msgbox: MsgboxCallback;
  _draw: DrawCallback;
  _peerInfo: message.PeerInfo | undefined;
  _firstFrame: Boolean | undefined;
  _videoDecoder: any;
  _webCodecsDecoder: WebCodecsVideoDecoder | undefined;
  _webCodecsDisabled: boolean = false;
  _activeCodecName: string = "VP9";
  _ogvLoading: boolean = false;
  _pendingOgvKeyFrame: Uint8Array | null = null;
  _ogvMissedDeltaAfterKey: boolean = false;
  _ogvWaitingForKey: boolean = true;
  _ogvInFlight: number = 0;
  _ogvConsecutiveErrors: number = 0;
  _lastOgvRefreshTs: number = 0;
  _pendingMouseMove: { x: number; y: number; modifiers: message.ControlKey[] } | null = null;
  _mouseMoveRaf: number | null = null;
  _password: Uint8Array | undefined;
  _options: any;
  _display: number;
  _rawPassword: string | undefined;
  _keyboardCaptureActive: boolean = false;
  _activeKeys: Set<string> = new Set<string>();
  _consumedShortcutCodes: Set<string> = new Set<string>();
  _passthroughShortcutCodes: Set<string> = new Set<string>();
  private _boundKeyDown?: (e: KeyboardEvent) => void;
  private _boundKeyUp?: (e: KeyboardEvent) => void;
  private _boundBlur?: () => void;
  private _boundPageHide?: () => void;
  connType: rendezvous.ConnType = rendezvous.ConnType.DEFAULT_CONN;
  isTerminalAdmin: boolean = false;
  osUsername?: string;
  osPassword?: string;
  _closed: boolean = false;
  _fpsCount: number = 0;
  _frameTimeSumMs: number = 0;
  _frameTimeCount: number = 0;
  _videoWidth: number = 0;
  _videoHeight: number = 0;
  _lastLossRate: number | null = null;
  _bytesReceived: number = 0;
  _lastDelay: number = 0;
  _targetBitrate: number = 0;
  _qualityInterval?: any;

  isViewOnly(): boolean {
    if (iframeViewOnly) {
      return true;
    }
    try {
      const hash = window.location.hash;
      const search = window.location.search;
      if (hash.indexOf('view_only=1') >= 0 || hash.indexOf('view-only=1') >= 0 ||
          search.indexOf('view_only=1') >= 0 || search.indexOf('view-only=1') >= 0) {
        return true;
      }
    } catch (e) {}

    try {
      const v = this.getOption('view_only') || this.getOption('view-only');
      if (v === true || v === 'true' || v === 'Y' || v === '1') {
        return true;
      }
    } catch (e) {}

    return false;
  }

  getOrCreateRemoteCursor(): HTMLImageElement | null {
    if (typeof document === "undefined") return null;
    let el = document.getElementById("remote-cursor") as HTMLImageElement;
    if (!el) {
      el = document.createElement("img") as HTMLImageElement;
      el.id = "remote-cursor";
      el.style.position = "absolute";
      el.style.zIndex = "999999";
      el.style.pointerEvents = "none";
      el.style.display = "none";
      document.body.appendChild(el);
    }
    return el;
  }

  updateRemoteCursorPosition(pos: any) {
    const el = this.getOrCreateRemoteCursor();
    if (!el) return;

    const showRemote = this._options["show-remote-cursor"] === true || this.isViewOnly();
    const mainCanvas = globals.canvas;

    if (!showRemote) {
      el.style.display = "none";
      return;
    }

    if (!mainCanvas) {
      el.style.display = "none";
      return;
    }

    const displayWidth = mainCanvas.width;
    const displayHeight = mainCanvas.height;
    if (!displayWidth || !displayHeight) {
      el.style.display = "none";
      return;
    }

    const winW = window.innerWidth;
    const winH = window.innerHeight;
    const scale = Math.min(winW / displayWidth, winH / displayHeight);

    const viewW = displayWidth * scale;
    const viewH = displayHeight * scale;
    const viewLeft = (winW - viewW) / 2;
    const viewTop = (winH - viewH) / 2;

    const screenX = viewLeft + (pos.x / displayWidth) * viewW;
    const screenY = viewTop + (pos.y / displayHeight) * viewH;

    const hotX = parseInt(el.dataset.hotx || "0") || 0;
    const hotY = parseInt(el.dataset.hoty || "0") || 0;

    const left = screenX - hotX * scale + (window.scrollX || 0);
    const top = screenY - hotY * scale + (window.scrollY || 0);

    el.style.transform = `translate3d(${left}px, ${top}px, 0)`;
    el.style.left = "0px";
    el.style.top = "0px";
    el.style.display = "block";
  }

  constructor() {
    this._msgbox = globals.msgbox;
    this._draw = globals.draw;
    this._id = "";
    this._display = 0;
    this._options = {};
    this.bindKeyboardHook();
  }

  async start(id: string) {
    try {
      this._closed = false;
      this.bindKeyboardHook();
      this.startQualityStats();
      await this._start(id, 0);
    } catch (e: any) {
      if (this._closed) return;
      this.close();
      this.msgbox(
        "error",
        "Connection Error",
        e.type == "close" ? "Reset by the peer" : String(e)
      );
    }
  }

  async _start(rawId: string, offlineRetryCount: number = 0): Promise<void> {
    const id = (rawId || "").trim().replace(/\s+/g, "");
    if (!this._options) {
      this._options = globals.getPeers()[id] || {};
    }
    if (!this._password) {
      const p = this.getOption("password");
      if (p) {
        try {
          this._password = Uint8Array.from(JSON.parse("[" + p + "]"));
        } catch (e) {
          console.error(e);
        }
      }
    }
    this._firstFrame = false;
    this._webCodecsDisabled = false;
    globals.resetNativeVideoState();
    await probeWebCodecsCapabilities();
    this.loadVideoDecoder();
    const uri = getDefaultUri();
    const rzWs = new WebTransportSocket(uri, true) as any;
    this._rzWs = rzWs;
    this._ws = rzWs;
    this._id = id;

    // Prepare WebRTC DataChannel offer in parallel if supported by browser
    let webrtcSock: WebRtcSocket | undefined;
    let webrtcOffer = "";
    let webrtcSessionKey = "";
    if (isWebRtcSupported()) {
      try {
        const candidateSock = new WebRtcSocket();
        const offered = await candidateSock.prepareOffer();
        webrtcSock = candidateSock;
        this._pendingWebRtc = candidateSock;
        webrtcOffer = offered.offerEndpoint;
        webrtcSessionKey = offered.sessionKey;
      } catch (offerErr) {
        console.warn("[WebRTC] Failed to prepare offer, using WebSocket relay:", offerErr);
      }
    }

    const cleanupSignaling = (closeWebRtc: boolean) => {
      if (this._iceResendTimers.length) {
        for (const t of this._iceResendTimers) clearTimeout(t);
        this._iceResendTimers = [];
      }
      if (this._rzWs) {
        try {
          this._rzWs.off("message");
          this._rzWs.close();
        } catch {}
        this._rzWs = undefined;
      }
      if (closeWebRtc && webrtcSock) {
        try {
          webrtcSock.close();
        } catch {}
        if (this._pendingWebRtc === webrtcSock) {
          this._pendingWebRtc = undefined;
        }
        webrtcSock = undefined;
      }
    };

    try {
      await rzWs.open();
    } catch (openErr) {
      console.error("[Signaling] Failed to open rendezvous socket:", openErr);
      cleanupSignaling(true);
      this.msgbox("error", "Error", "Failed to connect to rendezvous server");
      return;
    }

    // Attach incoming ICE candidate listener BEFORE sending PunchHoleRequest so
    // early peer candidates arriving in the same tick as RelayResponse are never
    // stranded in Websock._buf before the listener is registered.
    if (webrtcSock && webrtcSessionKey) {
      const activeWebRtc = webrtcSock;
      const expectedSessionKey = webrtcSessionKey;
      rzWs.on("message", (m: rendezvous.RendezvousMessage) => {
        if (
          m?.ice_candidate &&
          m.ice_candidate.session_key === expectedSessionKey &&
          m.ice_candidate.candidate
        ) {
          activeWebRtc.addRemoteCandidate(m.ice_candidate.candidate);
        }
      });
    }

    const conn_type = this.connType;
    const nat_type = rendezvous.NatType.SYMMETRIC;
    const effectiveKey = getEffectiveOption("key") || undefined;
    const punch_hole_request = rendezvous.PunchHoleRequest.fromPartial({
      id,
      licence_key: effectiveKey,
      conn_type,
      nat_type,
      token: localStorage.getItem("access_token") || undefined,
      webrtc_sdp_offer: webrtcOffer || undefined,
    });
    rzWs.sendRendezvous({ punch_hole_request });

    // Start forwarding local WebRTC ICE candidates ONLY after PunchHoleRequest registers the route on hbbs
    if (webrtcSock && webrtcSessionKey) {
      const targetId = id;
      const sk = webrtcSessionKey;
      webrtcSock.setLocalCandidateHandler((candidateJson: string) => {
        if (this._closed || !this._rzWs || this._rzWs.status() !== "open") return;
        const ice_candidate = rendezvous.IceCandidate.fromPartial({
          id: targetId,
          session_key: sk,
          candidate: candidateJson,
        });
        this._rzWs.sendRendezvous({ ice_candidate });
        // Resend once after 300ms to guard against UDP loss on the hbbs -> peer hop (matches LatestDesk)
        const timer = setTimeout(() => {
          if (!this._closed && this._rzWs && this._rzWs.status() === "open") {
            this._rzWs.sendRendezvous({ ice_candidate });
          }
        }, 300);
        this._iceResendTimers.push(timer);
      });
    }

    // Wait for PunchHoleResponse or RelayResponse while buffering any early trickle IceCandidate messages
    let msg: rendezvous.RendezvousMessage | undefined;
    try {
      const deadline = Date.now() + 12000;
      while (true) {
        const remaining = deadline - Date.now();
        if (remaining <= 0) {
          throw new Error("Timeout");
        }
        const nextMsg = (await rzWs.next(remaining)) as rendezvous.RendezvousMessage;
        if (nextMsg.ice_candidate) {
          // Already delivered synchronously via rzWs.on("message", ...) above
          continue;
        }
        msg = nextMsg;
        break;
      }
    } catch (nextErr) {
      console.error("[Signaling] Failed waiting for RendezvousMessage:", nextErr);
      cleanupSignaling(true);
      this.msgbox("error", "Error", "No response from rendezvous server");
      return;
    }

    const phr = msg?.punch_hole_response;
    const rr = msg?.relay_response;
    if (phr) {
      cleanupSignaling(true);
      if (phr?.other_failure) {
        this.msgbox("error", "Error", phr?.other_failure);
        return;
      }
      if (phr.failure != rendezvous.PunchHoleResponse_Failure.UNRECOGNIZED) {
        switch (phr?.failure) {
          case rendezvous.PunchHoleResponse_Failure.ID_NOT_EXIST:
            this.msgbox("error", "Error", "ID does not exist");
            break;
          case rendezvous.PunchHoleResponse_Failure.OFFLINE:
            if (offlineRetryCount < 1 && !this._closed) {
              console.info(
                `[Signaling] Peer ${id} reported OFFLINE, retrying once in 1500ms...`
              );
              await sleep(1500);
              if (this._closed) return;
              return this._start(id, offlineRetryCount + 1);
            }
            this.msgbox("error", "Error", "Remote desktop is offline");
            break;
          case rendezvous.PunchHoleResponse_Failure.LICENSE_MISMATCH:
            this.msgbox("error", "Error", "Key mismatch");
            break;
          case rendezvous.PunchHoleResponse_Failure.LICENSE_OVERUSE:
            this.msgbox("error", "Error", "Key overuse");
            break;
        }
      }
    } else if (rr) {
      if (!rr.version) {
        cleanupSignaling(true);
        this.msgbox("error", "Error", "Remote version is low, not support web");
        return;
      }
      if (rr.refuse_reason) {
        cleanupSignaling(true);
        this.msgbox("error", "Error", rr.refuse_reason);
        return;
      }

      // Dual-track P2: Try WebRTC DataChannel first when peer returned webrtc_sdp_answer;
      // automatically fall back to hbbr WebSocket relay on timeout, failure, or DTLS mismatch.
      if (webrtcSock && rr.webrtc_sdp_answer) {
        const activeWebRtc = webrtcSock;
        let webrtcConnected = false;
        try {
          await activeWebRtc.applyAnswerAndWaitOpen(rr.webrtc_sdp_answer, 2800);
          cleanupSignaling(false);
          this._pendingWebRtc = undefined;
          this._ws = activeWebRtc;
          const secure = await this.secure(rr.pk, activeWebRtc.remoteDtlsFingerprint);
          if (!secure) {
            throw new Error("WebRTC DTLS identity verification failed (fail-closed)");
          }
          const direct = await activeWebRtc.isDirectConnection();
          if ((globalThis as any).__JL_DEBUG_WEBRTC__ || (globalThis as any).__JL_DEBUG_WS__) {
            console.info(
              `[WebRTC] Connected (secure=true, direct=${direct}, latency=${activeWebRtc.latency()}ms)`
            );
          }
          globals.pushEvent("connection_ready", {
            secure: true,
            direct,
            stream_type: direct ? "WebRTC (Direct)" : "WebRTC (Relay)",
          });
          webrtcConnected = true;
        } catch (webrtcErr) {
          cleanupSignaling(true);
          if (this._closed) return;
          console.warn(
            "[WebRTC] Direct path did not complete, falling back to WebSocket relay:",
            webrtcErr
          );
        }
        if (webrtcConnected) {
          await this.msgLoop();
          return;
        }
      } else {
        cleanupSignaling(true);
      }

      await this.connectRelay(rr);
    } else {
      cleanupSignaling(true);
      console.error("[Signaling] Unexpected RendezvousMessage without phr or rr:", msg);
    }
  }

  async connectRelay(rr: rendezvous.RelayResponse) {
    const pk = rr.pk;
    let uri = rr.relay_server;
    if (uri) {
      uri = getrUriFromRs(uri, true, 2);
    } else {
      uri = getDefaultUri(true);
    }
    const uuid = rr.uuid;
    const ws = new WebTransportSocket(uri, false) as any;
    try {
      await ws.open();
    } catch (relayOpenErr) {
      console.error("[Relay] Failed to open relay socket:", relayOpenErr);
      this.msgbox("error", "Error", "Failed to connect to relay server");
      return;
    }
    this._ws = ws;
    const request_relay = rendezvous.RequestRelay.fromPartial({
      licence_key: getEffectiveOption("key") || undefined,
      uuid,
      conn_type: this.connType,
    });
    ws.sendRendezvous({ request_relay });

    const secure = (await this.secure(pk)) || false;
    globals.pushEvent("connection_ready", {
      secure,
      direct: false,
      stream_type: "WebSocket (Relay)",
    });
    await this.msgLoop();
  }

  async secure(
    pk: Uint8Array | undefined,
    expectedRemoteDtlsFingerprint?: string
  ): Promise<boolean | undefined> {
    const requireDtlsBinding = Boolean(expectedRemoteDtlsFingerprint);
    if (pk) {
      const serverKey = getEffectiveOption("key");
      try {
        if (serverKey) {
          pk = await globals.verify(pk, serverKey);
        } else {
          pk = undefined;
        }
        if (pk) {
          const idpk = message.IdPk.decode(pk);
          if (idpk.id == this._id) {
            pk = idpk.pk;
          } else {
            pk = undefined;
          }
        }
        if (pk?.length != 32) {
          pk = undefined;
        }
      } catch (e) {
        console.error(e);
        pk = undefined;
      }
      if (!pk)
        console.error(
          "Handshake failed: invalid public key from rendezvous server"
        );
    }
    if (!pk) {
      if (requireDtlsBinding) {
        console.error("WebRTC handshake failed: missing verified peer pk");
        return false;
      }
      // send an empty message out in case server is setting up secure and waiting for first message
      const public_key = message.PublicKey.fromPartial({});
      this._ws?.sendMessage({ public_key });
      return;
    }
    const msg = (await this._ws?.next()) as message.Message;
    let signedId: any = msg?.signed_id;
    if (!signedId) {
      console.error("Handshake failed: invalid message type");
      if (requireDtlsBinding) return false;
      const public_key = message.PublicKey.fromPartial({});
      this._ws?.sendMessage({ public_key });
      return;
    }
    try {
      signedId = await globals.verify(signedId.id, Uint8Array.from(pk!));
    } catch (e) {
      console.error(e);
      if (requireDtlsBinding) return false;
      // fall back to non-secure connection in case pk mismatch
      console.error("pk mismatch, fall back to non-secure");
      const public_key = message.PublicKey.fromPartial({});
      this._ws?.sendMessage({ public_key });
      return;
    }
    const idpk = message.IdPk.decode(signedId);
    const id = idpk.id;
    const theirPk = idpk.pk;
    if (id != this._id!) {
      console.error("Handshake failed: sign failure");
      if (requireDtlsBinding) return false;
      const public_key = message.PublicKey.fromPartial({});
      this._ws?.sendMessage({ public_key });
      return;
    }
    if (theirPk.length != 32) {
      console.error(
        "Handshake failed: invalid public box key length from peer"
      );
      if (requireDtlsBinding) return false;
      const public_key = message.PublicKey.fromPartial({});
      this._ws?.sendMessage({ public_key });
      return;
    }
    if (requireDtlsBinding) {
      const signedFp = (idpk.dtls_fingerprint || "").trim().toLowerCase();
      const actualFp = (expectedRemoteDtlsFingerprint || "").trim().toLowerCase();
      if (!signedFp || signedFp !== actualFp) {
        console.error(
          `WebRTC handshake failed: DTLS fingerprint mismatch (signed=${signedFp || "<empty>"}, actual=${actualFp})`
        );
        return false;
      }
    }
    const [mySk, asymmetric_value] = globals.genBoxKeyPair();
    const secret_key = globals.genSecretKey();
    const symmetric_value = globals.seal(secret_key, theirPk, mySk);
    const public_key = message.PublicKey.fromPartial({
      asymmetric_value,
      symmetric_value,
    });
    this._ws?.sendMessage({ public_key });
    this._ws?.setSecretKey(secret_key);
    return true;
  }

  async msgLoop() {
    while (true) {
      const msg = (await this._ws?.next()) as message.Message;
      if (msg?.hash) {
        this._hash = msg?.hash;
        if (this.isTerminalAdmin && (!this.osUsername || !this.osPassword)) {
          if (!this._password) {
            this.msgbox("terminal-admin-login-password", "", "");
          } else {
            this.msgbox("terminal-admin-login", "", "");
          }
          continue;
        }
        if (!this._password)
          this.msgbox("input-password", "Password Required", "");
        this.login();
      } else if (msg?.test_delay) {
        const test_delay = msg?.test_delay;
        if (test_delay.last_delay != null) {
          this._lastDelay = test_delay.last_delay;
        }
        if (test_delay.target_bitrate != null) {
          this._targetBitrate = test_delay.target_bitrate;
        }
        if (!test_delay.from_client) {
          this._ws?.sendMessage({ test_delay });
        }
      } else if (msg?.login_response) {
        const r = msg?.login_response;
        if (r.error) {
          if (r.error == "Wrong Password") {
            this._password = undefined;
            this.msgbox(
              "re-input-password",
              r.error,
              "Do you want to enter again?"
            );
          } else {
            this.msgbox("error", "Login Error", r.error);
          }
        } else if (r.peer_info) {
          this.handlePeerInfo(r.peer_info);
          setTimeout(() => {
            if (!this._closed) {
              try { this.inputMouse(0, 0, 0); } catch(e){}
            }
          }, 50);
        }
      } else if (msg?.peer_info) {
        this.handlePeerInfo(msg.peer_info);
        setTimeout(() => {
          if (!this._closed) {
            try { this.inputMouse(0, 0, 0); } catch(e){}
          }
        }, 50);
      } else if (msg?.video_frame) {
        this.handleVideoFrame(msg?.video_frame!);
      } else if (msg?.clipboard) {
        const cb = msg?.clipboard;
        if (cb.compress) {
          const c = await decompress(cb.content);
          if (!c) continue;
          cb.content = c;
        }
        try {
          globals.copyToClipboard(new TextDecoder().decode(cb.content));
        } catch (e) {
          console.error(e);
        }
        // globals.pushEvent("clipboard", cb);
      } else if ((msg as any)?.back_notification) {
        const bn = (msg as any).back_notification;
        if (bn.privacy_mode_state !== undefined) {
          const state = bn.privacy_mode_state;
          const on = (state === 4 || state === 2 || state === "PrvOnSucceeded" || state === "PrvOnByOther"); // PrvOnSucceeded = 4, PrvOnByOther = 2
          this.setOption("privacy-mode", on);
          if (on && bn.impl_key) {
            this.setOption("privacy-mode-impl-key", bn.impl_key);
          } else {
            this.setOption("privacy-mode-impl-key", undefined);
          }
          globals.pushEvent("update_privacy_mode", {});
        }
        if (bn.block_input_state !== undefined) {
          const state = bn.block_input_state;
          const on = (state === 2 || state === "BlkOnSucceeded"); // BlkOnSucceeded = 2
          globals.pushEvent("update_block_input_state", { input_state: on ? "on" : "off" });
        }
      } else if (msg?.terminal_response) {
        await this.dispatchTerminalResponse(msg.terminal_response);
      } else if (msg?.cursor_data) {
        const cd = msg?.cursor_data;
        const c = await decompress(cd.colors);
        if (!c) continue;
        cd.colors = c;
        globals.pushEvent("cursor_data", cd);
        if (cursorCanvas) {
          let ctx = cursorCanvas.getContext("2d");
          cursorCanvas.width = cd.width;
          cursorCanvas.height = cd.height;
          let imgData = new ImageData(
            new Uint8ClampedArray(c),
            cd.width,
            cd.height
          );
          ctx?.clearRect(0, 0, cd.width, cd.height);
          ctx?.putImageData(imgData, 0, 0);
          let url = cursorCanvas.toDataURL();
          const el = this.getOrCreateRemoteCursor();
          if (el) {
            el.src = url;
            el.dataset.hotx = cd.hotx.toString();
            el.dataset.hoty = cd.hoty.toString();
            el.dataset.width = cd.width.toString();
            el.dataset.height = cd.height.toString();
          }
        }
      } else if (msg?.cursor_id) {
        globals.pushEvent("cursor_id", { id: msg?.cursor_id });
      } else if (msg?.cursor_position) {
        globals.pushEvent("cursor_position", msg?.cursor_position);
        this.updateRemoteCursorPosition(msg.cursor_position);
      } else if (msg?.misc) {
        if (!this.handleMisc(msg?.misc)) break;
      } else if (msg?.audio_frame) {
        globals.playAudio(msg?.audio_frame.data);
      }
    }
  }

  msgbox(type_: string, title: string, text: string) {
    this._msgbox?.(type_, title, text);
  }

  draw(frame: any) {
    if (this._draw) {
      this._draw(frame);
    } else {
      globals.draw(frame);
    }
  }

  close(fromRemote = false) {
    if (this._closed) return;
    // Gracefully notify remote peer via Misc.CloseReason before closing the data channel so the
    // peer tears down this session in <1ms instead of leaving a 5-12s WebRTC zombie session.
    if (!fromRemote && this._ws && this._ws !== this._rzWs) {
      try {
        const misc = message.Misc.fromPartial({ close_reason: "Closed by client" });
        this._ws.sendMessage({ misc });
      } catch {}
    }
    this._closed = true;
    this.unbindKeyboardHook();
    if (this._boundPageHide && typeof window !== "undefined") {
      window.removeEventListener("pagehide", this._boundPageHide);
      this._boundPageHide = undefined;
    }
    if (globals.isBrowserFullscreen()) {
      globals.setBrowserFullscreen(false);
    } else if (
      typeof navigator !== "undefined" &&
      (navigator as any).keyboard &&
      typeof (navigator as any).keyboard.unlock === "function"
    ) {
      try {
        (navigator as any).keyboard.unlock();
      } catch {}
    }
    this._pendingMouseMove = null;
    if (this._mouseMoveRaf !== null && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(this._mouseMoveRaf);
      this._mouseMoveRaf = null;
    }
    if (this._iceResendTimers.length) {
      for (const t of this._iceResendTimers) clearTimeout(t);
      this._iceResendTimers = [];
    }
    if (this._qualityInterval) {
      clearInterval(this._qualityInterval);
      this._qualityInterval = undefined;
    }
    if (this._rzWs) {
      try {
        this._rzWs.off("message");
        this._rzWs.close();
      } catch {}
      this._rzWs = undefined;
    }
    if (this._pendingWebRtc) {
      try {
        this._pendingWebRtc.close();
      } catch {}
      this._pendingWebRtc = undefined;
    }
    this._ws?.close();
    this._webCodecsDecoder?.close();
    this._webCodecsDecoder = undefined;
    this._videoDecoder?.close();
    this._videoDecoder = undefined;
    this._pendingOgvKeyFrame = null;
    this._ogvMissedDeltaAfterKey = false;
    this._ogvWaitingForKey = true;
    this._ogvInFlight = 0;
    this._ogvConsecutiveErrors = 0;
    globals.resetNativeVideoState();
    // Lazily replenish a fresh standby VP9 WASM Worker after disconnect (not during connect startup)
    const wcCaps = getCachedWebCodecsCapabilities();
    if (!wcCaps?.vp9) {
      setTimeout(() => prewarmVp9Decoder(), 150);
    }
    if (typeof document !== "undefined") {
      const el = document.getElementById("remote-cursor");
      if (el) el.style.display = "none";
    }
  }

  startQualityStats() {
    if (this._qualityInterval) {
      clearInterval(this._qualityInterval);
    }
    this._qualityInterval = setInterval(() => {
      if (this._closed) {
        clearInterval(this._qualityInterval);
        this._qualityInterval = undefined;
        return;
      }
      let bytes = 0;
      if (this._ws) {
        bytes += this._ws.bytesReceived;
        this._ws.bytesReceived = 0;
      }
      if (bytes === 0) {
        bytes = this._bytesReceived;
      }
      
      const speedKB = bytes / 1024;
      const speedStr = `${speedKB.toFixed(2)}kB/s`;
      
      const isTerminal = this.connType === 5;
      const fps = this._fpsCount;
      const fpsStr = isTerminal
        ? JSON.stringify({ "0": "-" })
        : JSON.stringify({ "0": fps.toString() });

      const frameMsStr =
        !isTerminal && this._frameTimeCount > 0
          ? (this._frameTimeSumMs / this._frameTimeCount).toFixed(1)
          : "";
      const lossRateStr =
        this._lastLossRate !== null && Number.isFinite(this._lastLossRate)
          ? this._lastLossRate.toFixed(1)
          : "";
      const resolutionStr =
        !isTerminal && this._videoWidth > 0 && this._videoHeight > 0
          ? `${this._videoWidth}x${this._videoHeight}`
          : "";

      globals.pushEvent("update_quality_status", {
        speed: speedStr,
        fps: fpsStr,
        delay: this._lastDelay ? `${this._lastDelay}` : "0",
        target_bitrate: this._targetBitrate ? `${this._targetBitrate}` : "-",
        codec_format: this._activeCodecName,
        chroma: "4:2:0",
        frame_ms: frameMsStr,
        loss_rate: lossRateStr,
        resolution: resolutionStr,
      });

      this._bytesReceived = 0;
      this._fpsCount = 0;
      this._frameTimeSumMs = 0;
      this._frameTimeCount = 0;

      // Refresh WebRTC transport packet-loss stats asynchronously for next tick
      if (this._ws && typeof this._ws.getPacketLossRate === "function") {
        this._ws
          .getPacketLossRate()
          .then((rate: number | null) => {
            if (!this._closed) this._lastLossRate = rate;
          })
          .catch(() => {});
      } else {
        this._lastLossRate = null;
      }
    }, 1000);
  }

  refresh() {
    const misc = message.Misc.fromPartial({ refresh_video: true });
    this._ws?.sendMessage({ misc });
  }

  setMsgbox(callback: MsgboxCallback) {
    this._msgbox = callback;
  }

  setDraw(callback: DrawCallback) {
    this._draw = callback;
  }

  login(password: string | undefined = undefined) {
    if (password) {
      const salt = this._hash?.salt;
      let p = hash([password, salt!]);
      this._password = p;
      const challenge = this._hash?.challenge;
      p = hash([p, challenge!]);
      this.msgbox("connecting", "Connecting...", "Logging in...");
      this._sendLoginMessage(p);
    } else {
      let p = this._password;
      if (p) {
        const challenge = this._hash?.challenge;
        p = hash([p, challenge!]);
      }
      this._sendLoginMessage(p);
    }
  }

  async reconnect() {
    this.close();
    await this.start(this._id);
  }

  _sendLoginMessage(password: Uint8Array | undefined = undefined) {
    const loginRequestInit: any = {
      username: this._id!,
      my_id: "web", // to-do
      my_name: "web", // to-do
      password,
      option: this.getOptionMessage(),
      video_ack_required: true,
    };

    if (this.connType === 5) { // ConnType.TERMINAL
      loginRequestInit.terminal = { service_id: "" };
    } else if (this.connType === 1) { // ConnType.FILE_TRANSFER
      loginRequestInit.file_transfer = { dir: "", show_hidden: false };
    } else if (this.connType === 4) { // ConnType.VIEW_CAMERA
      loginRequestInit.view_camera = {};
    }

    if (this.osUsername || this.osPassword) {
      loginRequestInit.os_login = {
        username: this.osUsername || "",
        password: this.osPassword || ""
      };
    }

    const login_request = message.LoginRequest.fromPartial(loginRequestInit);
    this._ws?.sendMessage({ login_request });
  }

  getOptionMessage(): message.OptionMessage | undefined {
    let n = 0;
    const msg = message.OptionMessage.fromPartial({});
    const quality = this.getImageQuality();
    const yes = message.OptionMessage_BoolOption.Yes;
    if (quality === "custom") {
      msg.image_quality = message.ImageQuality.NotSet;
      
      const custom_quality_val = this.getOption("custom_image_quality");
      const custom_quality = custom_quality_val ? parseInt(custom_quality_val) : 50;
      msg.custom_image_quality = custom_quality << 8;

      const custom_fps_val = this.getOption("custom-fps");
      const custom_fps = custom_fps_val ? parseInt(custom_fps_val) : 30;
      msg.custom_fps = custom_fps;
      n += 1;
    } else {
      const q = this.getImageQualityEnum(quality, true);
      if (q != undefined) {
        msg.image_quality = q;
        n += 1;
      }
    }
    msg.show_remote_cursor = yes;
    n += 1;
    if (this.getOption("lock-after-session-end")) {
      msg.lock_after_session_end = yes;
      n += 1;
    }
    if (this.getOption("privacy-mode")) {
      msg.privacy_mode = yes;
      n += 1;
    }
    if (this.getOption("disable-audio") || iframeDisableAudio) {
      msg.disable_audio = yes;
      n += 1;
    }
    if (this.getOption("disable-clipboard")) {
      msg.disable_clipboard = yes;
      n += 1;
    }
    const wcCaps = getCachedWebCodecsCapabilities();
    if (wcCaps?.available && !this._webCodecsDisabled) {
      msg.supported_decoding = message.SupportedDecoding.fromPartial({
        ability_vp9: 1,
        ability_h264: wcCaps.h264 ? 1 : 0,
        ability_h265: wcCaps.h265 ? 1 : 0,
        ability_av1: wcCaps.av1 ? 1 : 0,
        ability_vp8: 0,
        prefer: message.SupportedDecoding_PreferCodec.Auto,
      });
      n += 1;
    }
    return n > 0 ? msg : undefined;
  }

  sendVideoReceived() {
    const misc = message.Misc.fromPartial({ video_received: true });
    this._ws?.sendMessage({ misc });
  }

  private _requestOgvKeyFrameThrottled(forceVp9Option = false) {
    if (this._closed) return;
    const now = Date.now();
    if (now - this._lastOgvRefreshTs < 400) return;
    this._lastOgvRefreshTs = now;
    if (forceVp9Option) {
      const option = message.OptionMessage.fromPartial({
        supported_decoding: message.SupportedDecoding.fromPartial({
          ability_vp9: 1,
          ability_h264: 0,
          ability_h265: 0,
          ability_av1: 0,
          ability_vp8: 0,
          prefer: message.SupportedDecoding_PreferCodec.VP9,
        }),
      });
      const misc = message.Misc.fromPartial({ option });
      this._ws?.sendMessage({ misc });
    }
    this.refresh();
  }

  private _decodeOgvBatch(dec: any, rawFrames: Uint8Array[], sendAck: boolean) {
    let i = 0;
    const n = rawFrames.length;
    if (n === 0) {
      if (sendAck) this.sendVideoReceived();
      return;
    }
    // Pipeline early ACK when the ogv.js Worker queue is not backed up so the remote host can
    // capture/encode frame N+1 in parallel while WASM decodes frame N; defer ACK to callback
    // when >= 2 frames are already in flight for natural backpressure.
    const earlyAck = sendAck && this._ogvInFlight < 2;
    if (earlyAck) {
      this.sendVideoReceived();
    }
    this._ogvInFlight += n;
    for (let k = 0; k < n; k++) {
      const buf = rawFrames[k];
      const t0 = performance.now();
      try {
        dec.processFrame(buf.slice(0).buffer, (ok: any) => {
          this._ogvInFlight = Math.max(0, this._ogvInFlight - 1);
          i++;
          if (this._closed || this._videoDecoder !== dec) return;
          if (sendAck && !earlyAck && i == n) this.sendVideoReceived();
          if (!ok) {
            // Only self-heal after consecutive decode failures so a single non-visible/alt-ref
            // VP9 packet never triggers an unnecessary encoder SWITCH on the remote host.
            this._ogvConsecutiveErrors += 1;
            if (this._ogvConsecutiveErrors >= 3) {
              this._ogvConsecutiveErrors = 0;
              this._ogvWaitingForKey = true;
              this._requestOgvKeyFrameThrottled(false);
            }
            return;
          }
          this._ogvConsecutiveErrors = 0;
          if (dec.frameBuffer && n == i) {
            this._fpsCount += 1;
            const fb = dec.frameBuffer;
            const w = fb?.format?.displayWidth || fb?.format?.width || 0;
            const h = fb?.format?.displayHeight || fb?.format?.height || 0;
            if (w > 0 && h > 0) {
              this._videoWidth = w;
              this._videoHeight = h;
            }
            this.draw(fb);
            const dt = performance.now() - t0;
            if (dt >= 0 && dt < 5000) {
              this._frameTimeSumMs += dt;
              this._frameTimeCount += 1;
            }
          }
        });
      } catch (err) {
        this._ogvInFlight = Math.max(0, this._ogvInFlight - 1);
        i++;
        console.error("[ogv] processFrame threw:", err);
        if (!this._closed && this._videoDecoder === dec) {
          if (sendAck && !earlyAck && i == n) this.sendVideoReceived();
          this._ogvWaitingForKey = true;
          this._requestOgvKeyFrameThrottled(false);
        }
      }
    }
  }

  private _ensureOgvDecoder() {
    if (this._videoDecoder || this._ogvLoading) return;
    this._ogvLoading = true;
    loadVp9((decoder: any) => {
      this._ogvLoading = false;
      if (!decoder) {
        return;
      }
      if (this._closed) {
        this._pendingOgvKeyFrame = null;
        this._ogvMissedDeltaAfterKey = false;
        try { decoder?.close(); } catch {}
        return;
      }
      this._videoDecoder = decoder;
      this._ogvInFlight = 0;
      this._ogvConsecutiveErrors = 0;
      const kf = this._pendingOgvKeyFrame;
      const missedDeltas = this._ogvMissedDeltaAfterKey;
      this._pendingOgvKeyFrame = null;
      this._ogvMissedDeltaAfterKey = false;

      if (kf) {
        // Render cached initial keyframe immediately; if any intermediate deltas were skipped
        // while ogv.js was initializing, request a fresh keyframe so subsequent deltas stay intact.
        this._ogvWaitingForKey = missedDeltas;
        this._decodeOgvBatch(decoder, [kf], false);
        if (missedDeltas) {
          this._requestOgvKeyFrameThrottled(false);
        }
      } else if (this._firstFrame) {
        this._ogvWaitingForKey = true;
        this._requestOgvKeyFrameThrottled(false);
      }
    });
  }

  private _handleWebCodecsFallback(failedCodec: VideoCodecKind) {
    const firstFallback = !this._webCodecsDisabled;
    this._webCodecsDisabled = true;
    if (firstFallback) {
      this._webCodecsDecoder?.close();
      this._webCodecsDecoder = undefined;
      this._activeCodecName = "VP9 (WASM)";
      this._ogvWaitingForKey = true;
      this._ensureOgvDecoder();
    }
    this._requestOgvKeyFrameThrottled(failedCodec !== "vp9");
  }

  handleVideoFrame(vf: message.VideoFrame) {
    if (!this._firstFrame) {
      this.msgbox("", "", "");
      this._firstFrame = true;
    }

    const encodedEntry: [VideoCodecKind, message.EncodedVideoFrames | undefined, string] | null =
      vf.h264s
        ? ["h264", vf.h264s, "H.264 (HW)"]
        : vf.av1s
        ? ["av1", vf.av1s, "AV1 (HW)"]
        : vf.h265s
        ? ["h265", vf.h265s, "H.265 (HW)"]
        : vf.vp9s
        ? ["vp9", vf.vp9s, "VP9 (HW)"]
        : null;

    if (!encodedEntry || !encodedEntry[1]?.frames?.length) {
      if ((vf as any).vp8s?.frames?.length) {
        this.sendVideoReceived();
        this._requestOgvKeyFrameThrottled(true);
      }
      return;
    }

    const [codecKind, encoded, hwLabel] = encodedEntry;
    const frames = encoded.frames;
    for (let k = 0; k < frames.length; k++) {
      const d = frames[k].data;
      if (d) this._bytesReceived += d.length;
    }

    // Fast path: hardware-accelerated WebCodecs VideoDecoder (H.264 / H.265 / AV1 / VP9)
    if (
      !this._webCodecsDisabled &&
      this._webCodecsDecoder &&
      this._webCodecsDecoder.isCodecSupported(codecKind)
    ) {
      this._activeCodecName = hwLabel;
      let anySubmitted = false;
      for (let k = 0; k < frames.length; k++) {
        const f = frames[k];
        if (!f.data || f.data.length === 0) continue;
        const ok = this._webCodecsDecoder.decode(
          codecKind,
          f.data,
          f.key,
          typeof f.pts === "number" && f.pts > 0 ? f.pts : undefined
        );
        if (ok) anySubmitted = true;
      }
      if (anySubmitted) {
        this.sendVideoReceived();
        return;
      }
    }

    // Fallback path: ogv.js SIMD WASM VP9 decoder
    if (vf.vp9s) {
      this._activeCodecName = "VP9 (WASM)";
      const dec = this._videoDecoder;
      if (!dec) {
        // Always ACK immediately so the remote peer's video_ack_required gate never stalls for 3s
        // while ogv.js finishes async WASM startup. Keep only the latest clean keyframe; if deltas
        // follow while loading, request a fresh keyframe once the decoder is ready.
        this.sendVideoReceived();
        for (let k = 0; k < frames.length; k++) {
          const f = frames[k];
          if (!f.data || f.data.length === 0) continue;
          if (detectKeyframe("vp9", f.data, f.key)) {
            this._pendingOgvKeyFrame = f.data.slice(0);
            this._ogvMissedDeltaAfterKey = false;
          } else if (this._pendingOgvKeyFrame) {
            this._ogvMissedDeltaAfterKey = true;
          }
        }
        this._ensureOgvDecoder();
        return;
      }

      let startIdx = 0;
      let hasKey = false;
      for (let k = 0; k < frames.length; k++) {
        const f = frames[k];
        if (f.data && f.data.length > 0 && detectKeyframe("vp9", f.data, f.key)) {
          startIdx = k;
          hasKey = true;
          break;
        }
      }

      if (this._ogvWaitingForKey) {
        if (!hasKey) {
          this.sendVideoReceived();
          this._requestOgvKeyFrameThrottled(false);
          return;
        }
        this._ogvWaitingForKey = false;
      } else if (this._ogvInFlight >= 4 && !hasKey) {
        // Backpressure guard for single-threaded WASM VP9: drop stale deltas & recover via keyframe
        this._ogvWaitingForKey = true;
        this.sendVideoReceived();
        this._requestOgvKeyFrameThrottled(false);
        return;
      }

      const rawFrames: Uint8Array[] = [];
      for (let k = startIdx; k < frames.length; k++) {
        const d = frames[k].data;
        if (d && d.length > 0) rawFrames.push(d);
      }
      this._decodeOgvBatch(dec, rawFrames, true);
    } else {
      // Peer sent non-VP9 frame after WebCodecs was unavailable/disabled -> ACK & negotiate downgrade to VP9
      this.sendVideoReceived();
      this._handleWebCodecsFallback(codecKind);
    }
  }

  handlePeerInfo(pi: message.PeerInfo) {
    this._peerInfo = pi;
    if (this.connType !== 5 && this.connType !== 1 && pi.displays.length == 0) {
      this.msgbox("error", "Remote Error", "No Display");
      return;
    }
    this.msgbox("success", "Successful", "Connected, waiting for image...");
    globals.pushEvent("peer_info", pi);
    // Send an immediate RTT probe so server VIDEO_QOS ramps up quickly from INIT_FPS (15)
    try {
      this._ws?.sendMessage({
        test_delay: message.TestDelay.fromPartial({ from_client: true, time: Date.now() }),
      });
    } catch {}
    const p = this.shouldAutoLogin();
    if (p) this.inputOsPassword(p);
    const username = this.getOption("info")?.username;
    if (username && !pi.username) pi.username = username;
    this.setOption("info", pi);
    if (this.getRemember()) {
      if (this._password?.length) {
        const p = this._password.toString();
        if (p != this.getOption("password")) {
          this.setOption("password", p);
        }
      }
    } else {
      this.setOption("password", undefined);
    }
  }

  shouldAutoLogin(): string {
    const l = this.getOption("lock-after-session-end");
    const a = !!this.getOption("auto-login");
    const p = this.getOption("os-password");
    if (p && l && a) {
      return p;
    }
    return "";
  }

  handleMisc(misc: message.Misc): boolean {
    if (misc.audio_format) {
      globals.initAudio(
        misc.audio_format.channels,
        misc.audio_format.sample_rate
      );
    } else if (misc.chat_message) {
      globals.pushEvent("chat", { text: misc.chat_message.text });
    } else if (misc.permission_info) {
      const p = misc.permission_info;
      let name;
      switch (p.permission) {
        case message.PermissionInfo_Permission.Keyboard:
          name = "keyboard";
          break;
        case message.PermissionInfo_Permission.Clipboard:
          name = "clipboard";
          break;
        case message.PermissionInfo_Permission.Audio:
          name = "audio";
          break;
        default:
          return true;
      }
      globals.pushEvent("permission", { [name]: p.enabled });
    } else if (misc.switch_display) {
      globals.resetNativeVideoState();
      this.loadVideoDecoder();
      globals.pushEvent("switch_display", misc.switch_display);
    } else if (misc.close_reason) {
      this.msgbox("error", "Connection Error", misc.close_reason);
      this.close(true);
      return false;
    }
    return true;
  }

  getRemember(): Boolean {
    return this._options["remember"] || false;
  }

  setRemember(v: Boolean) {
    this.setOption("remember", v);
  }

  getOption(name: string): any {
    if (!this._options) {
      this._options = {};
    }
    if (this._id && Object.keys(this._options).length === 0) {
      this._options = globals.getPeers()[this._id] || {};
    }
    return this._options[name];
  }

  setOption(name: string, value: any) {
    if (!this._options) {
      this._options = {};
    }
    if (this._id && Object.keys(this._options).length === 0) {
      this._options = globals.getPeers()[this._id] || {};
    }
    if (value == undefined) {
      delete this._options[name];
    } else {
      this._options[name] = value;
    }
    this._options["tm"] = new Date().getTime();
    if (this._id) {
      const peers = globals.getPeers();
      peers[this._id] = this._options;
      localStorage.setItem("peers", JSON.stringify(peers));
    }
  }

  inputKey(
    name: string,
    down: boolean,
    press: boolean,
    alt: Boolean,
    ctrl: Boolean,
    shift: Boolean,
    command: Boolean
  ) {
    if (this.isViewOnly()) return;
    const key_event = mapKey(name, globals.isDesktop());
    if (!key_event) return;
    if (alt && (name == "VK_MENU" || name == "RAlt")) {
      alt = false;
    }
    if (ctrl && (name == "VK_CONTROL" || name == "RControl")) {
      ctrl = false;
    }
    if (shift && (name == "VK_SHIFT" || name == "RShift")) {
      shift = false;
    }
    if (command && (name == "Meta" || name == "RWin")) {
      command = false;
    }
    key_event.down = down;
    key_event.press = press;
    key_event.modifiers = this.getMod(alt, ctrl, shift, command);
    this._ws?.sendMessage({ key_event });
  }

  ctrlAltDel() {
    if (this.isViewOnly()) return;
    const key_event = message.KeyEvent.fromPartial({ down: true });
    if (this._peerInfo?.platform == "Windows") {
      key_event.control_key = message.ControlKey.CtrlAltDel;
    } else {
      key_event.control_key = message.ControlKey.Delete;
      key_event.modifiers = this.getMod(true, true, false, false);
    }
    this._ws?.sendMessage({ key_event });
  }

  inputString(seq: string) {
    if (this.isViewOnly()) return;
    const key_event = message.KeyEvent.fromPartial({ seq });
    this._ws?.sendMessage({ key_event });
  }

  switchDisplay(display: number) {
    this._display = display;
    const switch_display = message.SwitchDisplay.fromPartial({ display });
    const misc = message.Misc.fromPartial({ switch_display });
    this._ws?.sendMessage({ misc });
  }

  changeResolution(width: number, height: number) {
    const display = this._display !== undefined ? this._display : 0;
    const resolution = message.Resolution.fromPartial({ width, height });
    const change_display_resolution = message.DisplayResolution.fromPartial({ display, resolution });
    const change_resolution = resolution;
    const misc = message.Misc.fromPartial({ change_resolution, change_display_resolution });
    this._ws?.sendMessage({ misc });
  }

  async inputOsPassword(seq: string) {
    if (this.isViewOnly()) return;
    this.inputMouse();
    await sleep(50);
    this.inputMouse(0, 3, 3);
    await sleep(50);
    this.inputMouse(1 | (1 << 3));
    this.inputMouse(2 | (1 << 3));
    await sleep(1200);
    const key_event = message.KeyEvent.fromPartial({ press: true, seq });
    this._ws?.sendMessage({ key_event });
  }

  lockScreen() {
    if (this.isViewOnly()) return;
    const key_event = message.KeyEvent.fromPartial({
      down: true,
      control_key: message.ControlKey.LockScreen,
    });
    this._ws?.sendMessage({ key_event });
  }

  getMod(alt: Boolean, ctrl: Boolean, shift: Boolean, command: Boolean) {
    const mod: message.ControlKey[] = [];
    if (alt) mod.push(message.ControlKey.Alt);
    if (ctrl) mod.push(message.ControlKey.Control);
    if (shift) mod.push(message.ControlKey.Shift);
    if (command) mod.push(message.ControlKey.Meta);
    return mod;
  }

  private _flushPendingMouseMove() {
    if (this._mouseMoveRaf !== null && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(this._mouseMoveRaf);
      this._mouseMoveRaf = null;
    }
    const pending = this._pendingMouseMove;
    if (!pending) return;
    this._pendingMouseMove = null;
    const mouse_event = message.MouseEvent.fromPartial({
      mask: 0,
      x: pending.x,
      y: pending.y,
      modifiers: pending.modifiers,
    });
    this._ws?.sendMessage({ mouse_event });
  }

  inputMouse(
    mask: number = 0,
    x: number = 0,
    y: number = 0,
    alt: Boolean = false,
    ctrl: Boolean = false,
    shift: Boolean = false,
    command: Boolean = false
  ) {
    if (this.isViewOnly() && mask !== 0) return;
    const modifiers = this.getMod(alt, ctrl, shift, command);
    // Coalesce high-frequency pure cursor moves (mask === 0) to one packet per animation frame (~60Hz)
    if (mask === 0 && typeof requestAnimationFrame === "function") {
      this._pendingMouseMove = { x, y, modifiers };
      if (this._mouseMoveRaf === null) {
        this._mouseMoveRaf = requestAnimationFrame(() => {
          this._mouseMoveRaf = null;
          this._flushPendingMouseMove();
        });
      }
      return;
    }
    // Flush latest cursor position right before any click/button/wheel event so clicks never miss
    this._flushPendingMouseMove();
    const mouse_event = message.MouseEvent.fromPartial({
      mask,
      x,
      y,
      modifiers,
    });
    this._ws?.sendMessage({ mouse_event });
  }

  toggleOption(name: string) {
    if (!this._options) {
      this._options = {};
    }
    if (this._id && Object.keys(this._options).length === 0) {
      this._options = globals.getPeers()[this._id] || {};
    }
    const v = !this._options[name];
    const option = message.OptionMessage.fromPartial({});
    const v2 = v
      ? message.OptionMessage_BoolOption.Yes
      : message.OptionMessage_BoolOption.No;
    let needSend = true;
    switch (name) {
      case "show-remote-cursor":
        option.show_remote_cursor = v2;
        break;
      case "disable-audio":
        option.disable_audio = v2;
        break;
      case "disable-clipboard":
        option.disable_clipboard = v2;
        break;
      case "lock-after-session-end":
        option.lock_after_session_end = v2;
        break;
      case "privacy-mode":
        option.privacy_mode = v2;
        break;
      case "block-input":
        option.block_input = message.OptionMessage_BoolOption.Yes;
        break;
      case "unblock-input":
        option.block_input = message.OptionMessage_BoolOption.No;
        break;
      case "view-only":
      case "view_only":
      case "show-quality-monitor":
      case "show-my-cursor":
      case "follow-remote-cursor":
      case "follow-remote-window":
      case "collapse-toolbar":
        needSend = false;
        break;
      default:
        return;
    }
    if (name.indexOf("block-input") < 0) this.setOption(name, v);
    if (name === "privacy-mode") {
      globals.pushEvent("update_privacy_mode", {});
    }
    if (needSend) {
      const misc = message.Misc.fromPartial({ option });
      this._ws?.sendMessage({ misc });
    }
  }

  togglePrivacyMode(implKey: string, on: boolean) {
    const toggle_privacy_mode = message.TogglePrivacyMode.fromPartial({
      impl_key: implKey,
      on: on,
    });
    const misc = message.Misc.fromPartial({ toggle_privacy_mode });
    this._ws?.sendMessage({ misc });
    // also update local option for immediate UI update response
    this.setOption("privacy-mode", on);
    this.setOption("privacy-mode-impl-key", on ? implKey : undefined);
    globals.pushEvent("update_privacy_mode", {});
  }

  getImageQuality() {
    return this.getOption("image-quality");
  }

  getImageQualityEnum(
    value: string,
    ignoreDefault: Boolean
  ): message.ImageQuality | undefined {
    switch (value) {
      case "low":
        return message.ImageQuality.Low;
      case "best":
        return message.ImageQuality.Best;
      case "balanced":
        return ignoreDefault ? undefined : message.ImageQuality.Balanced;
      default:
        return undefined;
    }
  }

  setImageQuality(value: string) {
    this.setOption("image-quality", value);
    let option: any = {};
    if (value === "custom") {
      option.image_quality = message.ImageQuality.NotSet;
      
      const custom_quality_val = this.getOption("custom_image_quality");
      const custom_quality = custom_quality_val ? parseInt(custom_quality_val) : 50;
      option.custom_image_quality = custom_quality << 8;

      const custom_fps_val = this.getOption("custom-fps");
      const custom_fps = custom_fps_val ? parseInt(custom_fps_val) : 30;
      option.custom_fps = custom_fps;
    } else {
      const image_quality = this.getImageQualityEnum(value, false);
      if (image_quality === undefined) return;
      option.image_quality = image_quality;
    }
    const misc = message.Misc.fromPartial({ option });
    this._ws?.sendMessage({ misc });
  }

  loadVideoDecoder() {
    this._webCodecsDecoder?.close();
    this._webCodecsDecoder = undefined;
    this._videoDecoder?.close();
    this._videoDecoder = undefined;
    this._ogvLoading = false;
    this._pendingOgvKeyFrame = null;
    this._ogvMissedDeltaAfterKey = false;
    this._ogvWaitingForKey = true;
    this._ogvInFlight = 0;
    this._ogvConsecutiveErrors = 0;

    const wcCaps = getCachedWebCodecsCapabilities();
    if (wcCaps?.available && !this._webCodecsDisabled) {
      this._webCodecsDecoder = new WebCodecsVideoDecoder(
        (videoFrame: any, _codec: VideoCodecKind, decodeMs?: number) => {
          const drawStart = performance.now();
          this._fpsCount += 1;
          const w = videoFrame?.displayWidth || videoFrame?.codedWidth || 0;
          const h = videoFrame?.displayHeight || videoFrame?.codedHeight || 0;
          if (w > 0 && h > 0) {
            this._videoWidth = w;
            this._videoHeight = h;
          }
          globals.drawVideoFrame(videoFrame);
          const totalMs = (decodeMs ?? 0) + (performance.now() - drawStart);
          if (totalMs >= 0 && totalMs < 5000) {
            this._frameTimeSumMs += totalMs;
            this._frameTimeCount += 1;
          }
        },
        () => this.refresh(),
        (failedCodec: VideoCodecKind) => this._handleWebCodecsFallback(failedCodec)
      );
      if (!wcCaps.vp9) {
        this._ensureOgvDecoder();
      }
    } else {
      this._ensureOgvDecoder();
    }
  }

  private _isPrimaryAltShortcut(e: KeyboardEvent, code: string, keyChar: string): boolean {
    const isMac =
      typeof navigator !== "undefined" &&
      /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent || "");
    const primary = isMac ? e.metaKey && !e.ctrlKey : e.ctrlKey && !e.metaKey;
    if (!primary || !e.altKey || e.shiftKey) return false;
    return e.code === code || (typeof e.key === "string" && e.key.toLowerCase() === keyChar);
  }

  unbindKeyboardHook() {
    if (this._boundKeyDown) {
      window.removeEventListener('keydown', this._boundKeyDown, true);
      this._boundKeyDown = undefined;
    }
    if (this._boundKeyUp) {
      window.removeEventListener('keyup', this._boundKeyUp, true);
      this._boundKeyUp = undefined;
    }
    if (this._boundBlur) {
      window.removeEventListener('blur', this._boundBlur);
      this._boundBlur = undefined;
    }
    this._consumedShortcutCodes.clear();
    this._passthroughShortcutCodes.clear();
  }

  bindKeyboardHook() {
    this.unbindKeyboardHook();

    this._boundKeyDown = (e: KeyboardEvent) => {
      if (this._closed) return;

      // Intercept F11 and Ctrl+Alt+F (Cmd+Alt+F on macOS) synchronously inside user gesture
      // so the browser Fullscreen API always succeeds and never leaks the shortcut to the remote host.
      const isF11 = e.key === 'F11' || e.code === 'F11';
      const isToggleFs = this._isPrimaryAltShortcut(e, 'KeyF', 'f');
      if (isF11 || isToggleFs) {
        e.preventDefault();
        e.stopPropagation();
        if (!e.repeat) {
          this._consumedShortcutCodes.add(e.code);
          this.releaseAllHeldKeys();
          globals.toggleBrowserFullscreen();
        }
        return;
      }

      // Let Ctrl+Alt+G (Cmd+Alt+G on macOS) pass through to Flutter to toggle the remote toolbar
      // instead of forwarding it to the remote host.
      if (this._isPrimaryAltShortcut(e, 'KeyG', 'g')) {
        if (!e.repeat) {
          this._passthroughShortcutCodes.add(e.code);
          this.releaseAllHeldKeys();
        }
        return;
      }

      if (this.isViewOnly()) return;
      if (!this._keyboardCaptureActive) return;

      if (this.isBrowserSystemShortcut(e)) return;

      e.stopPropagation();
      e.preventDefault();

      this._activeKeys.add(e.code);

      let keyName: string | null = null;
      if (e.key && e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey && !e.code.startsWith("Numpad")) {
        keyName = e.key;
      } else {
        keyName = browserKeyToHbbKey(e);
      }

      if (keyName) {
        this.inputKey(keyName, true, false, e.altKey, e.ctrlKey, e.shiftKey, e.metaKey);
      }
    };

    this._boundKeyUp = (e: KeyboardEvent) => {
      if (this._closed) return;

      if (this._consumedShortcutCodes.delete(e.code) || e.key === 'F11' || e.code === 'F11') {
        e.preventDefault();
        e.stopPropagation();
        return;
      }

      if (this._passthroughShortcutCodes.delete(e.code)) {
        return;
      }

      if (this.isViewOnly()) return;
      if (!this._keyboardCaptureActive) return;

      if (this.isBrowserSystemShortcut(e)) return;

      e.stopPropagation();
      e.preventDefault();

      this._activeKeys.delete(e.code);

      let keyName: string | null = null;
      if (e.key && e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey && !e.code.startsWith("Numpad")) {
        keyName = e.key;
      } else {
        keyName = browserKeyToHbbKey(e);
      }

      if (keyName) {
        this.inputKey(keyName, false, false, e.altKey, e.ctrlKey, e.shiftKey, e.metaKey);
      }
    };

    this._boundBlur = () => {
      this.setKeyboardCaptureActive(false);
    };

    if (!this._boundPageHide && typeof window !== "undefined") {
      this._boundPageHide = () => this.close();
      window.addEventListener("pagehide", this._boundPageHide);
    }

    window.addEventListener('keydown', this._boundKeyDown, true); // Capture phase
    window.addEventListener('keyup', this._boundKeyUp, true); // Capture phase
    window.addEventListener('blur', this._boundBlur);
  }

  isBrowserSystemShortcut(e: KeyboardEvent): boolean {
    if (document.fullscreenElement) {
      return false;
    }
    if (e.key === 'F5' || e.key === 'F12') return true;
    if ((e.ctrlKey || e.metaKey) && e.key === 'r') return true;
    return false;
  }

  setKeyboardCaptureActive(active: boolean) {
    this._keyboardCaptureActive = active;
    if (!active) {
      this.releaseAllHeldKeys();
    }
  }

  releaseAllHeldKeys() {
    if (this._activeKeys.size === 0) return;
    
    for (const code of this._activeKeys) {
      const fakeEvent = { code, key: '' } as KeyboardEvent;
      const keyName = browserKeyToHbbKey(fakeEvent);
      if (keyName) {
        this.inputKey(keyName, false, false, false, false, false, false);
      }
    }
    this._activeKeys.clear();
  }

  handleTerminalAction(actionName: string, payload: any) {
    const terminalId = payload.terminal_id;
    if (terminalId === undefined) return;

    switch (actionName) {
      case 'open_terminal':
        this.openTerminal(terminalId, payload.rows || 24, payload.cols || 80);
        break;
      case 'send_terminal_input':
        this.sendTerminalInput(terminalId, payload.data);
        break;
      case 'resize_terminal':
        this.resizeTerminal(terminalId, payload.rows, payload.cols);
        break;
      case 'close_terminal':
        this.closeTerminal(terminalId);
        break;
    }
  }

  private openTerminal(terminalId: number, rows: number, cols: number) {
    const open = message.OpenTerminal.fromPartial({
      terminal_id: terminalId,
      rows: rows,
      cols: cols
    });
    const terminal_action = message.TerminalAction.fromPartial({
      open
    });
    this._ws?.sendMessage({ terminal_action });
  }

  private sendTerminalInput(terminalId: number, dataStr: string) {
    if (!dataStr) return;
    const bytes = new TextEncoder().encode(dataStr);

    const data = message.TerminalData.fromPartial({
      terminal_id: terminalId,
      data: bytes,
      compressed: false
    });
    const terminal_action = message.TerminalAction.fromPartial({
      data
    });
    this._ws?.sendMessage({ terminal_action });
  }

  private resizeTerminal(terminalId: number, rows: number, cols: number) {
    const resize = message.ResizeTerminal.fromPartial({
      terminal_id: terminalId,
      rows: rows,
      cols: cols
    });
    const terminal_action = message.TerminalAction.fromPartial({
      resize
    });
    this._ws?.sendMessage({ terminal_action });
  }

  private closeTerminal(terminalId: number) {
    const close = message.CloseTerminal.fromPartial({
      terminal_id: terminalId
    });
    const terminal_action = message.TerminalAction.fromPartial({
      close
    });
    this._ws?.sendMessage({ terminal_action });
  }

  private async dispatchTerminalResponse(resp: message.TerminalResponse) {
    const terminalId = resp.opened ? resp.opened.terminal_id : (resp.data ? resp.data.terminal_id : (resp.closed ? resp.closed.terminal_id : (resp.error ? resp.error.terminal_id : 0)));
    const evtData: Record<string, any> = {
      name: 'terminal_response',
      terminal_id: terminalId.toString(),
    };

    if (resp.opened) {
      evtData.type = 'opened';
      evtData.success = resp.opened.success;
      evtData.message = resp.opened.message;
      evtData.service_id = resp.opened.service_id;
      evtData.persistent_sessions = resp.opened.persistent_sessions;
    } 
    else if (resp.data) {
      evtData.type = 'data';
      
      let rawBytes: Uint8Array = resp.data.data;
      if (resp.data.compressed) {
        const decompressed = await decompress(rawBytes);
        if (decompressed) {
          rawBytes = decompressed;
        } else {
          console.error("[WSS Terminal] Failed to decompress terminal data!");
        }
      }

      let binaryString = '';
      for (let i = 0; i < rawBytes.length; i++) {
        binaryString += String.fromCharCode(rawBytes[i]);
      }
      const safeBase64 = btoa(binaryString);

      evtData.data = safeBase64;
      evtData.compressed = false;
    } 
    else if (resp.closed) {
      evtData.type = 'closed';
      evtData.exit_code = resp.closed.exit_code;
    } 
    else if (resp.error) {
      evtData.type = 'error';
      evtData.message = resp.error.message;
    }

    globals.pushEvent(evtData.name, evtData);
  }
}

function getDefaultUri(isRelay: Boolean = false): string {
  const relayHost = isRelay ? getEffectiveOption("relay-server") : "";
  const host = relayHost || getDefaultRendezvousHost();
  return getrUriFromRs(host, isRelay);
}

function getrUriFromRs(
  uri: string,
  isRelay: Boolean = false,
  roffset: number = 0
): string {
  return resolveWsUrl(uri, Boolean(isRelay), roffset);
}

function hash(datas: (string | Uint8Array)[]): Uint8Array {
  const hasher = new sha256.Hash();
  datas.forEach((data) => {
    if (typeof data == "string") {
      data = new TextEncoder().encode(data);
    }
    return hasher.update(data);
  });
  return hasher.digest();
}

function browserKeyToHbbKey(e: KeyboardEvent): string | null {
  const code = e.code;
  if (code.startsWith("Key")) {
    return "VK_" + code.substring(3);
  }
  if (code.startsWith("Digit")) {
    return "VK_" + code.substring(5);
  }
  if (code.startsWith("Numpad") && code.length === 7 && code[6] >= '0' && code[6] <= '9') {
    return "VK_NUMPAD" + code[6];
  }
  if (code.startsWith("F") && code.length >= 2 && !isNaN(Number(code.substring(1)))) {
    return "VK_" + code;
  }
  
  switch (code) {
    case "Enter": return "VK_RETURN";
    case "Backspace": return "VK_BACK";
    case "Tab": return "VK_TAB";
    case "Space": return "VK_SPACE";
    case "Escape": return "VK_ESCAPE";
    case "Delete": return "VK_DELETE";
    case "Insert": return "VK_INSERT";
    case "Home": return "VK_HOME";
    case "End": return "VK_END";
    case "PageUp": return "VK_PRIOR";
    case "PageDown": return "VK_NEXT";
    case "ArrowLeft": return "VK_LEFT";
    case "ArrowUp": return "VK_UP";
    case "ArrowRight": return "VK_RIGHT";
    case "ArrowDown": return "VK_DOWN";
    case "CapsLock": return "VK_CAPITAL";
    case "ScrollLock": return "VK_SCROLL";
    case "Pause": return "VK_PAUSE";
    case "Comma": return "VK_COMMA";
    case "Slash": return "VK_SLASH";
    case "Semicolon": return "VK_SEMICOLON";
    case "Quote": return "VK_QUOTE";
    case "BracketLeft": return "VK_LBRACKET";
    case "BracketRight": return "VK_RBRACKET";
    case "Backslash": return "VK_BACKSLASH";
    case "Minus": return "VK_MINUS";
    case "Equal": return "VK_PLUS";
    case "ControlLeft": return "VK_CONTROL";
    case "ControlRight": return "RControl";
    case "ShiftLeft": return "VK_SHIFT";
    case "ShiftRight": return "RShift";
    case "AltLeft": return "VK_MENU";
    case "AltRight": return "RAlt";
    case "MetaLeft": return "Meta";
    case "MetaRight": return "RWin";
    case "NumpadDivide": return "VK_DIVIDE";
    case "NumpadMultiply": return "VK_MULTIPLY";
    case "NumpadSubtract": return "VK_SUBTRACT";
    case "NumpadAdd": return "VK_ADD";
    case "NumpadDecimal": return "VK_DECIMAL";
    case "NumpadEnter": return "NumpadEnter";
    case "NumLock": return "NumLock";
    case "PrintScreen": return "VK_SNAPSHOT";
    case "ContextMenu": return "Apps";
    case "Help": return "VK_HELP";
    default:
      if (e.key && e.key.length === 1) {
        return e.key;
      }
      return null;
  }
}
