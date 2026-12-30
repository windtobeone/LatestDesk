import * as zstd from "zstddec";
import { KeyEvent, controlKeyFromJSON, ControlKey } from "./message";
import { KEY_MAP, LANGS } from "./gen_js_from_hbb";
import { getAppName } from "./custom_config";

let decompressor: zstd.ZSTDDecoder;

export async function initZstd() {
  const tmp = new zstd.ZSTDDecoder();
  await tmp.init();
  decompressor = tmp;
}

export async function decompress(compressedArray: Uint8Array) {
  const MAX = 1024 * 1024 * 64;
  const MIN = 1024 * 1024;
  let n = 30 * compressedArray.length;
  if (n > MAX) {
    n = MAX;
  }
  if (n < MIN) {
    n = MIN;
  }
  try {
    if (!decompressor) {
      await initZstd();
    }
    return decompressor.decode(compressedArray, n);
  } catch (e) {
    console.error("decompress failed: " + e);
    return undefined;
  }
}

const URL_LANG = getLang();

const LANG_DISPLAY_LIST: ReadonlyArray<[string, string]> = [
  ["en", "English"],
  ["zh-cn", "简体中文"],
  ["zh-tw", "繁體中文"],
  ["ja", "日本語"],
  ["ko", "한국어"],
  ["de", "Deutsch"],
  ["fr", "Français"],
  ["es", "Español"],
  ["it", "Italiano"],
  ["nl", "Nederlands"],
  ["pt", "Português"],
  ["ru", "Русский"],
  ["pl", "Polski"],
  ["tr", "Türkçe"],
  ["vi", "Tiếng Việt"],
  ["th", "ภาษาไทย"],
  ["id", "Indonesia"],
  ["uk", "Українська"],
  ["cs", "Čeština"],
  ["sv", "Svenska"],
  ["da", "Dansk"],
  ["nb", "Norsk bokmål"],
  ["fi", "Suomi"],
  ["hu", "Magyar"],
  ["ro", "Română"],
  ["el", "Ελληνικά"],
  ["ar", "العربية"],
  ["he", "עברית"],
  ["fa", "فارسی"],
  ["hi", "हिन्दी"],
];

function resolveLangKey(raw: string): string {
  const normalized = (raw || "").trim().toLowerCase().replace(/_/g, "-");
  if (!normalized) return "";
  if (normalized === "zh-cn" || normalized === "zh-hans" || normalized === "cn") {
    return "cn";
  }
  if (
    normalized === "zh-tw" ||
    normalized === "zh-hk" ||
    normalized === "zh-hant" ||
    normalized === "tw"
  ) {
    return "tw";
  }
  if (normalized === "pt" || normalized === "pt-br" || normalized === "ptbr") {
    return "ptbr";
  }
  const langsObj = LANGS as Record<string, unknown>;
  if (langsObj[normalized]) return normalized;
  const prefix = normalized.split("-")[0];
  if (langsObj[prefix]) return prefix;
  const tail2 = normalized.slice(-2);
  if (langsObj[tail2]) return tail2;
  return "";
}

export function getSupportedLangsJson(): string {
  const langsObj = LANGS as Record<string, unknown>;
  const available = LANG_DISPLAY_LIST.filter(([code]) => {
    const key = resolveLangKey(code);
    return key === "en" || Boolean(langsObj[key]);
  });
  return JSON.stringify(available);
}

export function translate(locale: string, text: string): string {
  let savedLang = "";
  try {
    savedLang = localStorage.getItem("lang") || "";
  } catch (_) {}
  const lang =
    resolveLangKey(savedLang) ||
    resolveLangKey(URL_LANG) ||
    resolveLangKey(locale) ||
    "en";
  const en = (LANGS as Record<string, Record<string, string>>).en || {};
  const dict = (LANGS as Record<string, Record<string, string>>)[lang] || en;
  let res = dict[text];
  if (!res && lang != "en") res = en[text];
  let out = res || text;
  const appName = getAppName();
  if (out && appName && appName !== "RustDesk") {
    out = out.replace(/RustDesk/g, appName);
  }
  return out;
}

const zCode = "z".charCodeAt(0);
const aCode = "a".charCodeAt(0);

export function mapKey(name: string, isDesktop: Boolean) {
  const tmp = KEY_MAP[name] || name;
  if (tmp.length == 1) {
    const chr = tmp.charCodeAt(0);
    if (!isDesktop && (chr > zCode || chr < aCode))
      return KeyEvent.fromPartial({ unicode: chr });
    else return KeyEvent.fromPartial({ chr });
  }
  const control_key = controlKeyFromJSON(tmp);
  if (control_key == ControlKey.UNRECOGNIZED) {
    console.error("Unknown control key " + tmp);
  }
  return KeyEvent.fromPartial({ control_key });
}

export async function sleep(ms: number) {
  await new Promise((r) => setTimeout(r, ms));
}

function getLang(): string {
  try {
    const queryString = window.location.search;
    const urlParams = new URLSearchParams(queryString);
    return urlParams.get("lang") || "";
  } catch (e) {
    return "";
  }
}
