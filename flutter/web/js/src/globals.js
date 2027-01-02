import Connection from "./connection";
import Websock from "./websock";
import _sodium from "libsodium-wrappers";
import { CursorData } from "./message";
import { loadVp9, prewarmVp9Decoder } from "./codec";
import { probeWebCodecsCapabilities } from "./webcodecs";
import { checkIfRetry, version } from "./gen_js_from_hbb";
import { getSupportedLangsJson, initZstd, translate } from "./common";
import {
  getAppName,
  getDefaultRendezvousHost,
  getEffectiveOption,
  getMergedOptions,
  isOverriddenOption,
  parseCustomConfig,
  resolveApiServer,
  resolveWsUrl,
} from "./custom_config";
import PCMPlayer from "pcm-player";

export let curConn = undefined;
window.curConn = undefined;
window.isMobile = () => {
  return /(android|bb\d+|meego).+mobile|avantgo|bada\/|blackberry|blazer|compal|elaine|fennec|hiptop|iemobile|ip(hone|od)|ipad|iris|kindle|Android|Silk|lge |maemo|midp|mmp|netfront|opera m(ob|in)i|palm( os)?|phone|p(ixi|re)\/|plucker|pocket|psp|series(4|6)0|symbian|treo|up\.(browser|link)|vodafone|wap|windows (ce|phone)|xda|xiino/i.test(navigator.userAgent)
    || /1207|6310|6590|3gso|4thp|50[1-6]i|770s|802s|a wa|abac|ac(er|oo|s\-)|ai(ko|rn)|al(av|ca|co)|amoi|an(ex|ny|yw)|aptu|ar(ch|go)|as(te|us)|attw|au(di|\-m|r |s )|avan|be(ck|ll|nq)|bi(lb|rd)|bl(ac|az)|br(e|v)w|bumb|bw\-(n|u)|c55\/|capi|ccwa|cdm\-|cell|chtm|cldc|cmd\-|co(mp|nd)|craw|da(it|ll|ng)|dbte|dc\-s|devi|dica|dmob|do(c|p)o|ds(12|\-d)|el(49|ai)|em(l2|ul)|er(ic|k0)|esl8|ez([4-7]0|os|wa|ze)|fetc|fly(\-|_)|g1 u|g560|gene|gf\-5|g\-mo|go(\.w|od)|gr(ad|un)|haie|hcit|hd\-(m|p|t)|hei\-|hi(pt|ta)|hp( i|ip)|hs\-c|ht(c(\-| |_|a|g|p|s|t)|tp)|hu(aw|tc)|i\-(20|go|ma)|i230|iac( |\-|\/)|ibro|idea|ig01|ikom|im1k|inno|ipaq|iris|ja(t|v)a|jbro|jemu|jigs|kddi|keji|kgt( |\/)|klon|kpt |kwc\-|kyo(c|k)|le(no|xi)|lg( g|\/(k|l|u)|50|54|\-[a-w])|libw|lynx|m1\-w|m3ga|m50\/|ma(te|ui|xo)|mc(01|21|ca)|m\-cr|me(rc|ri)|mi(o8|oa|ts)|mmef|mo(01|02|bi|de|do|t(\-| |o|v)|zz)|mt(50|p1|v )|mwbp|mywa|n10[0-2]|n20[2-3]|n30(0|2)|n50(0|2|5)|n7(0(0|1)|10)|ne((c|m)\-|on|tf|wf|wg|wt)|nok(6|i)|nzph|o2im|op(ti|wv)|oran|owg1|p800|pan(a|d|t)|pdxg|pg(13|\-([1-8]|c))|phil|pire|pl(ay|uc)|pn\-2|po(ck|rt|se)|prox|psio|pt\-g|qa\-a|qc(07|12|21|32|60|\-[2-7]|i\-)|qtek|r380|r600|raks|rim9|ro(ve|zo)|s55\/|sa(ge|ma|mm|ms|ny|va)|sc(01|h\-|oo|p\-)|sdk\/|se(c(\-|0|1)|47|mc|nd|ri)|sgh\-|shar|sie(\-|m)|sk\-0|sl(45|id)|sm(al|ar|b3|it|t5)|so(ft|ny)|sp(01|h\-|v\-|v )|sy(01|mb)|t2(18|50)|t6(00|10|18)|ta(gt|lk)|tcl\-|tdg\-|tel(i|m)|tim\-|t\-mo|to(pl|sh)|ts(70|m\-|m3|m5)|tx\-9|up(\.b|g1|si)|utst|v400|v750|veri|vi(rg|te)|vk(40|5[0-3]|\-v)|vm40|voda|vulc|vx(52|53|60|61|70|80|81|83|85|98)|w3c(\-| )|webc|whit|wi(g |nc|nw)|wmlb|wonu|x700|yas\-|your|zeto|zte\-/i.test(navigator.userAgent.substr(0, 4));
}

if (typeof window !== 'undefined') {
  window.verifyLicense = window.verifyLicense || function(arg) {
    return JSON.stringify({ status: "ok", message: "Free Edition" });
  };
  window.licenseStatus = window.licenseStatus || function() {
    return 'ok';
  };
}

export function isDesktop() {
  return !isMobile();
}

export function msgbox(type, title, text) {
  if (!type || (type == 'error' && !text)) return;
  const text2 = text.toLowerCase();
  var hasRetry = checkIfRetry(type, title, text) ? 'true' : '';
  onGlobalEvent(JSON.stringify({
    name: 'msgbox',
    type: type || '',
    title: title || '',
    text: text || '',
    link: '',
    hasRetry
  }));
}

function jsonfyForDart(payload) {
  var tmp = {};
  for (const [key, value] of Object.entries(payload)) {
    if (!key) continue;
    if (value === null || value === undefined || (key === 'platform_additions' && !value)) {
      tmp[key] = '';
    } else if (key === 'platform_additions') {
      tmp[key] = value;
    } else if (typeof value === 'string') {
      tmp[key] = value;
    } else {
      tmp[key] = value instanceof Uint8Array ? '[' + value.toString() + ']' : JSON.stringify(value);
    }
  }
  return tmp;
}

export function pushEvent(name, payload) {
  payload = jsonfyForDart(payload);
  payload.name = name;
  onGlobalEvent(JSON.stringify(payload));
  if (name === "peer_info" && hasDrawnAnyFrame && nativeCanvasActive) {
    scheduleStaticDesktopSyncGuards();
  }
}

const EMPTY_RGBA = new Uint8Array(0);
let nativeCanvasActive = false;
let nativeNotifyCount = 0;
let lastNativeNotifyTs = 0;
let hasPendingNativeFrame = false;
let hasDrawnAnyFrame = false;
let pendingNotifyTimers = [];
let nativeVideoHost = null;
let canvas2d = null;
let ctx2d = null;
let canvasGl = null;
let yuvWorker;
let yuvCanvas;
let gl;
let pixels;
let flipPixels;
let oldSize;
export let canvas;

function applyCanvasStyle(el) {
  el.style.position = "absolute";
  el.style.inset = "0";
  el.style.width = "100%";
  el.style.height = "100%";
  el.style.display = "none";
  el.style.pointerEvents = "none";
  el.style.background = "transparent";
}

function ensureNativeVideoHost() {
  if (typeof document === "undefined") return null;
  if (!nativeVideoHost) {
    nativeVideoHost = document.createElement("div");
    nativeVideoHost.id = "rustdesk-native-video-host";
    nativeVideoHost.style.position = "relative";
    nativeVideoHost.style.width = "100%";
    nativeVideoHost.style.height = "100%";
    nativeVideoHost.style.display = "block";
    nativeVideoHost.style.pointerEvents = "none";
    nativeVideoHost.style.overflow = "hidden";
    nativeVideoHost.style.background = "transparent";
  }
  return nativeVideoHost;
}

function ensureCanvas2d(width, height) {
  if (typeof document === "undefined") return null;
  const host = ensureNativeVideoHost();
  if (!canvas2d) {
    canvas2d = document.createElement("canvas");
    applyCanvasStyle(canvas2d);
    if (host) host.appendChild(canvas2d);
    ctx2d = canvas2d.getContext("2d", { alpha: false, desynchronized: true });
  }
  if (width > 0 && height > 0 && (canvas2d.width !== width || canvas2d.height !== height)) {
    canvas2d.width = width;
    canvas2d.height = height;
  }
  return canvas2d;
}

function isGlContextHealthy() {
  if (!canvasGl || !yuvCanvas) return false;
  if (gl && typeof gl.isContextLost === "function" && gl.isContextLost()) {
    return false;
  }
  return true;
}

function initGlCanvas(width, height) {
  if (typeof document === "undefined") return;
  if (!YUVCanvas.WebGLFrameSink.isAvailable()) {
    if (!yuvWorker) {
      yuvWorker = new Worker("./yuv.js");
    }
    return;
  }
  const host = ensureNativeVideoHost();
  if (isGlContextHealthy()) {
    if (host && canvasGl.parentNode !== host) {
      host.appendChild(canvasGl);
    }
    canvas = canvasGl;
    return;
  }
  if (canvasGl && canvasGl.parentNode) {
    canvasGl.parentNode.removeChild(canvasGl);
  }
  canvasGl = document.createElement("canvas");
  applyCanvasStyle(canvasGl);
  if (width > 0 && height > 0) {
    canvasGl.width = width;
    canvasGl.height = height;
  }
  canvasGl.addEventListener("webglcontextlost", (e) => {
    e.preventDefault();
    yuvCanvas = null;
    gl = null;
  });
  if (host) host.appendChild(canvasGl);
  yuvCanvas = YUVCanvas.attach(canvasGl, { webGL: true });
  gl = canvasGl.getContext("webgl") || canvasGl.getContext("experimental-webgl");
  canvas = canvasGl;
}

function showActiveCanvas(mode) {
  if (canvas2d) {
    canvas2d.style.display = mode === "2d" ? "block" : "none";
  }
  if (canvasGl) {
    canvasGl.style.display = mode === "gl" ? "block" : "none";
  }
  canvas = mode === "2d" ? canvas2d : canvasGl;
}

initGlCanvas(0, 0);

let lastWidth = 0;
let lastHeight = 0;

function syncDisplayDimensions(displayWidth, displayHeight) {
  if (displayWidth !== lastWidth || displayHeight !== lastHeight) {
    lastWidth = displayWidth;
    lastHeight = displayHeight;
    nativeNotifyCount = 0;
    lastNativeNotifyTs = 0;
    const displays = [{
      width: displayWidth,
      height: displayHeight,
      x: 0,
      y: 0,
      cursor_embedded: 0
    }];
    pushEvent("sync_peer_info", { displays });
    return true;
  }
  return false;
}

function clearPendingNotifyTimers() {
  if (pendingNotifyTimers.length === 0) return;
  for (let i = 0; i < pendingNotifyTimers.length; i++) {
    clearTimeout(pendingNotifyTimers[i]);
  }
  pendingNotifyTimers = [];
}

function scheduleStaticDesktopSyncGuards() {
  clearPendingNotifyTimers();
  const delays = [60, 200, 600];
  for (let i = 0; i < delays.length; i++) {
    const t = setTimeout(() => {
      if (nativeCanvasActive && hasDrawnAnyFrame) {
        notifyNativeFrameReadyIfNeeded(true);
      }
    }, delays[i]);
    pendingNotifyTimers.push(t);
  }
}

function notifyNativeFrameReadyIfNeeded(force = false) {
  if (typeof onRgba !== "function") return;
  const now = typeof performance !== "undefined" ? performance.now() : Date.now();
  // Never rely on a fragile one-shot flag: emit on the first 10 frames and throttled every 250ms
  // thereafter (in Dart, EMPTY_RGBA is a 2-boolean no-op once waitForFirstImage is cleared) so an
  // async handlePeerInfo() await can never permanently lock emptyOverlay() over the remote canvas.
  if (force || nativeNotifyCount < 10 || now - lastNativeNotifyTs >= 250) {
    nativeNotifyCount += 1;
    lastNativeNotifyTs = now;
    onRgba(0, EMPTY_RGBA);
    // If frame #1 arrived before Dart's async handlePeerInfo() resumed and set waitForFirstImage=true
    // on a completely static remote desktop, guarded follow-ups clear waitForFirstImage automatically.
    if (!force && nativeNotifyCount <= 2) {
      scheduleStaticDesktopSyncGuards();
    }
  }
}

function schedulePendingNativeFrameNotify() {
  if ((!hasPendingNativeFrame && !hasDrawnAnyFrame) || !nativeCanvasActive) return;
  hasPendingNativeFrame = false;
  const fire = () => {
    if (nativeCanvasActive && hasDrawnAnyFrame) {
      notifyNativeFrameReadyIfNeeded(true);
    }
  };
  if (typeof requestAnimationFrame === "function") {
    requestAnimationFrame(fire);
  } else {
    setTimeout(fire, 0);
  }
  scheduleStaticDesktopSyncGuards();
}

export function resetNativeVideoState() {
  lastWidth = 0;
  lastHeight = 0;
  nativeNotifyCount = 0;
  lastNativeNotifyTs = 0;
  hasPendingNativeFrame = false;
  hasDrawnAnyFrame = false;
  clearPendingNotifyTimers();
  if (ctx2d && canvas2d && canvas2d.width > 0 && canvas2d.height > 0) {
    ctx2d.clearRect(0, 0, canvas2d.width, canvas2d.height);
  }
  if (yuvCanvas && typeof yuvCanvas.clear === "function") {
    try {
      yuvCanvas.clear();
    } catch {}
  }
}

if (typeof window !== "undefined") {
  window.getNativeVideoHost = () => ensureNativeVideoHost();
  window.mountNativeVideoHost = (hostEl) => {
    if (!hostEl) return;
    nativeVideoHost = hostEl;
    nativeVideoHost.style.position = "relative";
    nativeVideoHost.style.width = "100%";
    nativeVideoHost.style.height = "100%";
    nativeVideoHost.style.display = "block";
    nativeVideoHost.style.pointerEvents = "none";
    nativeVideoHost.style.overflow = "hidden";
    nativeVideoHost.style.background = "transparent";
    if (canvas2d && canvas2d.parentNode !== nativeVideoHost) {
      nativeVideoHost.appendChild(canvas2d);
    }
    if (canvasGl && canvasGl.parentNode !== nativeVideoHost) {
      nativeVideoHost.appendChild(canvasGl);
    }
    nativeCanvasActive = true;
    nativeNotifyCount = 0;
    lastNativeNotifyTs = 0;
    schedulePendingNativeFrameNotify();
  };
  window.setNativeCanvasActive = (active) => {
    nativeCanvasActive = Boolean(active);
    if (nativeCanvasActive) {
      nativeNotifyCount = 0;
      lastNativeNotifyTs = 0;
      schedulePendingNativeFrameNotify();
    }
  };
}

function shouldUseNativeCanvasFastPath() {
  // Desktop remote-desktop sessions always mount WebNativeVideoCanvas via HtmlElementView.
  // Using the zero-readback path immediately (even on frames arriving before HtmlElementView
  // finishes its first layout) avoids synchronous 8MB getImageData/gl.readPixels main-thread stalls.
  return nativeCanvasActive || (isDesktop() && (!curConn || curConn.connType !== 4));
}

/**
 * Render a hardware-decoded WebCodecs VideoFrame directly to GPU 2D canvas (zero readPixels).
 * Falls back to ImageData -> onRgba only for mobile / view-camera pages using Flutter ImagePainter.
 */
export function drawVideoFrame(videoFrame) {
  const displayWidth = videoFrame.displayWidth || videoFrame.codedWidth || 0;
  const displayHeight = videoFrame.displayHeight || videoFrame.codedHeight || 0;
  if (displayWidth <= 0 || displayHeight <= 0) return;

  syncDisplayDimensions(displayWidth, displayHeight);
  const c2d = ensureCanvas2d(displayWidth, displayHeight);
  if (!c2d || !ctx2d) return;

  if (shouldUseNativeCanvasFastPath()) {
    showActiveCanvas("2d");
    ctx2d.drawImage(videoFrame, 0, 0, displayWidth, displayHeight);
    hasDrawnAnyFrame = true;
    if (nativeCanvasActive) {
      hasPendingNativeFrame = false;
      notifyNativeFrameReadyIfNeeded();
    } else {
      // Defer EMPTY_RGBA sentinel until WebNativeVideoCanvas mounts (after async handlePeerInfo completes)
      // so waitForFirstImage & _webNativeInitialized never race ahead of peer_info display setup.
      hasPendingNativeFrame = true;
    }
    return;
  }

  // Fallback for mobile / view-camera pages without HtmlElementView host
  ctx2d.drawImage(videoFrame, 0, 0, displayWidth, displayHeight);
  const imgData = ctx2d.getImageData(0, 0, displayWidth, displayHeight);
  if (typeof onRgba === "function") {
    onRgba(0, new Uint8Array(imgData.data.buffer, imgData.data.byteOffset, imgData.data.byteLength));
  }
}

export function draw(frame) {
  const displayWidth = frame.format.displayWidth;
  const displayHeight = frame.format.displayHeight;
  syncDisplayDimensions(displayWidth, displayHeight);

  if (yuvWorker) {
    // frame's (y/u/v).bytes already detached, can not transferrable any more.
    yuvWorker.postMessage(frame);
    return;
  }

  if (!isGlContextHealthy()) {
    try {
      initGlCanvas(displayWidth, displayHeight);
    } catch (e) {
      console.error("[globals.js] Error initializing WebGL FrameSink:", e);
    }
  }
  if (!yuvCanvas || !canvasGl) return;

  // Fast path: zero-readback GPU WebGL YUV shader straight to screen!
  if (shouldUseNativeCanvasFastPath()) {
    showActiveCanvas("gl");
    yuvCanvas.drawFrame(frame);
    hasDrawnAnyFrame = true;
    if (nativeCanvasActive) {
      hasPendingNativeFrame = false;
      notifyNativeFrameReadyIfNeeded();
    } else {
      hasPendingNativeFrame = true;
    }
    return;
  }

  // Legacy fallback path (web-monitor / non-native-host pages)
  yuvCanvas.drawFrame(frame);
  const width = canvasGl.width;
  const height = canvasGl.height;
  const size = width * height * 4;
  if (size !== oldSize) {
    pixels = new Uint8Array(size);
    flipPixels = new Uint8Array(size);
    oldSize = size;
  }
  gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
  const row = width * 4;
  const end = (height - 1) * row;
  for (let i = 0; i < size; i += row) {
    flipPixels.set(pixels.subarray(i, i + row), end - i);
  }
  onRgba(0, flipPixels);
}

export function sendOffCanvas(c) {
  let canvas = c.transferControlToOffscreen();
  yuvWorker.postMessage({ canvas }, [canvas]);
}

export function setConn(conn) {
  curConn = conn;
  window.curConn = conn;
}

export function getConn() {
  return window.curConn;
}

export async function startConn(id) {
  window.setByName('remote_id', id);
  await curConn.start(id);
}

export function close() {
  getConn()?.close();
  setConn(undefined);
}

export function newConn() {
  window.curConn?.close();
  const conn = new Connection();
  setConn(conn);
  return conn;
}

let sodium;
export async function verify(signed, pk) {
  if (!sodium) {
    await _sodium.ready;
    sodium = _sodium;
  }
  if (typeof pk == 'string') {
    pk = decodeBase64(pk);
  }
  return sodium.crypto_sign_open(signed, pk);
}

export function decodeBase64(pk) {
  return sodium.from_base64(pk, sodium.base64_variants.ORIGINAL);
}

export function genBoxKeyPair() {
  const pair = sodium.crypto_box_keypair();
  const sk = pair.privateKey;
  const pk = pair.publicKey;
  return [sk, pk];
}

export function genSecretKey() {
  return sodium.crypto_secretbox_keygen();
}

export function seal(unsigned, theirPk, ourSk) {
  const nonce = Uint8Array.from(Array(24).fill(0));
  return sodium.crypto_box_easy(unsigned, nonce, theirPk, ourSk);
}

function makeOnce(value) {
  var byteArray = Array(24).fill(0);

  for (var index = 0; index < byteArray.length && value > 0; index++) {
    var byte = value & 0xff;
    byteArray[index] = byte;
    value = (value - byte) / 256;
  }

  return Uint8Array.from(byteArray);
};

export function encrypt(unsigned, nonce, key) {
  return sodium.crypto_secretbox_easy(unsigned, makeOnce(nonce), key);
}

export function decrypt(signed, nonce, key) {
  return sodium.crypto_secretbox_open_easy(signed, makeOnce(nonce), key);
}

window.setByName = (name, value, value2) => {
  switch (name) {
    case 'session_start':
      try {
        const info = JSON.parse(value);
        let conn = getConn();
        if (conn && conn._id === info.id) {
          // reuse existing connection
        } else {
          conn = newConn();
          conn._id = info.id;
          const isTerminalAdmin = localStorage.getItem('envvar:IS_TERMINAL_ADMIN') === 'Y';
          if (isTerminalAdmin) {
            conn.isTerminalAdmin = true;
            localStorage.removeItem('envvar:IS_TERMINAL_ADMIN');
          }
          if (info.isTerminal) {
            conn.connType = 5; // ConnType.TERMINAL
          } else if (info.isFileTransfer) {
            conn.connType = 1; // ConnType.FILE_TRANSFER
          } else {
            conn.connType = 0; // ConnType.DEFAULT_CONN
          }
          startConn(info.id);
        }
      } catch (e) {
        console.error("session_start error:", e);
      }
      break;
    case 'session_add_sync':
      try {
        const info = JSON.parse(value);
        const conn = newConn();
        conn._id = info.id;
        const isTerminalAdmin = localStorage.getItem('envvar:IS_TERMINAL_ADMIN') === 'Y';
        if (isTerminalAdmin) {
          conn.isTerminalAdmin = true;
          localStorage.removeItem('envvar:IS_TERMINAL_ADMIN');
        }
        if (info.isTerminal) {
          conn.connType = 5; // ConnType.TERMINAL
        } else if (info.isFileTransfer) {
          conn.connType = 1; // ConnType.FILE_TRANSFER
        } else {
          conn.connType = 0; // ConnType.DEFAULT_CONN
        }
        startConn(info.id);
      } catch (e) {
        console.error("session_add_sync error:", e);
      }
      break;
    case 'session_close':
      close();
      break;
    case 'options':
      try {
        const opts = JSON.parse(value);
        for (const [k, v] of Object.entries(opts)) {
          if (isOverriddenOption(k)) {
            console.warn(`Option ${k} is overridden by custom config and cannot be changed`);
            continue;
          }
          localStorage.setItem(k, v);
        }
      } catch (e) {
        console.error("setByName('options') error:", e);
      }
      break;
    case 'remote_id':
      localStorage.setItem('remote-id', value);
      break;
    case 'connect':
      newConn();
      startConn(value);
      break;
    case 'login':
      value = JSON.parse(value);
      curConn.setRemember(!!value.remember);
      if (value.os_username) curConn.osUsername = value.os_username;
      if (value.os_password) curConn.osPassword = value.os_password;
      curConn.login(value.password);
      break;
    case 'close':
      close();
      break;
    case 'refresh':
      curConn.refresh();
      break;
    case 'reconnect':
      curConn.reconnect();
      break;
    case 'option:toggle':
    case 'toggle_option':
      if (curConn) curConn.toggleOption(value);
      break;
    case 'keyboard_capture_active':
      if (curConn) {
        curConn.setKeyboardCaptureActive(value === 'true');
      }
      break;
    case 'option:session':
      try {
        if (value2 !== undefined) {
          if (curConn) {
            curConn.setOption(value, value2);
          }
        } else {
          const opt = JSON.parse(value);
          if (curConn) {
            curConn.setOption(opt.name, opt.value);
          }
        }
      } catch (e) {
        console.error("setByName('option:session') error:", e);
      }
      break;
    case 'option:peer':
    case 'peer_option':
      try {
        const opt = JSON.parse(value);
        const peerId = opt.id || (curConn ? curConn._id : '');
        if (peerId) {
          const peers = getPeers();
          if (!peers[peerId]) {
            peers[peerId] = {};
          }
          if (opt.value === undefined || opt.value === null) {
            delete peers[peerId][opt.name];
          } else {
            peers[peerId][opt.name] = opt.value;
          }
          peers[peerId]["tm"] = new Date().getTime();
          localStorage.setItem("peers", JSON.stringify(peers));
          if (curConn && curConn._id === peerId) {
            curConn._options = peers[peerId];
          }
        }
      } catch (e) {
        console.error("setByName('option:peer') error:", e);
      }
      break;
    case 'option:flutter:peer':
    case 'option:flutter:local':
    case 'option:user:default':
      try {
        const opt = JSON.parse(value);
        localStorage.setItem(opt.name, opt.value);
      } catch (e) {
        console.error(`setByName('${name}') error:`, e);
      }
      break;
    case 'custom_image_quality':
    case 'custom-fps':
      if (curConn) {
        curConn.setOption(name, value);
        if (curConn.getImageQuality() === 'custom') {
          curConn.setImageQuality('custom');
        }
      }
      break;
    case 'toggle_privacy_mode':
      try {
        const opt = JSON.parse(value);
        if (curConn) {
          curConn.togglePrivacyMode(opt.impl_key, opt.on);
        }
      } catch (e) {
        console.error("setByName('toggle_privacy_mode') error:", e);
      }
      break;
    case 'fullscreen':
      setBrowserFullscreen(value === 'Y' || value === 'true' || value === true);
      break;
    case 'envvar':
      try {
        const opt = JSON.parse(value);
        localStorage.setItem(`envvar:${opt.name}`, opt.value);
      } catch (e) {
        console.error("setByName('envvar') error:", e);
      }
      break;
    case 'image_quality':
      curConn.setImageQuality(value);
      break;
    case 'lock_screen':
      curConn.lockScreen();
      break;
    case 'ctrl_alt_del':
      curConn.ctrlAltDel();
      break;
    case 'switch_display':
      curConn.switchDisplay(value);
      break;
    case 'change_resolution':
      try {
        const res = JSON.parse(value);
        if (curConn) {
          curConn.changeResolution(res.width, res.height);
        }
      } catch (e) {
        console.error("setByName('change_resolution') error:", e);
      }
      break;
    case 'remove':
      const peers = getPeers();
      delete peers[value];
      localStorage.setItem('peers', JSON.stringify(peers));
      break;
    case 'input_key':
      value = JSON.parse(value);
      curConn.inputKey(value.name, value.down == 'true', value.press == 'true', value.alt == 'true', value.ctrl == 'true', value.shift == 'true', value.command == 'true');
      break;
    case 'input_string':
      curConn.inputString(value);
      break;
    case 'send_mouse':
      let mask = 0;
      value = JSON.parse(value);
      switch (value.type) {
        case 'down':
          mask = 1;
          break;
        case 'up':
          mask = 2;
          break;
        case 'wheel':
          mask = 3;
          break;
      }
      switch (value.buttons) {
        case 'left':
          mask |= 1 << 3;
          break;
        case 'right':
          mask |= 2 << 3;
          break;
        case 'wheel':
          mask |= 4 << 3;
      }
      curConn.inputMouse(mask, parseInt(value.x || '0'), parseInt(value.y || '0'), value.alt == 'true', value.ctrl == 'true', value.shift == 'true', value.command == 'true');
      break;
    case 'option:local':
    case 'option':
      value = JSON.parse(value);
      if (isOverriddenOption(value.name)) {
        console.warn(`Option ${value.name} is overridden by custom config and cannot be changed`);
        break;
      }
      localStorage.setItem(value.name, value.value);
      break;
    case 'input_os_password':
      curConn.inputOsPassword(value);
      break;
    case 'open_terminal':
    case 'send_terminal_input':
    case 'resize_terminal':
    case 'close_terminal':
      if (curConn) {
        try {
          const payload = JSON.parse(value);
          curConn.handleTerminalAction(name, payload);
        } catch (e) {
          console.error("[JS Terminal Agent] Malformed JSON from Dart:", e);
        }
      }
      break;
    case 'query_onlines':
      try {
        const ids = JSON.parse(value);
        if (Array.isArray(ids) && ids.length > 0) {
          queryOnlineStates(ids);
        }
      } catch (e) {
        console.error("setByName('query_onlines') error:", e);
      }
      break;
    default:
      break;
  }
}

let _onlineWs = null;
let _onlineWsUri = '';
let _onlineIdleTimer = null;
let _onlineQueryChain = Promise.resolve();

function _closeOnlineWs() {
  if (_onlineIdleTimer) {
    clearTimeout(_onlineIdleTimer);
    _onlineIdleTimer = null;
  }
  if (_onlineWs) {
    try {
      _onlineWs.close();
    } catch (_) {}
    _onlineWs = null;
    _onlineWsUri = '';
  }
}

function _bumpOnlineIdleTimer() {
  if (_onlineIdleTimer) {
    clearTimeout(_onlineIdleTimer);
  }
  _onlineIdleTimer = setTimeout(_closeOnlineWs, 20000);
}

async function _ensureOnlineWs() {
  const host = getDefaultRendezvousHost();
  const uri = resolveWsUrl(host, false);
  if (
    _onlineWs &&
    _onlineWsUri === uri &&
    _onlineWs._status === 'open' &&
    _onlineWs._websocket &&
    _onlineWs._websocket.readyState === WebSocket.OPEN
  ) {
    _bumpOnlineIdleTimer();
    return _onlineWs;
  }
  _closeOnlineWs();
  const ws = new Websock(uri, true);
  _onlineWs = ws;
  _onlineWsUri = uri;
  await ws.open(6000);
  _bumpOnlineIdleTimer();
  return ws;
}

function queryOnlineStates(rawIds) {
  const uniqueIds = [];
  const seen = new Set();
  for (const raw of rawIds) {
    const id = typeof raw === 'string' ? raw.trim() : '';
    if (id && !seen.has(id)) {
      seen.add(id);
      uniqueIds.push(id);
    }
  }
  if (uniqueIds.length === 0) return;

  _onlineQueryChain = _onlineQueryChain
    .then(async () => {
      const CHUNK_SIZE = 500;
      const myId = localStorage.getItem('my_id') || '';
      for (let start = 0; start < uniqueIds.length; start += CHUNK_SIZE) {
        const batch = uniqueIds.slice(start, start + CHUNK_SIZE);
        try {
          const ws = await _ensureOnlineWs();
          ws.sendRendezvous({
            online_request: {
              id: myId,
              peers: batch,
            },
          });
          const resp = await ws.next(5000);
          _bumpOnlineIdleTimer();
          if (resp && resp.online_response) {
            const states = resp.online_response.states || new Uint8Array(0);
            const onlines = [];
            const offlines = [];
            for (let i = 0; i < batch.length; i++) {
              const byteIdx = i >> 3;
              const bitMask = 1 << (7 - (i & 7));
              if (byteIdx < states.length && (states[byteIdx] & bitMask) !== 0) {
                onlines.push(batch[i]);
              } else {
                offlines.push(batch[i]);
              }
            }
            if (typeof window.onRegisteredEvent === 'function') {
              window.onRegisteredEvent(
                JSON.stringify({
                  name: 'callback_query_onlines',
                  onlines: onlines.join(','),
                  offlines: offlines.join(','),
                })
              );
            }
          }
        } catch (_) {
          // Server may not support WS OnlineRequest yet or connection briefly reset; drop cleanly.
          _closeOnlineWs();
          break;
        }
      }
    })
    .catch(() => {});
}

window.getByName = (name, arg) => {
  let v = _getByName(name, arg);
  if (typeof v == 'string' || v instanceof String) return v;
  if (v == undefined || v == null) return '';
  return JSON.stringify(v);
}

function getPeersForDart() {
  const peers = [];
  for (const [id, value] of Object.entries(getPeers())) {
    if (!id) continue;
    const tm = value['tm'];
    const info = value['info'];
    if (!tm || !info) continue;
    peers.push([tm, id, info]);
  }
  return peers.sort().reverse().map(x => x.slice(1));
}

function _getByName(name, arg) {
  switch (name) {
    case 'session_verify_license':
      return window.verifyLicense(arg);
    case 'license_status':
      return window.licenseStatus();
    case 'option:session':
      const val = curConn ? curConn.getOption(arg) : null;
      let retVal = (val === "" || val === undefined || val === null) ? null : val;
      if (arg === 'view_style' && !retVal) {
        retVal = 'adaptive';
      }
      if (arg === 'scroll_style' && !retVal) {
        retVal = 'scrollauto';
      }
      return retVal;
    case 'api_server':
      return resolveApiServer();
    case 'app-name':
    case 'app_name':
      return getAppName();
    case 'get_conn_status':
      const statusNum = curConn ? (curConn._firstFrame ? 1 : 0) : -1;
      const status = {
        status_num: statusNum,
        video_conn_count: curConn ? 1 : 0
      };
      return JSON.stringify(status);
    case 'is_using_public_server':
      return 'false';
    case 'fullscreen':
      return isBrowserFullscreen() ? 'Y' : 'N';
    case 'options':
      return getMergedOptions();
    case 'peers':
      return getPeersForDart();
    case 'remote_id':
      return localStorage.getItem('remote-id');
    case 'remember':
      return curConn.getRemember();
    case 'option:toggle':
    case 'toggle_option':
      return curConn ? (curConn.getOption(arg) || false) : false;
    case 'option:peer':
    case 'peer_option':
      try {
        let peerId = '';
        let optName = arg;
        if (arg.indexOf('{') === 0) {
          const parsed = JSON.parse(arg);
          peerId = parsed.id;
          optName = parsed.name;
        } else {
          peerId = curConn ? curConn._id : '';
        }
        if (peerId) {
          const peers = getPeers();
          return (peers[peerId] && peers[peerId][optName]) || '';
        }
      } catch (e) {
        console.error("getByName('option:peer') error:", e);
      }
      return '';
    case 'option:flutter:peer':
    case 'option:flutter:local':
    case 'option:user:default':
      return localStorage.getItem(arg) || '';
    case 'envvar':
      return localStorage.getItem(`envvar:${arg}`) || '';
    case 'option:local':
    case 'option':
      return getEffectiveOption(arg);
    case 'image_quality':
      return curConn.getImageQuality();
    case 'translate':
      arg = JSON.parse(arg);
      return translate(arg.locale, arg.text);
    case 'langs':
      return getSupportedLangsJson();
    case 'build_date':
      return typeof __BUILD_DATE__ !== 'undefined' ? __BUILD_DATE__ : '';
    case 'resolve_avatar_url': {
      const raw = (arg || '').trim();
      if (!raw) return '';
      if (/^(https?:|data:|blob:)/i.test(raw)) return raw;
      const base = (resolveApiServer() || window.location.origin || '').replace(/\/+$/, '');
      if (!base) return raw;
      return raw.startsWith('/') ? `${base}${raw}` : `${base}/${raw}`;
    }
    case 'platform':
      return navigator.platform || 'Web';
    case 'test_if_valid_server':
      break;
    case 'version':
      return version;
  }
  return '';
}

let opusWorker = new Worker("./libopus.js");
let pcmPlayer;

export function initAudio(channels, sampleRate) {
  pcmPlayer = newAudioPlayer(channels, sampleRate);
  opusWorker.postMessage({ channels, sampleRate });
}

export function playAudio(packet) {
  opusWorker.postMessage(packet, [packet.buffer]);
}

window.init = async () => {
  parseCustomConfig(true);
  const wcCaps = await probeWebCodecsCapabilities();
  if (yuvWorker) {
    yuvWorker.onmessage = (e) => {
      onRgba(0, e.data);
    }
  }
  opusWorker.onmessage = (e) => {
    pcmPlayer.feed(e.data);
  }
  if (!wcCaps.vp9) {
    prewarmVp9Decoder();
  }
  await initZstd();
  if (typeof window.onInitFinished === 'function') {
    window.onInitFinished();
  }
}

export function getPeers() {
  try {
    return JSON.parse(localStorage.getItem('peers')) || {};
  } catch (e) {
    return {};
  }
}

function newAudioPlayer(channels, sampleRate) {
  return new PCMPlayer({
    channels,
    sampleRate,
    flushingTime: 2000
  });
}

export function copyToClipboard(text) {
  if (window.clipboardData && window.clipboardData.setData) {
    // Internet Explorer-specific code path to prevent textarea being shown while dialog is visible.
    return window.clipboardData.setData("Text", text);

  }
  else if (document.queryCommandSupported && document.queryCommandSupported("copy")) {
    var textarea = document.createElement("textarea");
    textarea.textContent = text;
    textarea.style.position = "fixed";  // Prevent scrolling to bottom of page in Microsoft Edge.
    document.body.appendChild(textarea);
    textarea.select();
    try {
      return document.execCommand("copy");  // Security exception may be thrown by some browsers.
    }
    catch (ex) {
      console.warn("Copy to clipboard failed.", ex);
      // return prompt("Copy to clipboard: Ctrl+C, Enter", text);
    }
    finally {
      document.body.removeChild(textarea);
    }
  }
}

export function isBrowserFullscreen() {
  if (typeof document === 'undefined') return false;
  return Boolean(
    document.fullscreenElement ||
    document.webkitFullscreenElement ||
    document.mozFullScreenElement ||
    document.msFullscreenElement
  );
}

function _syncKeyboardLockForFullscreen(active) {
  const kb = typeof navigator !== 'undefined' ? navigator.keyboard : null;
  if (!kb) return;
  if (active && curConn && !curConn._closed) {
    if (typeof kb.lock === 'function') {
      kb.lock().catch(() => {});
    }
  } else if (typeof kb.unlock === 'function') {
    try {
      kb.unlock();
    } catch (_) {}
  }
}

function _notifyFullscreenChanged() {
  const active = isBrowserFullscreen();
  try {
    localStorage.setItem('fullscreen', active ? 'Y' : 'N');
  } catch (_) {}
  _syncKeyboardLockForFullscreen(active);
  if (typeof window.onFullscreenChanged === 'function') {
    window.onFullscreenChanged(active);
  }
}

export function setBrowserFullscreen(enter) {
  if (typeof document === 'undefined') return;
  const currentlyFs = isBrowserFullscreen();
  if (enter) {
    if (currentlyFs) {
      _notifyFullscreenChanged();
      return;
    }
    const root = document.documentElement;
    const req =
      root.requestFullscreen ||
      root.webkitRequestFullscreen ||
      root.mozRequestFullScreen ||
      root.msRequestFullscreen;
    if (typeof req === 'function') {
      try {
        const p = req.call(root);
        if (p && typeof p.catch === 'function') {
          p.catch((err) => {
            console.warn('[Web Fullscreen] requestFullscreen rejected:', err);
          });
        }
      } catch (err) {
        console.warn('[Web Fullscreen] requestFullscreen error:', err);
      }
    }
  } else {
    if (!currentlyFs) {
      _notifyFullscreenChanged();
      return;
    }
    const exit =
      document.exitFullscreen ||
      document.webkitExitFullscreen ||
      document.mozCancelFullScreen ||
      document.msExitFullscreen;
    if (typeof exit === 'function') {
      try {
        const p = exit.call(document);
        if (p && typeof p.catch === 'function') {
          p.catch((err) => {
            console.warn('[Web Fullscreen] exitFullscreen rejected:', err);
          });
        }
      } catch (err) {
        console.warn('[Web Fullscreen] exitFullscreen error:', err);
      }
    }
  }
}

export function toggleBrowserFullscreen() {
  setBrowserFullscreen(!isBrowserFullscreen());
}

if (typeof document !== 'undefined') {
  document.addEventListener('fullscreenchange', _notifyFullscreenChanged);
  document.addEventListener('webkitfullscreenchange', _notifyFullscreenChanged);
}

window.addEventListener('error', (event) => {
  console.error("Unhandled error:", event.error ? event.error.stack : event.message);
});
window.addEventListener('unhandledrejection', (event) => {
  console.error("Unhandled rejection:", event.reason);
});