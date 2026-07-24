// monitor-bootstrap.ts
// 🎯 大屏监控端 (Web-Monitor) 专属前置引导注入脚本
import { GpuConnectionRenderer } from "./gpu-renderer";

(function () {
  // 1. 注入大屏环境标记与专用 GPU 渲染器构造器钩子
  (window as any).isMonitor = 'Y';
  (window as any).isMonitorFocused = false;
  (window as any).initMonitorGpuRenderer = function(canvas: HTMLCanvasElement) {
    console.log("[Monitor Bootstrap] Instantiating dedicated GpuConnectionRenderer for Web-Monitor...");
    const renderer = new GpuConnectionRenderer(canvas);
    (window as any).gpuRenderer = renderer;
    return renderer;
  };

  // 1.0 拦截 window.addEventListener 以防大屏动态 iframe 挂载时丢失 load 事件
  const originalAddEventListener = window.addEventListener;
  window.addEventListener = function (type: string, listener: any, options?: any) {
    if (type === 'load') {
      if (document.readyState === 'complete' || document.readyState === 'interactive') {
        console.log("[Monitor Bootstrap] load event already fired, executing listener immediately.");
        setTimeout(listener, 0);
        return;
      }
    }
    return originalAddEventListener.call(this, type, listener, options);
  };

  // 1.0.1 劫持 ServiceWorkerRegistration.prototype.installing，防止 reg.update() 异步执行导致 reg.installing 为空从而引发 waitForActivation 崩溃
  try {
    if ('ServiceWorkerRegistration' in window) {
      const proto = ServiceWorkerRegistration.prototype;
      const originalInstallingDescriptor = Object.getOwnPropertyDescriptor(proto, 'installing');
      if (originalInstallingDescriptor) {
        Object.defineProperty(proto, 'installing', {
          get() {
            const originalVal = originalInstallingDescriptor.get ? originalInstallingDescriptor.get.call(this) : null;
            if (originalVal === null) {
              return {
                addEventListener(type: string, listener: any) {
                  // No-op
                },
                removeEventListener(type: string, listener: any) {
                  // No-op
                },
                state: 'installing'
              };
            }
            return originalVal;
          },
          configurable: true,
          enumerable: true
        });
      }
    }
  } catch (e) {
    console.error("[Monitor Bootstrap] Failed to intercept ServiceWorkerRegistration.prototype.installing:", e);
  }

  // 1.1 动态钩入 connection 实例，实现大屏免密自动注入凭证到主网桥，做到核心网桥代码 100% 隔离零污染
  let currentConn: any = undefined;
  try {
    Object.defineProperty(window, 'curConn', {
      get() {
        return currentConn;
      },
      set(conn) {
        currentConn = conn;
        if (conn) {
          try {
            const pass = sessionStorage.getItem('WASM_CONN_PASSWORD');
            if (pass) {
              conn._rawPassword = pass;
              console.log("[Monitor Bootstrap] Successfully injected WASM_CONN_PASSWORD to Connection instance.");
            }
          } catch (e) {
            console.error("[Monitor Bootstrap] Failed to auto-inject password:", e);
          }
        }
      },
      configurable: true,
      enumerable: true,
    });
  } catch (e) {
    console.error("[Monitor Bootstrap] Failed to define window.curConn property:", e);
  }

  // 1.2 动态挂接 window.getByName，在大屏模式下动态拦截 is_monitor 状态请求，避免修改共享的 globals.js
  let realGetByName: any = null;
  try {
    Object.defineProperty(window, 'getByName', {
      get() {
        return function (name: string, arg: string) {
          if (name === 'option' || name === 'option:local') {
            if (arg === 'is_monitor') {
              const isFocused = (window as any).isMonitorFocused;
              return ((window as any).isMonitor === 'Y' && !isFocused) ? 'Y' : 'N';
            }
          }
          return realGetByName ? realGetByName(name, arg) : '';
        };
      },
      set(fn) {
        realGetByName = fn;
      },
      configurable: true,
      enumerable: true,
    });
    console.log("[Monitor Bootstrap] Successfully defined interceptor descriptor for window.getByName.");
  } catch (e) {
    console.error("[Monitor Bootstrap] Failed to define window.getByName property descriptor:", e);
  }

  // 1.3 动态挂接 window.loadMainDartJs，在大屏模式下挂起 Flutter 核心脚本 of 加载，直至完成双向握手授信
  let hasCredentials = false;
  let checkTimer = setInterval(() => {
    if (typeof (window as any).loadMainDartJs === 'function' && !(window as any).loadMainDartJs.isIntercepted) {
      const original = (window as any).loadMainDartJs;
      const intercepted = function () {
        if ((window as any).isMonitor === 'Y' && !hasCredentials) {
          console.log("[Monitor Bootstrap] loadMainDartJs intercepted, waiting for credentials...");
          (window as any).triggerFlutterInit = function () {
            console.log("[Monitor Bootstrap] triggerFlutterInit invoked. Resuming original loadMainDartJs...");
            hasCredentials = true;
            original();
          };
          if ((window as any).onWasmBridgeReady) {
            (window as any).onWasmBridgeReady();
          }
        } else {
          original();
        }
      };
      (intercepted as any).isIntercepted = true;
      (window as any).loadMainDartJs = intercepted;
      console.log("[Monitor Bootstrap] Successfully intercepted window.loadMainDartJs via polling wrapper!");
      clearInterval(checkTimer);
    }
  }, 50);

  // ACK Retry variables
  let handshakeTxId = Math.floor(Math.random() * 1000000) + 1;
  let handshakeIntervalId: any = null;
  let handshakeCompleted = false;

  // 2. 实现 Active Handshake Protocol（带 ACK 确认与指数退避重试）
  (window as any).onWasmBridgeReady = function () {
    const hash = window.location.hash;
    if (!hash || !hash.startsWith('#/')) return;
    const qIndex = hash.indexOf('?');
    const deviceId = hash.substring(2, qIndex !== -1 ? qIndex : hash.length);
    
    if (handshakeCompleted || handshakeIntervalId) return;

    console.log("[Monitor Bootstrap] starting handshake loop for device:", deviceId);
    
    const sendHandshake = () => {
      if (handshakeCompleted) return;
      window.parent.postMessage({
        type: 'WASM_READY',
        deviceId: deviceId,
        txId: handshakeTxId
      }, '*');
      console.log(`[Monitor Bootstrap] WASM_READY sent, txId: ${handshakeTxId}`);
    };

    sendHandshake();
    // 200ms interval for active handshake polling until ACK received
    handshakeIntervalId = setInterval(sendHandshake, 200);
  };

  // 3. 监听来自 React 父页面的授信和状态指令
  window.addEventListener('message', function (event) {
    const msg = event.data;
    if (!msg) return;

    // 3.1 接收授信凭证并解锁 Flutter 启动
    if (msg.type === 'INIT_CONN_CREDENTIALS') {
      // If a transaction ID is provided, verify it
      if (msg.txId && msg.txId !== handshakeTxId) {
        console.warn(`[Monitor Bootstrap] Ignored INIT_CONN_CREDENTIALS with mismatching txId: ${msg.txId}`);
        return;
      }

      if (handshakeCompleted) return;
      handshakeCompleted = true;

      if (handshakeIntervalId) {
        clearInterval(handshakeIntervalId);
        handshakeIntervalId = null;
      }

      console.log("[Monitor Bootstrap] Handshake completed! Credentials received successfully:", msg);

      if (msg.token) {
        localStorage.setItem('access_token', msg.token);
      }
      if (msg.deviceId) {
        localStorage.setItem('remote-id', msg.deviceId);
      }
      if (msg.password) {
        sessionStorage.setItem('WASM_CONN_PASSWORD', msg.password);
      }
      if (msg.key) {
        let key = msg.key.trim();
        key = key.replace(/-/g, '+').replace(/_/g, '/');
        while (key.length % 4 !== 0) {
          key += '=';
        }
        localStorage.setItem('key', key);
      }

      // Save ID server host to custom-rendezvous-server in localStorage (fallback to current hostname)
      const idServerHost = (msg.host && msg.host.trim()) || window.location.hostname;
      if (idServerHost) {
        localStorage.setItem('custom-rendezvous-server', idServerHost);
        console.log("[Monitor Bootstrap] Set custom-rendezvous-server to:", idServerHost);
      }
      
      (window as any).isMonitorFocused = msg.isFocused === '1';
      (window as any).isMonitorDisplayed = msg.isDisplayed !== '0';
      
      // Inject pointer-events: none style on Flutter HtmlElementView / canvas to prevent Shadow DOM input trapping
      try {
        const styleEl = document.createElement('style');
        styleEl.textContent = `
          flt-platform-view, flt-glass-pane, flt-scene-host {
            pointer-events: none !important;
          }
        `;
        document.head.appendChild(styleEl);
        console.log("[Monitor Bootstrap Guard] Injected pointer-events: none style rule for Shadow DOM isolation.");
      } catch (e) {
        console.error("[Monitor Bootstrap Guard] Failed to inject pointer-events style:", e);
      }

      // 唤醒挂起的 Flutter 加载
      if ((window as any).triggerFlutterInit) {
        (window as any).triggerFlutterInit();
      }
    }

    // 3.2 运行态动态切换 Focus 状态
    if (msg.type === 'SET_FOCUS_STATE') {
      console.log("[Monitor Bootstrap] SET_FOCUS_STATE received:", msg.isFocused);
      (window as any).isMonitorFocused = msg.isFocused === '1';
      
      // 联动调用 Dart 回调函数触发组件更新
      if ((window as any).onFocusStateChanged) {
        (window as any).onFocusStateChanged((window as any).isMonitorFocused);
      }
    }

    if (msg.type === 'SET_DISPLAY_STATE') {
      console.log("[Monitor Bootstrap] SET_DISPLAY_STATE received:", msg.isDisplayed);
      const wasDisplayed = (window as any).isMonitorDisplayed !== false;
      const isDisplayed = msg.isDisplayed === '1';
      (window as any).isMonitorDisplayed = isDisplayed;

      if (!wasDisplayed && isDisplayed) {
        const conn = (window as any).curConn;
        if (conn && typeof conn.refreshVideo === 'function') {
          console.log("[Monitor Bootstrap] Display state restored. Requesting out-of-band I-frame refresh.");
          conn.refreshVideo();
        }
      }
    }

    // 3.3 运行态 QoS 限流信令处理 (🛑 防线二)
    if (msg.type === 'SET_QOS') {
      console.log("[Monitor Bootstrap] SET_QOS received:", msg);
      
      const updateConnQos = () => {
        const conn = (window as any).curConn;
        if (conn && typeof conn.setOption === 'function') {
          if (msg.quality !== undefined) {
            conn.setOption("image-quality", msg.quality);
          }
          if (msg.customQuality !== undefined) {
            conn.setOption("custom_image_quality", String(msg.customQuality));
          }
          if (msg.fps !== undefined) {
            conn.setOption("custom-fps", String(msg.fps));
          }
          if (typeof conn.setImageQuality === 'function') {
            conn.setImageQuality(msg.quality || 'custom');
            console.log(`[Monitor Bootstrap] Successfully updated connection QOS options to quality=${msg.quality}, fps=${msg.fps}`);
          }
        }
      };

      if ((window as any).curConn) {
        updateConnQos();
      } else {
        let retryCount = 0;
        const retryTimer = setInterval(() => {
          retryCount++;
          if ((window as any).curConn) {
            updateConnQos();
            clearInterval(retryTimer);
          } else if (retryCount > 20) {
            clearInterval(retryTimer);
          }
        }, 100);
      }
    }

    // 3.4 跨屏热重连信令处理 (⚡ 0ms 点火重连)
    if (msg.type === 'SWITCH_DEVICE') {
      console.log("[Monitor Bootstrap] SWITCH_DEVICE received:", msg);
      if (msg.deviceId) {
        localStorage.setItem('remote-id', msg.deviceId);
        if (msg.token) {
          localStorage.setItem('access_token', msg.token);
          sessionStorage.setItem('access_token', msg.token);
        }
        if (msg.key) {
          localStorage.setItem('key', msg.key);
          sessionStorage.setItem('key', msg.key);
        }
        if (msg.password) {
          sessionStorage.setItem('WASM_CONN_PASSWORD', msg.password);
          if ((window as any).curConn) {
            (window as any).curConn._rawPassword = msg.password;
          }
        }

        // 1. 🔑 解除 Flutter 引擎挂起死锁
        if (typeof (window as any).triggerFlutterInit === 'function') {
          console.log("[Monitor Bootstrap] Unblocking suspended Flutter engine via triggerFlutterInit...");
          (window as any).triggerFlutterInit();
        }

        // 2. ⚡ 触发 Dart 端热重连（若 Dart 未就绪，轮询等待其 init 完毕）
        const invokeSwitch = () => {
          if (typeof (window as any).onSwitchDevice === 'function') {
            console.log("[Monitor Bootstrap] Invoking window.onSwitchDevice for:", msg.deviceId);
            (window as any).onSwitchDevice(msg.deviceId, msg.password || '');
            return true;
          }
          return false;
        };

        if (!invokeSwitch()) {
          console.log("[Monitor Bootstrap] window.onSwitchDevice not ready yet, polling...");
          let retries = 0;
          const timer = setInterval(() => {
            retries++;
            if (invokeSwitch() || retries > 100) {
              clearInterval(timer);
            }
          }, 100);
        }
      }
    }

    // 3.5 主动退轨关链信令处理 (🧹 清理僵尸会话)
    if (msg.type === 'CLOSE_CONTROL_SESSION') {
      console.log("[Monitor Bootstrap] CLOSE_CONTROL_SESSION received, closing active control session...");
      if (typeof (window as any).onCloseControlSession === 'function') {
        (window as any).onCloseControlSession();
      } else if (typeof (window as any).onSwitchDevice === 'function') {
        (window as any).onSwitchDevice('', '');
      }
    }
  });

  // 4. 初次加载时先提取设备 ID 预置在 localStorage 中
  const hash = window.location.hash;
  if (hash && hash.startsWith('#/')) {
    const qIndex = hash.indexOf('?');
    const end = qIndex !== -1 ? qIndex : hash.length;
    const deviceId = hash.substring(2, end);
    if (deviceId) {
      localStorage.setItem('remote-id', deviceId);
      console.log("[Monitor Bootstrap] Initial pre-injected remote-id:", deviceId);
    }
  }
})();
