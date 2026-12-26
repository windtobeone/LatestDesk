// Zero-config #custom-config parser & Official-V2-compatible WebSocket/API routing.
// Priority: override:<key> > localStorage > default:<key> > built-in fallback.

const DEFAULT_RENDEZVOUS_PORT = 21116;

interface ParsedCustomConfig {
  appName: string;
  defaults: Record<string, string>;
  overrides: Record<string, string>;
}

let cachedConfig: ParsedCustomConfig | null = null;

function decodeBase64Utf8(raw: string): string {
  const cleaned = raw.replace(/\s+/g, "");
  if (!cleaned) return "";
  try {
    const bin = atob(cleaned);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) {
      bytes[i] = bin.charCodeAt(i);
    }
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return raw;
  }
}

function setDualKey(map: Record<string, string>, rawKey: string, val: string) {
  const k = rawKey.trim().toLowerCase();
  if (!k) return;
  map[k] = val;
  map[k.replace(/_/g, "-")] = val;
  map[k.replace(/-/g, "_")] = val;
}

export function parseCustomConfig(forceReparse = false): ParsedCustomConfig {
  if (cachedConfig && !forceReparse) {
    return cachedConfig;
  }
  const result: ParsedCustomConfig = {
    appName: "",
    defaults: {},
    overrides: {},
  };

  if (typeof document === "undefined") {
    cachedConfig = result;
    return result;
  }

  const el = document.getElementById("custom-config");
  const rawText = (el?.textContent || "").trim();
  if (!rawText || rawText === "{{CUSTOM_CONFIG}}") {
    cachedConfig = result;
    return result;
  }

  const ini = decodeBase64Utf8(rawText);
  let section = "";

  for (const rawLine of ini.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#") || line.startsWith(";")) continue;
    if (line.startsWith("[") && line.endsWith("]")) {
      section = line.slice(1, -1).trim().toLowerCase();
      continue;
    }
    const eqIdx = line.indexOf("=");
    if (eqIdx <= 0) continue;
    const key = line.slice(0, eqIdx).trim();
    const val = line.slice(eqIdx + 1).trim();
    if (!key) continue;

    const normKey = key.toLowerCase().replace(/_/g, "-");
    if (normKey === "app-name" && section !== "override-settings") {
      result.appName = val;
      continue;
    }
    if (section === "override-settings" || section === "override") {
      setDualKey(result.overrides, key, val);
    } else {
      setDualKey(result.defaults, key, val);
    }
  }

  cachedConfig = result;
  return result;
}

export function isOverriddenOption(key: string): boolean {
  const cfg = parseCustomConfig();
  const norm = key.trim().toLowerCase();
  return Object.prototype.hasOwnProperty.call(cfg.overrides, norm);
}

export function getEffectiveOption(key: string): string {
  const cfg = parseCustomConfig();
  const norm = key.trim().toLowerCase();
  if (Object.prototype.hasOwnProperty.call(cfg.overrides, norm)) {
    return cfg.overrides[norm];
  }
  if (typeof localStorage !== "undefined") {
    const localVal = localStorage.getItem(key);
    if (localVal !== null && localVal.trim() !== "") {
      return localVal;
    }
    const dashKey = key.replace(/_/g, "-");
    if (dashKey !== key) {
      const altVal = localStorage.getItem(dashKey);
      if (altVal !== null && altVal.trim() !== "") {
        return altVal;
      }
    }
  }
  if (Object.prototype.hasOwnProperty.call(cfg.defaults, norm)) {
    return cfg.defaults[norm];
  }
  return "";
}

export function getMergedOptions(): Record<string, string> {
  const cfg = parseCustomConfig();
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(cfg.defaults)) {
    if (!k.includes("_")) out[k] = v;
  }
  if (typeof localStorage !== "undefined") {
    for (let i = 0; i < localStorage.length; i++) {
      const k = localStorage.key(i);
      if (!k) continue;
      const v = localStorage.getItem(k);
      if (v !== null) out[k] = v;
    }
  }
  for (const [k, v] of Object.entries(cfg.overrides)) {
    if (!k.includes("_")) out[k] = v;
  }
  return out;
}

export function getAppName(): string {
  const cfg = parseCustomConfig();
  if (cfg.appName) return cfg.appName;
  if (typeof window !== "undefined") {
    const injectedBrand = (window as any).__BRAND__;
    if (injectedBrand && typeof injectedBrand.brand_name === "string" && injectedBrand.brand_name.trim()) {
      return injectedBrand.brand_name.trim();
    }
  }
  return "捷连";
}

function normalizeBareHost(hostname: string): string {
  return hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
}

export function isIpOrLocalhost(hostname: string): boolean {
  const h = normalizeBareHost(hostname);
  if (!h || h === "localhost") return true;
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(h)) return true;
  if (h.includes(":")) return true; // IPv6 literal
  return false;
}

function splitHostAndPort(authority: string): { host: string; port?: number } {
  const clean = authority.trim().split("/")[0];
  if (clean.startsWith("[")) {
    const closeIdx = clean.indexOf("]");
    if (closeIdx > 0) {
      const host = clean.slice(0, closeIdx + 1);
      const rest = clean.slice(closeIdx + 1);
      if (rest.startsWith(":")) {
        const parsed = parseInt(rest.slice(1), 10);
        if (!isNaN(parsed)) return { host, port: parsed };
      }
      return { host };
    }
  }
  const colonIdx = clean.lastIndexOf(":");
  if (colonIdx > 0 && clean.indexOf(":") === colonIdx) {
    const host = clean.slice(0, colonIdx);
    const parsed = parseInt(clean.slice(colonIdx + 1), 10);
    if (!isNaN(parsed)) {
      return { host, port: parsed };
    }
  }
  return { host: clean };
}

export function resolveApiServer(): string {
  const explicit = getEffectiveOption("api-server");
  if (explicit) {
    return explicit.replace(/\/+$/, "");
  }
  if (typeof window !== "undefined" && window.location) {
    const origin = window.location.origin;
    const rsv = getEffectiveOption("custom-rendezvous-server");
    if (rsv) {
      const { host, port } = splitHostAndPort(rsv.replace(/^(https?|wss?):\/\//i, ""));
      if (host && normalizeBareHost(host) !== normalizeBareHost(window.location.hostname)) {
        const proto = window.location.protocol === "https:" ? "https:" : "http:";
        if (!isIpOrLocalhost(host)) {
          return `${proto}//${host}`;
        }
        const apiPort = port ? port - 2 : 21114;
        return `${proto}//${host}:${apiPort}`;
      }
    }
    return origin;
  }
  return "http://127.0.0.1:21114";
}

export function getDefaultRendezvousHost(): string {
  const configured = getEffectiveOption("custom-rendezvous-server");
  if (configured) return configured;
  if (typeof window !== "undefined" && window.location?.hostname) {
    return window.location.hostname;
  }
  return "127.0.0.1";
}

/**
 * Resolves WebSocket URI following Official V2 `Ye()` rules + HTTPS reverse-proxy awareness:
 * - Preserves explicit `ws://` or `wss://`
 * - Scheme strictly follows `window.location.protocol` (`https:` -> `wss://`, `http:` -> `ws://`)
 * - Over HTTPS (reverse proxy such as Nginx/Caddy on :443 or custom port like :21443/:21456):
 *   - Same-host targets (domain, IPv4, or IPv6) and default IP relays route through
 *     `wss://${window.location.host}/ws/id` and `wss://${window.location.host}/ws/relay`
 *     because hbbs:21118 / hbbr:21119 speak plaintext ws:// without native TLS.
 *   - Different domain targets route through `wss://${host}/ws/id` and `wss://${host}/ws/relay`.
 * - Over HTTP:
 *   - Domain names route via `ws://${host}/ws/id` and `ws://${host}/ws/relay`
 *   - IPv4 / IPv6 / `localhost` route via explicit port (`port + 2` for signaling, `port + (relayPortOffset || 3)` for relay)
 */
export function resolveWsUrl(
  rawHost: string,
  isRelay: boolean = false,
  relayPortOffset: number = 0
): string {
  const trimmed = (rawHost || "").trim();
  if (/^wss?:\/\//i.test(trimmed)) {
    return trimmed;
  }
  const isHttps = typeof window !== "undefined" && window.location?.protocol === "https:";
  const scheme = isHttps ? "wss://" : "ws://";
  const wsPath = isRelay ? "/ws/relay" : "/ws/id";

  const pageHostname = typeof window !== "undefined" ? (window.location?.hostname || "") : "";
  const pageHost = typeof window !== "undefined" ? (window.location?.host || pageHostname) : "";

  const stripped = trimmed.replace(/^https?:\/\//i, "");
  const { host, port } = splitHostAndPort(stripped || getDefaultRendezvousHost());

  if (isHttps && pageHost) {
    const samePageHost =
      Boolean(pageHostname) && normalizeBareHost(host) === normalizeBareHost(pageHostname);
    const hasLocalCustomServer =
      typeof localStorage !== "undefined" &&
      Boolean(
        (
          localStorage.getItem(isRelay ? "relay-server" : "custom-rendezvous-server") ||
          localStorage.getItem(isRelay ? "relay_server" : "custom_rendezvous_server") ||
          ""
        ).trim()
      );

    // Same host (domain or IP, preserving custom HTTPS port like :21443/:21456),
    // or IP target not explicitly overridden to an external host (e.g. multi-NIC LAN relay/PUBLIC_HOST)
    if (samePageHost || (isIpOrLocalhost(host) && !hasLocalCustomServer)) {
      return `wss://${pageHost}${wsPath}`;
    }

    if (!isIpOrLocalhost(host)) {
      return `wss://${host}${wsPath}`;
    }
  }

  if (!isIpOrLocalhost(host)) {
    return `${scheme}${host}${wsPath}`;
  }

  const basePort = port ?? DEFAULT_RENDEZVOUS_PORT;
  const relayOffset = port !== undefined && relayPortOffset ? relayPortOffset : 3;
  const targetPort = basePort + (isRelay ? relayOffset : 2);
  return `${scheme}${host}:${targetPort}`;
}

