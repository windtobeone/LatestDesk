import os
import re
import json
import html
import base64
import subprocess

# ==========================================
# Part 1: Global customization parameters (Read from GitHub Actions environment)
# ==========================================
from urllib.parse import urlparse

NEW_APP_NAME = os.getenv("NEW_APP_NAME", "QQanDesk")
NEW_EXE_NAME = os.getenv("NEW_EXE_NAME", "QQnDesk.exe")
NEW_PREFIX   = os.getenv("NEW_PREFIX", "QQndesk")
NEW_EMAIL    = os.getenv("NEW_EMAIL", "wind.ex@qq.com")
NEW_IP       = os.getenv("NEW_IP", "192.168.201.129")
NEW_PUB_KEY  = os.getenv("NEW_PUB_KEY", "4Z9UuzUy2tVgRWqyPJ84813O7AgP0yhzg9wE3g7Kk9I=")

_raw_package_name = (
    os.getenv("NEW_PACKAGE_NAME", "").strip()
    or os.getenv("ANDROID_PACKAGE_NAME", "").strip()
)
_safe_bundle_prefix = re.sub(r"[^a-zA-Z0-9]", "", NEW_PREFIX).lower() or "customdesk"
if _safe_bundle_prefix[0].isdigit():
    _safe_bundle_prefix = f"app{_safe_bundle_prefix}"
NEW_PACKAGE_NAME = _raw_package_name if _raw_package_name else f"com.{_safe_bundle_prefix}.client"

NEW_API_SERVER = os.getenv("NEW_API_SERVER", "http://192.168.201.129")
NEW_URL      = os.getenv("NEW_URL", NEW_API_SERVER)

parsed_url = urlparse(NEW_API_SERVER)
NEW_DOMAIN = os.getenv("NEW_DOMAIN", parsed_url.hostname or "192.168.201.129")

NEW_EXE_BASE_NAME = NEW_EXE_NAME
for suffix in [".exe", ".msi", ".deb", ".rpm", ".dmg", ".apk", ".aab", ".AppImage", ".flatpak", ".tar.zst", ".tar.gz", ".zip"]:
    if NEW_EXE_BASE_NAME.endswith(suffix):
        NEW_EXE_BASE_NAME = NEW_EXE_BASE_NAME[:-len(suffix)]
        break
# Also case-insensitive fallback just in case
for suffix in [".EXE", ".MSI", ".DEB", ".RPM", ".DMG", ".APK", ".AAB", ".APPIMAGE"]:
    if NEW_EXE_BASE_NAME.endswith(suffix):
        NEW_EXE_BASE_NAME = NEW_EXE_BASE_NAME[:-len(suffix)]
        break


def _is_http_url(url: str) -> bool:
    if not isinstance(url, str):
        return False
    u = url.strip()
    if not u or any(ch.isspace() or ord(ch) < 32 for ch in u):
        return False
    parsed = urlparse(u)
    return parsed.scheme in ("http", "https") and bool(parsed.netloc)


def _strip_ctrl(s: str) -> str:
    return "".join(ch for ch in (s or "") if ord(ch) >= 32).strip()


def _escape_dart_sq(s: str) -> str:
    return (
        _strip_ctrl(s)
        .replace("\\", "\\\\")
        .replace("'", "\\'")
        .replace("$", "\\$")
    )


def _escape_dq(s: str) -> str:
    return (
        _strip_ctrl(s)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
    )


def _escape_xcconfig(s: str) -> str:
    # Xcode xcconfig treats `//` as a line comment.
    return _strip_ctrl(s).replace("//", "/")


def _escape_tis_html(s: str) -> str:
    return (
        html.escape(_strip_ctrl(s), quote=True)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
    )


def _parse_bool_env(name: str):
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return None
    low = raw.strip().lower()
    if low in ("1", "true", "yes", "y", "on"):
        return True
    if low in ("0", "false", "no", "n", "off"):
        return False
    return None


def load_about_config(default_company: str) -> dict:
    cfg = {
        "company": _strip_ctrl(default_company) or "CustomClient",
        "showCopyright": True,
        "showSlogan": False,
        "slogan": "",
        "showPrivacy": False,
        "privacyUrl": "",
        "privacyLabel": "",
        "showWebsite": False,
        "websiteUrl": "",
        "websiteLabel": "",
    }

    custom_txt_b64 = os.getenv("CUSTOM_TXT_BASE64", "").strip()
    if custom_txt_b64:
        try:
            raw = base64.b64decode(custom_txt_b64)
            # libsodium crypto_sign prepends a 64-byte Ed25519 signature before raw UTF-8 JSON bytes
            payload_bytes = raw if raw.lstrip().startswith(b"{") else (raw[64:] if len(raw) > 64 else raw)
            parsed = json.loads(payload_bytes.decode("utf-8"))
            about = parsed.get("about") if isinstance(parsed, dict) else None
            if isinstance(about, dict):
                company = _strip_ctrl(str(about.get("company") or ""))
                if company:
                    cfg["company"] = company
                if isinstance(about.get("showCopyright"), bool):
                    cfg["showCopyright"] = about["showCopyright"]
                if isinstance(about.get("showSlogan"), bool):
                    cfg["showSlogan"] = about["showSlogan"]
                cfg["slogan"] = _strip_ctrl(str(about.get("slogan") or ""))
                if isinstance(about.get("showPrivacy"), bool):
                    cfg["showPrivacy"] = about["showPrivacy"]
                cfg["privacyUrl"] = _strip_ctrl(str(about.get("privacyUrl") or ""))
                cfg["privacyLabel"] = _strip_ctrl(str(about.get("privacyLabel") or ""))
                if isinstance(about.get("showWebsite"), bool):
                    cfg["showWebsite"] = about["showWebsite"]
                cfg["websiteUrl"] = _strip_ctrl(str(about.get("websiteUrl") or ""))
                cfg["websiteLabel"] = _strip_ctrl(str(about.get("websiteLabel") or ""))
        except Exception as e:
            print(f"Warn: Failed to parse about config from CUSTOM_TXT_BASE64: {e}")

    # Optional env overrides for local/manual builds
    env_company = _strip_ctrl(os.getenv("ABOUT_COMPANY", "") or os.getenv("NEW_COMPANY", ""))
    if env_company:
        cfg["company"] = env_company
    for env_key, cfg_key in [
        ("ABOUT_SHOW_COPYRIGHT", "showCopyright"),
        ("ABOUT_SHOW_SLOGAN", "showSlogan"),
        ("ABOUT_SHOW_PRIVACY", "showPrivacy"),
        ("ABOUT_SHOW_WEBSITE", "showWebsite"),
    ]:
        val = _parse_bool_env(env_key)
        if val is not None:
            cfg[cfg_key] = val
    for env_key, cfg_key in [
        ("ABOUT_SLOGAN", "slogan"),
        ("ABOUT_PRIVACY_URL", "privacyUrl"),
        ("ABOUT_PRIVACY_LABEL", "privacyLabel"),
        ("ABOUT_WEBSITE_URL", "websiteUrl"),
        ("ABOUT_WEBSITE_LABEL", "websiteLabel"),
    ]:
        env_val = _strip_ctrl(os.getenv(env_key, ""))
        if env_val:
            cfg[cfg_key] = env_val

    # Enforce invariants
    if not cfg["showCopyright"]:
        cfg["showSlogan"] = False
        cfg["slogan"] = ""
    elif not cfg["slogan"]:
        cfg["showSlogan"] = False

    if not cfg["showPrivacy"] or not _is_http_url(cfg["privacyUrl"]):
        cfg["showPrivacy"] = False
        cfg["privacyUrl"] = ""
        cfg["privacyLabel"] = ""

    if not cfg["showWebsite"] or not _is_http_url(cfg["websiteUrl"]):
        cfg["showWebsite"] = False
        cfg["websiteUrl"] = ""
        cfg["websiteLabel"] = ""

    return cfg


ABOUT_CFG = load_about_config(NEW_APP_NAME)
NEW_COMPANY = ABOUT_CFG["company"]
NEW_WEBSITE_URL = ABOUT_CFG["websiteUrl"] if ABOUT_CFG["showWebsite"] else NEW_URL
NEW_PRIVACY_URL = ABOUT_CFG["privacyUrl"] if ABOUT_CFG["showPrivacy"] else NEW_URL


def _website_display_label(about_cfg: dict) -> str:
    if about_cfg["websiteLabel"]:
        return about_cfg["websiteLabel"]
    parsed = urlparse(about_cfg["websiteUrl"])
    return parsed.netloc or about_cfg["websiteUrl"]


def build_desktop_about_block(about_cfg: dict) -> str:
    widgets = []
    if about_cfg["showPrivacy"]:
        p_url = _escape_dart_sq(about_cfg["privacyUrl"])
        p_text = (
            f"'{_escape_dart_sq(about_cfg['privacyLabel'])}'"
            if about_cfg["privacyLabel"]
            else "translate('Privacy Statement')"
        )
        widgets.append(
            f"""              InkWell(
                  onTap: () {{
                    launchUrlString('{p_url}');
                  }},
                  child: Text(
                    {p_text},
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0))"""
        )

    if about_cfg["showWebsite"]:
        w_url = _escape_dart_sq(about_cfg["websiteUrl"])
        w_text = (
            f"'{_escape_dart_sq(about_cfg['websiteLabel'])}'"
            if about_cfg["websiteLabel"]
            else "translate('Website')"
        )
        widgets.append(
            f"""              InkWell(
                  onTap: () {{
                    launchUrlString('{w_url}');
                  }},
                  child: Text(
                    {w_text},
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0))"""
        )

    if about_cfg["showCopyright"]:
        company_dart = _escape_dart_sq(about_cfg["company"])
        banner_children = [
            f"""                          Text(
                            'Copyright © ${{DateTime.now().toString().substring(0, 4)}} {company_dart}${{license.trim().isNotEmpty ? "\\n$license" : ""}}',
                            style: const TextStyle(color: Colors.white),
                          )"""
        ]
        if about_cfg["showSlogan"] and about_cfg["slogan"]:
            slogan_dart = _escape_dart_sq(about_cfg["slogan"])
            banner_children.append(
                f"""                          const SizedBox(height: 6),
                          Text(
                            '{slogan_dart}',
                            style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                color: Colors.white),
                          )"""
            )
        banner_children_str = ",\n".join(banner_children)
        widgets.append(
            f"""              Container(
                decoration: const BoxDecoration(color: Color(0xFF2c8cff)),
                padding:
                    const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
                child: SelectionArea(
                    child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
{banner_children_str}
                        ],
                      ),
                    ),
                  ],
                )),
              ).marginSymmetric(vertical: 4.0)"""
        )

    if not widgets:
        return "              const SizedBox.shrink()"
    return ",\n".join(widgets)


def build_mobile_version_tile(about_cfg: dict) -> str:
    if about_cfg["showWebsite"]:
        w_url = _escape_dart_sq(about_cfg["websiteUrl"])
        w_label = _escape_dart_sq(_website_display_label(about_cfg))
        return f"""            SettingsTile(
                onPressed: (context) async {{
                  await launchUrl(Uri.parse('{w_url}'));
                }},
                title: Text('${{translate('Version')}}: $version'),
                value: Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text('{w_label}',
                      style: TextStyle(
                        decoration: TextDecoration.underline,
                      )),
                ),
                leading: Icon(Icons.info)),"""
    return """            SettingsTile(
                title: Text('${translate('Version')}: $version'),
                leading: Icon(Icons.info)),"""


def build_mobile_tail_tiles(about_cfg: dict) -> str:
    tiles = []
    if about_cfg["showPrivacy"]:
        p_url = _escape_dart_sq(about_cfg["privacyUrl"])
        p_text = (
            f"'{_escape_dart_sq(about_cfg['privacyLabel'])}'"
            if about_cfg["privacyLabel"]
            else 'translate("Privacy Statement")'
        )
        tiles.append(
            f"""            SettingsTile(
              title: Text({p_text}),
              onPressed: (context) =>
                  launchUrlString('{p_url}'),
              leading: Icon(Icons.privacy_tip),
            )"""
        )
    if about_cfg["showCopyright"]:
        company_dart = _escape_dart_sq(about_cfg["company"])
        if about_cfg["showSlogan"] and about_cfg["slogan"]:
            slogan_dart = _escape_dart_sq(about_cfg["slogan"])
            tiles.append(
                f"""            SettingsTile(
              title: Text('Copyright © ${{DateTime.now().toString().substring(0, 4)}} {company_dart}'),
              value: Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('{slogan_dart}'),
              ),
              leading: Icon(Icons.copyright),
            )"""
            )
        else:
            tiles.append(
                f"""            SettingsTile(
              title: Text('Copyright © ${{DateTime.now().toString().substring(0, 4)}} {company_dart}'),
              leading: Icon(Icons.copyright),
            )"""
            )
    if not tiles:
        return ""
    return ",\n".join(tiles) + "\n"


def build_mobile_show_about(about_cfg: dict) -> str:
    children = ["        Text('Version: $version')"]
    if about_cfg["showWebsite"]:
        w_url = _escape_dart_sq(about_cfg["websiteUrl"])
        w_label = _escape_dart_sq(_website_display_label(about_cfg))
        children.append(
            f"""        InkWell(
            onTap: () async {{
              const url = '{w_url}';
              await launchUrl(Uri.parse(url));
            }},
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('{w_label}',
                  style: TextStyle(
                    decoration: TextDecoration.underline,
                  )),
            ))"""
        )
    if about_cfg["showCopyright"]:
        company_dart = _escape_dart_sq(about_cfg["company"])
        children.append(
            f"        Text('Copyright © ${{DateTime.now().toString().substring(0, 4)}} {company_dart}')"
        )
        if about_cfg["showSlogan"] and about_cfg["slogan"]:
            slogan_dart = _escape_dart_sq(about_cfg["slogan"])
            children.append(
                f"        Text('{slogan_dart}', style: const TextStyle(fontWeight: FontWeight.w700))"
            )
    children_str = ",\n".join(children) + ","
    return f"""void showAbout(OverlayDialogManager dialogManager) {{
  dialogManager.show((setState, close, context) {{
    return CustomAlertDialog(
      title: Text(translate('About RustDesk')),
      content: Wrap(direction: Axis.vertical, spacing: 12, children: [
{children_str}
      ]),
      actions: [],
    );
  }}, clickMaskDismiss: true, backDismiss: true);
}}"""


def build_sciter_show_about(about_cfg: dict) -> str:
    parts = [
        '            <div>Version: " + handler.get_version() + " \\',
        '            <div>Fingerprint: " + handler.get_fingerprint() + " \\',
    ]
    if about_cfg["showPrivacy"]:
        p_url = _escape_tis_html(about_cfg["privacyUrl"])
        p_label_expr = (
            f'"{_escape_tis_html(about_cfg["privacyLabel"])}"'
            if about_cfg["privacyLabel"]
            else 'translate("Privacy Statement")'
        )
        parts.append(
            f'            <div .link .custom-event url=\'{p_url}\'>" + {p_label_expr} + "</div> \\'
        )
    if about_cfg["showWebsite"]:
        w_url = _escape_tis_html(about_cfg["websiteUrl"])
        w_label_expr = (
            f'"{_escape_tis_html(about_cfg["websiteLabel"])}"'
            if about_cfg["websiteLabel"]
            else 'translate("Website")'
        )
        parts.append(
            f'            <div .link .custom-event url=\'{w_url}\'>" + {w_label_expr} + "</div> \\'
        )
    if about_cfg["showCopyright"]:
        company_html = _escape_tis_html(about_cfg["company"])
        slogan_line = ""
        if about_cfg["showSlogan"] and about_cfg["slogan"]:
            slogan_html = _escape_tis_html(about_cfg["slogan"])
            slogan_line = f"\n            <p style='font-weight: bold'>{slogan_html}</p>\\"
        parts.append(
            f"\t    <div style='background: #2c8cff; color: white; padding: 1em; margin-top: 1em;'>Copyright &copy; 2026 {company_html}\\\n"
            f'            <br />" + handler.get_license() + " \\{slogan_line}\n'
            f"            </div>\\"
        )
    body = "\n".join(parts)
    return (
        '    function showAbout() {\n'
        '        var name = handler.get_app_name();\n'
        '        msgbox("custom-nocancel-nook-hasclose", translate("About") + " " + name, "<div style=\'line-height: 2em\'> \\\n'
        f'{body}\n'
        '        </div>", "", function(el) {\n'
        '            if (el && el.attributes) {\n'
        "                handler.open_url(el.attributes['url']);\n"
        '            };\n'
        '        }, 400, get_msgbox_width());\n'
        '    }'
    )


OLD_DESKTOP_ABOUT_BLOCK = """              InkWell(
                  onTap: () {
                    launchUrlString('https://rustdesk.com/privacy.html');
                  },
                  child: Text(
                    translate('Privacy Statement'),
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0)),
              InkWell(
                  onTap: () {
                    launchUrlString('https://rustdesk.com');
                  },
                  child: Text(
                    translate('Website'),
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0)),
              Container(
                decoration: const BoxDecoration(color: Color(0xFF2c8cff)),
                padding:
                    const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
                child: SelectionArea(
                    child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Copyright © ${DateTime.now().toString().substring(0, 4)} Purslane Tech Pte. Ltd.\\n$license',
                            style: const TextStyle(color: Colors.white),
                          ),
                          Text(
                            translate('Slogan_tip'),
                            style: TextStyle(
                                fontWeight: FontWeight.w800,
                                color: Colors.white),
                          )
                        ],
                      ),
                    ),
                  ],
                )),
              ).marginSymmetric(vertical: 4.0)"""

OLD_MOBILE_VERSION_TILE = """            SettingsTile(
                onPressed: (context) async {
                  await launchUrl(Uri.parse(url));
                },
                title: Text('${translate('Version')}: $version'),
                value: Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text('rustdesk.com',
                      style: TextStyle(
                        decoration: TextDecoration.underline,
                      )),
                ),
                leading: Icon(Icons.info)),"""

OLD_MOBILE_PRIVACY_TILE = """            SettingsTile(
              title: Text(translate("Privacy Statement")),
              onPressed: (context) =>
                  launchUrlString('https://rustdesk.com/privacy.html'),
              leading: Icon(Icons.privacy_tip),
            )
"""

OLD_MOBILE_SHOW_ABOUT = """void showAbout(OverlayDialogManager dialogManager) {
  dialogManager.show((setState, close, context) {
    return CustomAlertDialog(
      title: Text(translate('About RustDesk')),
      content: Wrap(direction: Axis.vertical, spacing: 12, children: [
        Text('Version: $version'),
        InkWell(
            onTap: () async {
              const url = 'https://rustdesk.com/';
              await launchUrl(Uri.parse(url));
            },
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('rustdesk.com',
                  style: TextStyle(
                    decoration: TextDecoration.underline,
                  )),
            )),
      ]),
      actions: [],
    );
  }, clickMaskDismiss: true, backDismiss: true);
}"""

OLD_SCITER_SHOW_ABOUT = (
    '    function showAbout() {\n'
    '        var name = handler.get_app_name();\n'
    '        msgbox("custom-nocancel-nook-hasclose", translate("About") + " " + name, "<div style=\'line-height: 2em\'> \\\n'
    '            <div>Version: " + handler.get_version() + " \\\n'
    '            <div>Fingerprint: " + handler.get_fingerprint() + " \\\n'
    '            <div .link .custom-event url=\'https://rustdesk.com/privacy.html\'>" + translate("Privacy Statement") + "</div> \\\n'
    '            <div .link .custom-event url=\'https://rustdesk.com\'>" + translate("Website") + "</div> \\\n'
    "\t    <div style='background: #2c8cff; color: white; padding: 1em; margin-top: 1em;'>Copyright &copy; 2026 Purslane Tech Pte. Ltd.\\\n"
    '            <br />" + handler.get_license() + " \\\n'
    '            <p style=\'font-weight: bold\'>" + translate("Slogan_tip") + "</p>\\\n'
    '            </div>\\\n'
    '        </div>", "", function(el) {\n'
    '            if (el && el.attributes) {\n'
    "                handler.open_url(el.attributes['url']);\n"
    '            };\n'
    '        }, 400, get_msgbox_width());\n'
    '    }'
)

# ==========================================
# Extracted multi-line code blocks for replacement
# ==========================================
OLD_LOAD_POWERED = """Widget loadPowered(BuildContext context) {
  if (bind.mainGetBuildinOption(key: "hide-powered-by-me") == 'Y') {
    return SizedBox.shrink();
  }
  return MouseRegion(
    cursor: SystemMouseCursors.click,
    child: GestureDetector(
      onTap: () {
        launchUrl(Uri.parse('https://rustdesk.com'));
      },
      child: Opacity(
          opacity: 0.5,
          child: Text(
            translate("powered_by_me"),
            overflow: TextOverflow.clip,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(fontSize: 9, decoration: TextDecoration.underline),
          )),
    ),
  ).marginOnly(top: 6);
}"""

NEW_LOAD_POWERED = """Widget loadPowered(BuildContext context) {
  return const SizedBox.shrink();
}"""

OLD_TAB_TEXT = """child: const Text(
                              "RustDesk",
                              style: TextStyle(fontSize: 13),
                            )"""

NEW_TAB_TEXT = """child: Text(
                              bind.mainGetAppNameSync(),
                              style: const TextStyle(fontSize: 13),
                            )"""

# ==========================================
# Part 2: Replacement rules mapping
# ==========================================
REPLACEMENTS = {
    "res/DEBIAN/preinst": [
        ('service rustdesk stop', f'service {NEW_PREFIX} stop')
    ],
    "Cargo.toml": [
        ('Copyright © 2026 Purslane Tech Pte. Ltd.', f'Copyright © 2026 {_escape_dq(NEW_COMPANY)}.'),
        ('ProductName = "RustDesk"', f'ProductName = "{NEW_EXE_BASE_NAME}"'),
        ('FileDescription = "RustDesk Remote Desktop"', f'FileDescription = "{NEW_EXE_BASE_NAME} Remote Desktop"'),
        ('OriginalFilename = "rustdesk.exe"', f'OriginalFilename = "{NEW_EXE_NAME}"'),
        ('name = "RustDesk"', f'name = "{NEW_EXE_BASE_NAME}"')
    ],
    "build.py": [
        ("'cp ../res/scalable.svg tmpdeb/usr/share/icons/hicolor/scalable/apps/rustdesk.svg'", "'true'"),
        ("'cp res/scalable.svg tmpdeb/usr/share/icons/hicolor/scalable/apps/rustdesk.svg'", "'true'"),
        (
            "'cp ../res/128x128@2x.png tmpdeb/usr/share/icons/hicolor/256x256/apps/rustdesk.png'",
            "'cp ../src/custom.txt tmpdeb/usr/share/rustdesk/custom.txt || true')\n    system2('cp ../bg.png tmpdeb/usr/share/rustdesk/bg.png || true')\n    system2('cp ../res/128x128@2x.png tmpdeb/usr/share/icons/hicolor/256x256/apps/rustdesk.png'",
        ),
        (
            "'cp res/128x128@2x.png tmpdeb/usr/share/icons/hicolor/256x256/apps/rustdesk.png'",
            "'cp src/custom.txt tmpdeb/usr/share/rustdesk/custom.txt || true')\n                system2('cp bg.png tmpdeb/usr/share/rustdesk/bg.png || true')\n                system2('cp res/128x128@2x.png tmpdeb/usr/share/icons/hicolor/256x256/apps/rustdesk.png'",
        ),
        ('Package: rustdesk', f'Package: {NEW_PREFIX}'),
        ('Maintainer: rustdesk <info@rustdesk.com>', f'Maintainer: {NEW_PREFIX} <{NEW_EMAIL}>'),
        ('Homepage: https://rustdesk.com', f'Homepage: {NEW_URL}'),
        ('cp ../res/rustdesk.service tmpdeb/usr/share/rustdesk/files/systemd/', f'cp ../res/{NEW_PREFIX}.service tmpdeb/usr/share/{NEW_PREFIX}/files/systemd/{NEW_PREFIX}.service'),
        ('cp res/rustdesk.service tmpdeb/usr/share/rustdesk/files/systemd/', f'cp res/{NEW_PREFIX}.service tmpdeb/usr/share/{NEW_PREFIX}/files/systemd/{NEW_PREFIX}.service'),
        ("mv tmpdeb/usr/bin/rustdesk tmpdeb/usr/share/rustdesk/", f"mv tmpdeb/usr/bin/{NEW_EXE_BASE_NAME} tmpdeb/usr/share/{NEW_PREFIX}/"),
        ('tmpdeb/usr/share/rustdesk', f'tmpdeb/usr/share/{NEW_PREFIX}'),
        ('applications/rustdesk.desktop', f'applications/{NEW_PREFIX}.desktop'),
        ('applications/rustdesk-link.desktop', f'applications/{NEW_PREFIX}-link.desktop'),
        ('cp ../res/rustdesk.desktop', f'cp ../res/{NEW_PREFIX}.desktop'),
        ('cp ../res/rustdesk-link.desktop', f'cp ../res/{NEW_PREFIX}-link.desktop'),
        ('cp res/rustdesk.desktop', f'cp res/{NEW_PREFIX}.desktop'),
        ('cp res/rustdesk-link.desktop', f'cp res/{NEW_PREFIX}-link.desktop'),
        ('rustdesk.deb', f'{NEW_PREFIX}.deb'),
        ("strip tmpdeb/usr/bin/rustdesk", f"strip tmpdeb/usr/bin/{NEW_EXE_BASE_NAME}"),
        ("rm tmpdeb/usr/bin/rustdesk || true", f"rm tmpdeb/usr/bin/{NEW_EXE_BASE_NAME} || true"),
        ("rustdesk-%s.deb", f"{NEW_PREFIX}-%s.deb"),
        ("rustdesk*.deb", f"{NEW_PREFIX}*.deb"),
        (r'target\\release\\rustdesk.exe', f'target\\\\release\\\\{NEW_EXE_NAME}'),
        ('target/release/rustdesk.exe', f'target/release/{NEW_EXE_NAME}'),
        ('rustdesk.exe', NEW_EXE_NAME),
        ('rustdesk_portable.exe', f'{NEW_PREFIX}_portable.exe'),
        ('rustdesk-{version}-install.exe', f'{NEW_PREFIX}-{{version}}-install.exe'),
        ('apps/rustdesk.png', f'apps/{NEW_PREFIX}.png'),
        (
            "system2('cp -rf ../target/release/service ./build/macos/Build/Products/Release/RustDesk.app/Contents/MacOS/')",
            f'system2(\'cp -rf ../target/release/service "./build/macos/Build/Products/Release/{NEW_APP_NAME}.app/Contents/MacOS/"\')'
        )
    ],
    "flutter/macos/Runner/Configs/AppInfo.xcconfig": [
        ('PRODUCT_NAME = RustDesk', f'PRODUCT_NAME = {NEW_APP_NAME}'),
        ('PRODUCT_BUNDLE_IDENTIFIER = com.carriez.flutterHbb', f'PRODUCT_BUNDLE_IDENTIFIER = {NEW_PACKAGE_NAME}'),
        (
            'PRODUCT_COPYRIGHT = Copyright © 2026 Purslane Tech Pte. Ltd. All rights reserved.',
            f'PRODUCT_COPYRIGHT = Copyright © 2026 {_escape_xcconfig(NEW_COMPANY)}. All rights reserved.'
        )
    ],
    "res/msi/preprocess.py": [
        ('default="Purslane Tech Pte. Ltd.",', f'default={json.dumps(NEW_COMPANY)},')
    ],
    "flutter/macos/Runner.xcodeproj/project.pbxproj": [
        ('PRODUCT_BUNDLE_IDENTIFIER = com.carriez.rustdesk;', f'PRODUCT_BUNDLE_IDENTIFIER = {NEW_PACKAGE_NAME};')
    ],
    "flutter/macos/Runner/Info.plist": [
        ('<string>com.carriez.rustdesk</string>', f'<string>{NEW_PACKAGE_NAME}</string>'),
        ('<string>rustdesk</string>', f'<string>{NEW_PREFIX}</string>')
    ],
    # Android customization: change applicationId while keeping Gradle namespace & ffi.FFI intact for JNI safety
    "flutter/android/app/build.gradle": [
        ('applicationId "com.carriez.flutter_hbb"', f'applicationId "{NEW_PACKAGE_NAME}"')
    ],
    "flutter/android/app/src/main/AndroidManifest.xml": [
        ('android:label="RustDesk"', f'android:label="{NEW_APP_NAME}"'),
        ('android:label="RustDesk Input"', f'android:label="{NEW_APP_NAME} Input"'),
        ('<data android:scheme="rustdesk" />', f'<data android:scheme="{NEW_PREFIX}" />'),
        ('com.carriez.flutter_hbb.DEBUG_BOOT_COMPLETED', f'{NEW_PACKAGE_NAME}.DEBUG_BOOT_COMPLETED')
    ],
    "flutter/android/app/src/main/res/values/strings.xml": [
        ('<string name="app_name">RustDesk</string>', f'<string name="app_name">{NEW_APP_NAME}</string>'),
        ('when RustDesk screen sharing', f'when {NEW_APP_NAME} screen sharing'),
        ('Keeps the RustDesk remote desktop host', f'Keeps the {NEW_APP_NAME} remote desktop host')
    ],
    "flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/BootReceiver.kt": [
        ('const val DEBUG_BOOT_COMPLETED = "com.carriez.flutter_hbb.DEBUG_BOOT_COMPLETED"', f'const val DEBUG_BOOT_COMPLETED = "{NEW_PACKAGE_NAME}.DEBUG_BOOT_COMPLETED"'),
        ('"RustDesk is Open"', f'"{NEW_APP_NAME} is Open"')
    ],
    "flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/MainService.kt": [
        ('const val DEFAULT_NOTIFY_TITLE = "RustDesk"', f'const val DEFAULT_NOTIFY_TITLE = "{NEW_APP_NAME}"'),
        ('val channelName = "RustDesk Service"', f'val channelName = "{NEW_APP_NAME} Service"'),
        ('description = "RustDesk Service Channel"', f'description = "{NEW_APP_NAME} Service Channel"')
    ],
    "flutter/linux/my_application.cc": [
        ('theme, "rustdesk"', f'theme, "{NEW_PREFIX}"')
    ],
    "res/rustdesk.desktop": [
        ('Name=RustDesk', f'Name={NEW_APP_NAME}'),
        ('Exec=rustdesk %u', f'Exec={NEW_PREFIX} %u'),
        ('Icon=rustdesk', f'Icon={NEW_PREFIX}'),
        ('StartupWMClass=rustdesk', f'StartupWMClass={NEW_PREFIX}')
    ],
    "res/rustdesk-link.desktop": [
        ('Name=RustDesk', f'Name={NEW_APP_NAME}'),
        ('MimeType=x-scheme-handler/rustdesk;', f'MimeType=x-scheme-handler/{NEW_PREFIX};'),
        ('TryExec=rustdesk', f'TryExec={NEW_PREFIX}'),
        ('Exec=rustdesk %u', f'Exec={NEW_PREFIX} %u'),
        ('Icon=rustdesk', f'Icon={NEW_PREFIX}'),
        ('StartupWMClass=rustdesk', f'StartupWMClass={NEW_PREFIX}')
    ],
    "res/rustdesk.service": [
        ('Description=RustDesk', f'Description={NEW_APP_NAME}'),
        ('ExecStart=/usr/bin/rustdesk --service', f'ExecStart=/usr/bin/{NEW_PREFIX} --service'),
        ('ExecStop=pkill -f "rustdesk --"', f'ExecStop=pkill -f "{NEW_PREFIX} --"'),
        ('PIDFile=/run/rustdesk.pid', f'PIDFile=/run/{NEW_PREFIX}.pid')
    ],
    "res/DEBIAN/postinst": [
        ('ln -f -s /usr/share/rustdesk/rustdesk /usr/bin/rustdesk', f'ln -f -s /usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME} /usr/bin/{NEW_PREFIX}'),
        ('/usr/share/rustdesk', f'/usr/share/{NEW_PREFIX}'),
        ('/etc/systemd/system/rustdesk.service', f'/etc/systemd/system/{NEW_PREFIX}.service'),
        ('/usr/lib/systemd/system/rustdesk.service', f'/usr/lib/systemd/system/{NEW_PREFIX}.service'),
        ('/usr/lib/systemd/user/rustdesk.service', f'/usr/lib/systemd/user/{NEW_PREFIX}.service'),
        ('files/systemd/rustdesk.service', f'files/systemd/{NEW_PREFIX}.service'),
        ('systemctl enable rustdesk', f'systemctl enable {NEW_PREFIX}'),
        ('systemctl start rustdesk', f'systemctl start {NEW_PREFIX}'),
        ('pkill -f "rustdesk --"', f'pkill -f "{NEW_PREFIX} --"')
    ],
    "res/DEBIAN/prerm": [
        ('rm -f /usr/bin/rustdesk', f'rm -f /usr/bin/{NEW_PREFIX}'),
        ('systemctl stop rustdesk', f'systemctl stop {NEW_PREFIX}'),
        ('systemctl disable rustdesk', f'systemctl disable {NEW_PREFIX}'),
        ('/etc/systemd/system/rustdesk.service', f'/etc/systemd/system/{NEW_PREFIX}.service'),
        ('/usr/lib/systemd/system/rustdesk.service', f'/usr/lib/systemd/system/{NEW_PREFIX}.service'),
        ('user stop rustdesk', f'user stop {NEW_PREFIX}'),
        ('/usr/lib/systemd/user/rustdesk.service', f'/usr/lib/systemd/user/{NEW_PREFIX}.service'),
        ("grep -E 'rustdesk +--server'", f"grep -E '{NEW_PREFIX} +--server'")
    ],
    "res/rpm-flutter.spec": [
        ('Name:       rustdesk', f'Name:       {NEW_PREFIX}'),
        ('URL:        https://rustdesk.com', f'URL:        {NEW_URL}'),
        ('Vendor:     rustdesk <info@rustdesk.com>', f'Vendor:     {NEW_PREFIX} <{NEW_EMAIL}>'),
        ('mkdir -p "%{buildroot}/usr/share/rustdesk" && cp -r ${HBB}/flutter/build/linux/x64/release/bundle/* -t "%{buildroot}/usr/share/rustdesk"', f'mkdir -p "%{{buildroot}}/usr/share/{NEW_PREFIX}" && cp -r ${{HBB}}/flutter/build/linux/x64/release/bundle/* -t "%{{buildroot}}/usr/share/{NEW_PREFIX}"'),
        ('install -Dm 644 $HBB/res/rustdesk.service -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.service -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk.desktop -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.desktop -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk-link.desktop -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}-link.desktop -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/128x128@2x.png "%{buildroot}/usr/share/icons/hicolor/256x256/apps/rustdesk.png"', f'install -Dm 644 $HBB/res/128x128@2x.png "%{{buildroot}}/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png"'),
        ('install -Dm 644 $HBB/res/scalable.svg "%{buildroot}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg"\n', ''),
        ('/usr/share/icons/hicolor/scalable/apps/rustdesk.svg\n', ''),
        ('/usr/share/icons/hicolor/256x256/apps/rustdesk.png', f'/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png'),
        ('/usr/share/rustdesk/*', f'/usr/share/{NEW_PREFIX}/*'),
        ('/usr/share/rustdesk/files/rustdesk.service', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.service'),
        ('/usr/share/rustdesk/files/rustdesk.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.desktop'),
        ('/usr/share/rustdesk/files/rustdesk-link.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}-link.desktop'),
        ('/etc/systemd/system/rustdesk.service', f'/etc/systemd/system/{NEW_PREFIX}.service'),
        ('ln -sf /usr/share/rustdesk/rustdesk /usr/bin/rustdesk', f'ln -sf /usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME} /usr/bin/{NEW_PREFIX}'),
        ('systemctl stop rustdesk', f'systemctl stop {NEW_PREFIX}'),
        ('systemctl disable rustdesk', f'systemctl disable {NEW_PREFIX}'),
        ('systemctl enable rustdesk', f'systemctl enable {NEW_PREFIX}'),
        ('systemctl start rustdesk', f'systemctl start {NEW_PREFIX}'),
        ('rm /usr/bin/rustdesk', f'rm /usr/bin/{NEW_PREFIX}'),
        ('rmdir /usr/share/rustdesk', f'rmdir /usr/share/{NEW_PREFIX}'),
        ('/usr/share/applications/rustdesk.desktop', f'/usr/share/applications/{NEW_PREFIX}.desktop'),
        ('/usr/share/applications/rustdesk-link.desktop', f'/usr/share/applications/{NEW_PREFIX}-link.desktop')
    ],
    "res/rpm-flutter-suse.spec": [
        ('Name:       rustdesk', f'Name:       {NEW_PREFIX}'),
        ('URL:        https://rustdesk.com', f'URL:        {NEW_URL}'),
        ('Vendor:     rustdesk <info@rustdesk.com>', f'Vendor:     {NEW_PREFIX} <{NEW_EMAIL}>'),
        ('mkdir -p "%{buildroot}/usr/share/rustdesk" && cp -r ${HBB}/flutter/build/linux/x64/release/bundle/* -t "%{buildroot}/usr/share/rustdesk"', f'mkdir -p "%{{buildroot}}/usr/share/{NEW_PREFIX}" && cp -r ${{HBB}}/flutter/build/linux/x64/release/bundle/* -t "%{{buildroot}}/usr/share/{NEW_PREFIX}"'),
        ('install -Dm 644 $HBB/res/rustdesk.service -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.service -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk.desktop -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.desktop -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk-link.desktop -t "%{buildroot}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}-link.desktop -t "%{{buildroot}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/128x128@2x.png "%{buildroot}/usr/share/icons/hicolor/256x256/apps/rustdesk.png"', f'install -Dm 644 $HBB/res/128x128@2x.png "%{{buildroot}}/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png"'),
        ('install -Dm 644 $HBB/res/scalable.svg "%{buildroot}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg"\n', ''),
        ('/usr/share/icons/hicolor/scalable/apps/rustdesk.svg\n', ''),
        ('/usr/share/icons/hicolor/256x256/apps/rustdesk.png', f'/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png'),
        ('/usr/share/rustdesk/*', f'/usr/share/{NEW_PREFIX}/*'),
        ('/usr/share/rustdesk/files/rustdesk.service', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.service'),
        ('/usr/share/rustdesk/files/rustdesk.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.desktop'),
        ('/usr/share/rustdesk/files/rustdesk-link.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}-link.desktop'),
        ('/etc/systemd/system/rustdesk.service', f'/etc/systemd/system/{NEW_PREFIX}.service'),
        ('ln -sf /usr/share/rustdesk/rustdesk /usr/bin/rustdesk', f'ln -sf /usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME} /usr/bin/{NEW_PREFIX}'),
        ('systemctl stop rustdesk', f'systemctl stop {NEW_PREFIX}'),
        ('systemctl disable rustdesk', f'systemctl disable {NEW_PREFIX}'),
        ('systemctl enable rustdesk', f'systemctl enable {NEW_PREFIX}'),
        ('systemctl start rustdesk', f'systemctl start {NEW_PREFIX}'),
        ('rm /usr/bin/rustdesk', f'rm /usr/bin/{NEW_PREFIX}'),
        ('rmdir /usr/share/rustdesk', f'rmdir /usr/share/{NEW_PREFIX}'),
        ('/usr/share/applications/rustdesk.desktop', f'/usr/share/applications/{NEW_PREFIX}.desktop'),
        ('/usr/share/applications/rustdesk-link.desktop', f'/usr/share/applications/{NEW_PREFIX}-link.desktop')
    ],
    "res/PKGBUILD": [
        ('pkgname=rustdesk', f'pkgname={NEW_PREFIX}'),
        ('mkdir -p "${pkgdir}/usr/share/rustdesk" && cp -r ${HBB}/flutter/build/linux/x64/release/bundle/* -t "${pkgdir}/usr/share/rustdesk"', f'mkdir -p "${{pkgdir}}/usr/share/{NEW_PREFIX}" && cp -r ${{HBB}}/flutter/build/linux/x64/release/bundle/* -t "${{pkgdir}}/usr/share/{NEW_PREFIX}"'),
        ('ln -s /usr/share/rustdesk/rustdesk usr/bin/rustdesk', f'ln -s /usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME} usr/bin/{NEW_PREFIX}'),
        ('install -Dm 644 $HBB/res/rustdesk.service -t "${pkgdir}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.service -t "${{pkgdir}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk.desktop -t "${pkgdir}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}.desktop -t "${{pkgdir}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/rustdesk-link.desktop -t "${pkgdir}/usr/share/rustdesk/files"', f'install -Dm 644 $HBB/res/{NEW_PREFIX}-link.desktop -t "${{pkgdir}}/usr/share/{NEW_PREFIX}/files"'),
        ('install -Dm 644 $HBB/res/128x128@2x.png "${pkgdir}/usr/share/icons/hicolor/256x256/apps/rustdesk.png"', f'install -Dm 644 $HBB/res/128x128@2x.png "${{pkgdir}}/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png"'),
        ('  install -Dm 644 $HBB/res/scalable.svg "${pkgdir}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg"\n', '')
    ],
    "res/pacman_install": [
        ('/usr/share/rustdesk/files/rustdesk.service', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.service'),
        ('/etc/systemd/system/rustdesk.service', f'/etc/systemd/system/{NEW_PREFIX}.service'),
        ('/usr/share/rustdesk/files/rustdesk.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}.desktop'),
        ('/usr/share/rustdesk/files/rustdesk-link.desktop', f'/usr/share/{NEW_PREFIX}/files/{NEW_PREFIX}-link.desktop'),
        ('/usr/share/applications/rustdesk.desktop', f'/usr/share/applications/{NEW_PREFIX}.desktop'),
        ('/usr/share/applications/rustdesk-link.desktop', f'/usr/share/applications/{NEW_PREFIX}-link.desktop'),
        ('systemctl enable rustdesk', f'systemctl enable {NEW_PREFIX}'),
        ('systemctl start rustdesk', f'systemctl start {NEW_PREFIX}'),
        ('systemctl stop rustdesk', f'systemctl stop {NEW_PREFIX}'),
        ('systemctl disable rustdesk', f'systemctl disable {NEW_PREFIX}')
    ],
    "appimage/AppImageBuilder-x86_64.yml": [
        (r'cp ../res/$i\x$i.png ./AppDir/usr/share/icons/hicolor/$i\x$i/apps/rustdesk.png', rf'cp ../res/$i\x$i.png ./AppDir/usr/share/icons/hicolor/$i\x$i/apps/{NEW_PREFIX}.png'),
        ('- mkdir -p ./AppDir/usr/share/icons/hicolor/scalable/apps/; cp ../res/scalable.svg ./AppDir/usr/share/icons/hicolor/scalable/apps/rustdesk.svg', f'- mkdir -p ./AppDir/usr/share/icons/hicolor/256x256/apps/; cp ../res/128x128@2x.png ./AppDir/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png'),
        ('    id: rustdesk', f'    id: {NEW_PREFIX}'),
        ('    name: rustdesk', f'    name: {NEW_APP_NAME}'),
        ('    icon: rustdesk', f'    icon: {NEW_PREFIX}'),
        ('    exec: usr/share/rustdesk/rustdesk', f'    exec: usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME}'),
        ('$APPDIR/usr/share/rustdesk/lib', f'$APPDIR/usr/share/{NEW_PREFIX}/lib')
    ],
    "appimage/AppImageBuilder-aarch64.yml": [
        (r'cp ../res/$i\x$i.png ./AppDir/usr/share/icons/hicolor/$i\x$i/apps/rustdesk.png', rf'cp ../res/$i\x$i.png ./AppDir/usr/share/icons/hicolor/$i\x$i/apps/{NEW_PREFIX}.png'),
        ('- mkdir -p ./AppDir/usr/share/icons/hicolor/scalable/apps/; cp ../res/scalable.svg ./AppDir/usr/share/icons/hicolor/scalable/apps/rustdesk.svg', f'- mkdir -p ./AppDir/usr/share/icons/hicolor/256x256/apps/; cp ../res/128x128@2x.png ./AppDir/usr/share/icons/hicolor/256x256/apps/{NEW_PREFIX}.png'),
        ('    id: rustdesk', f'    id: {NEW_PREFIX}'),
        ('    name: rustdesk', f'    name: {NEW_APP_NAME}'),
        ('    icon: rustdesk', f'    icon: {NEW_PREFIX}'),
        ('    exec: usr/share/rustdesk/rustdesk', f'    exec: usr/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME}'),
        ('$APPDIR/usr/share/rustdesk/lib', f'$APPDIR/usr/share/{NEW_PREFIX}/lib')
    ],
    "flatpak/rustdesk.json": [
        ('"id": "com.rustdesk.RustDesk"', f'"id": "{NEW_PACKAGE_NAME}"'),
        ('"command": "rustdesk"', f'"command": "{NEW_PREFIX}"'),
        ('"rename-desktop-file": "rustdesk.desktop"', f'"rename-desktop-file": "{NEW_PREFIX}.desktop"'),
        ('"rename-icon": "rustdesk"', f'"rename-icon": "{NEW_PREFIX}"'),
        ('"mkdir -p /app/bin && ln -s /app/share/rustdesk/rustdesk /app/bin/rustdesk"', f'"mkdir -p /app/bin && ln -s /app/share/{NEW_PREFIX}/{NEW_EXE_BASE_NAME} /app/bin/{NEW_PREFIX}"'),
        ('"path": "com.rustdesk.RustDesk.metainfo.xml"', f'"path": "{NEW_PACKAGE_NAME}.metainfo.xml"')
    ],
    "flatpak/com.rustdesk.RustDesk.metainfo.xml": [
        ('<id>com.rustdesk.RustDesk</id>', f'<id>{NEW_PACKAGE_NAME}</id>'),
        ('<launchable type="desktop-id">com.rustdesk.RustDesk.desktop</launchable>', f'<launchable type="desktop-id">{NEW_PACKAGE_NAME}.desktop</launchable>'),
        ('<name>RustDesk</name>', f'<name>{NEW_APP_NAME}</name>'),
        ('https://rustdesk.com', NEW_URL)
    ],
    "flutter/lib/common.dart": [
        (OLD_LOAD_POWERED, NEW_LOAD_POWERED),
        ('https://rustdesk.com', NEW_URL)
    ],
    "flutter/lib/desktop/pages/connection_page.dart": [
        ('https://rustdesk.com/pricing', NEW_URL)
    ],
    "flutter/lib/desktop/pages/desktop_home_page.dart": [
        ('https://rustdesk.com/download', NEW_URL),
        ('https://rustdesk.com/docs/en/client/linux/#x11-required', NEW_URL),
        ('https://rustdesk.com/docs/en/client/linux/#login-screen', NEW_URL)
    ],
    "flutter/lib/desktop/pages/desktop_setting_page.dart": [
        (OLD_DESKTOP_ABOUT_BLOCK, build_desktop_about_block(ABOUT_CFG)),
    ],
    "flutter/lib/desktop/pages/install_page.dart": [
        ('https://rustdesk.com/privacy.html', NEW_PRIVACY_URL)
    ],
    "flutter/lib/desktop/widgets/tabbar_widget.dart": [
        (OLD_TAB_TEXT, NEW_TAB_TEXT)
    ],
    "flutter/lib/mobile/pages/connection_page.dart": [
        ('https://rustdesk.com/download', NEW_WEBSITE_URL)
    ],
    "flutter/lib/mobile/pages/settings_page.dart": [
        (OLD_MOBILE_SHOW_ABOUT, build_mobile_show_about(ABOUT_CFG)),
        (OLD_MOBILE_VERSION_TILE, build_mobile_version_tile(ABOUT_CFG)),
        (OLD_MOBILE_PRIVACY_TILE, build_mobile_tail_tiles(ABOUT_CFG)),
        ("const url = 'https://rustdesk.com/';", f"const url = '{_escape_dart_sq(NEW_WEBSITE_URL)}';"),
    ],
    "src/ui/index.tis": [
        (OLD_SCITER_SHOW_ABOUT, build_sciter_show_about(ABOUT_CFG)),
        ('https://rustdesk.com/blog/id-relay-set/', NEW_WEBSITE_URL),
        ('https://rustdesk.com/download', NEW_WEBSITE_URL),
        ('https://rustdesk.com', NEW_WEBSITE_URL),
    ],
    "flutter/windows/CMakeLists.txt": [
        ('project(rustdesk LANGUAGES CXX)', f'project({NEW_EXE_BASE_NAME} LANGUAGES CXX)'),
        ('set(BINARY_NAME "rustdesk")', f'set(BINARY_NAME "{NEW_EXE_BASE_NAME}")')
    ],
    "flutter/linux/CMakeLists.txt": [
        ('set(BINARY_NAME "rustdesk")', f'set(BINARY_NAME "{NEW_EXE_BASE_NAME}")'),
        ('set(APPLICATION_ID "com.carriez.flutter_hbb")', f'set(APPLICATION_ID "{NEW_PACKAGE_NAME}")')
    ],
    "flutter/windows/runner/Runner.rc": [
        ('"CompanyName", "Purslane Tech Pte. Ltd."', f'"CompanyName", "{_escape_dq(NEW_COMPANY)}"'),
        ('"FileDescription", "RustDesk Remote Desktop"', f'"FileDescription", "{NEW_EXE_BASE_NAME} Remote Desktop"'),
        ('"InternalName", "rustdesk"', f'"InternalName", "{NEW_EXE_BASE_NAME}"'),
        ('"LegalCopyright", "Copyright © 2026 Purslane Tech Pte. Ltd. All rights reserved."', f'"LegalCopyright", "Copyright © 2026 {_escape_dq(NEW_COMPANY)}. All rights reserved."'),
        ('"OriginalFilename", "rustdesk.exe"', f'"OriginalFilename", "{NEW_EXE_NAME}"'),
        ('"ProductName", "RustDesk"', f'"ProductName", "{NEW_EXE_BASE_NAME}"')
    ],
    "libs/hbb_common/src/config.rs": [
        ('RwLock::new("RustDesk".to_owned())', f'RwLock::new("{NEW_EXE_BASE_NAME}".to_owned())'),
        ('"https://rustdesk.com/docs/en/"', f'"{NEW_URL}/"'),
        ('"https://rustdesk.com/docs/en/manual/linux/#x11-required"', f'"{NEW_URL}/"'),
        ('&["rs-ny.rustdesk.com"]', f'&["{NEW_IP}"]'),
        ('"OeVuKk5nlHiXp+APNn0Y3pC1Iwpwn44JGqrQCsWqmBw="', f'"{NEW_PUB_KEY}"'),
        ('pub static ref PROD_RENDEZVOUS_SERVER: RwLock<String> = RwLock::new("".to_owned());', f'pub static ref PROD_RENDEZVOUS_SERVER: RwLock<String> = RwLock::new("{NEW_IP}".to_owned());')
    ],
    "libs/hbb_common/src/lib.rs": [
        ('"https://api.rustdesk.com/version/latest"', f'"{NEW_URL}/version/latest"')
    ],
    "libs/portable/Cargo.toml": [
        ('Copyright © 2026 Purslane Tech Pte. Ltd.', f'Copyright © 2026 {_escape_dq(NEW_COMPANY)}.'),
        ('ProductName = "RustDesk"', f'ProductName = "{NEW_EXE_BASE_NAME}"'),
        ('OriginalFilename = "rustdesk.exe"', f'OriginalFilename = "{NEW_EXE_NAME}"'),
        ('FileDescription = "RustDesk Remote Desktop"', f'FileDescription = "{NEW_EXE_BASE_NAME} Remote Desktop"')
    ],
    "libs/portable/generate.py": [
        ('default is rustdesk.exe', f'default is {NEW_EXE_NAME}'),
        ("options.executable = 'rustdesk.exe'", f"options.executable = '{NEW_EXE_NAME}'")
    ],
    "libs/portable/src/main.rs": [
        ('APP_PREFIX: &str = "rustdesk"', f'APP_PREFIX: &str = "{NEW_PREFIX}"')
    ],
    "src/auth_2fa.rs": [
        ('ISSUER: &str = "RustDesk"', f'ISSUER: &str = "{NEW_EXE_BASE_NAME}"')
    ],
    "src/clipboard.rs": [
        ('"RustDesk placeholder to clear the file clipboard"', f'"{NEW_EXE_BASE_NAME} placeholder to clear the file clipboard"')
    ],
    "src/common.rs": [
        ('"https://admin.rustdesk.com"', f'"{NEW_URL}"'),
        # NOTE: NEVER rewrite `is_public()` to match NEW_DOMAIN!
        # `is_public(url)` disables /api/sysinfo, /api/heartbeat, /api/audit, and /api/switch-grant
        # when true; it must remain matching only upstream `rustdesk.com`.
        ('"https://admin.rustdesk.com/api/login"', f'"{NEW_URL}/api/login"'),
        ('"5Qbwsde3unUcJBtrx9ZkvUmwFNoExHzpryHuPUdqlWM="', f'"{NEW_PUB_KEY}"')
    ],
    "src/lang.rs": [
        ('&& name != "powered_by_me"', ' ')
    ],
}

# ==========================================
# Part 3: Core execution logic
# ==========================================
def apply_customization():
    print(f"Info: Starting customization for target app: {NEW_APP_NAME}")
    success_count = 0
    fail_count = 0

    for filepath, rules in REPLACEMENTS.items():
        if not os.path.exists(filepath):
            print(f"Skip: File does not exist: {filepath}")
            fail_count += 1
            continue
            
        try:
            with open(filepath, 'r', encoding='utf-8') as f:
                content = f.read()

            original_content = content
            missed_in_file = 0
            for old_str, new_str in rules:
                if old_str not in content:
                    missed_in_file += 1
                    print(f"Warn: Rule did not match in {filepath}: {old_str.splitlines()[0][:70]!r}")
                else:
                    content = content.replace(old_str, new_str)
            if missed_in_file:
                print(f"Warn: {filepath} had {missed_in_file} unmatched rule(s)")
                
            if content != original_content:
                with open(filepath, 'w', encoding='utf-8') as f:
                    f.write(content)
                print(f"Success: Modified file: {filepath}")
                success_count += 1
            else:
                print(f"Skip: No modification needed for: {filepath}")
                
        except Exception as e:
            print(f"Error: Failed to modify {filepath}: {e}")
            fail_count += 1

    print("\n" + "="*35)
    print(f"Customization done! Successfully modified {success_count} files, skipped/failed {fail_count} files.")
    print("="*35)

    # Rename desktop files to NEW_PREFIX
    if os.path.exists("res/rustdesk.desktop"):
        try:
            os.rename("res/rustdesk.desktop", f"res/{NEW_PREFIX}.desktop")
            print(f"Success: Renamed res/rustdesk.desktop to res/{NEW_PREFIX}.desktop")
        except Exception as e:
            print(f"Error: Failed to rename res/rustdesk.desktop: {e}")
    if os.path.exists("res/rustdesk-link.desktop"):
        try:
            os.rename("res/rustdesk-link.desktop", f"res/{NEW_PREFIX}-link.desktop")
            print(f"Success: Renamed res/rustdesk-link.desktop to res/{NEW_PREFIX}-link.desktop")
        except Exception as e:
            print(f"Error: Failed to rename res/rustdesk-link.desktop: {e}")
    if os.path.exists("res/rustdesk.service"):
        try:
            os.rename("res/rustdesk.service", f"res/{NEW_PREFIX}.service")
            print(f"Success: Renamed res/rustdesk.service to res/{NEW_PREFIX}.service")
        except Exception as e:
            print(f"Error: Failed to rename res/rustdesk.service: {e}")
    if os.path.exists("res/pam.d/rustdesk.debian"):
        try:
            os.rename("res/pam.d/rustdesk.debian", f"res/pam.d/{NEW_PREFIX}.debian")
            print(f"Success: Renamed res/pam.d/rustdesk.debian to res/pam.d/{NEW_PREFIX}.debian")
        except Exception as e:
            print(f"Error: Failed to rename res/pam.d/rustdesk.debian: {e}")
    if os.path.exists("flatpak/com.rustdesk.RustDesk.metainfo.xml"):
        try:
            os.rename("flatpak/com.rustdesk.RustDesk.metainfo.xml", f"flatpak/{NEW_PACKAGE_NAME}.metainfo.xml")
            print(f"Success: Renamed flatpak/com.rustdesk.RustDesk.metainfo.xml to flatpak/{NEW_PACKAGE_NAME}.metainfo.xml")
        except Exception as e:
            print(f"Error: Failed to rename flatpak/com.rustdesk.RustDesk.metainfo.xml: {e}")

    # ==========================================
    # Part 4: custom.txt dynamic decryption and write
    # ==========================================
    custom_txt_b64 = os.getenv("CUSTOM_TXT_BASE64", "")
    if custom_txt_b64:
        try:
            os.makedirs("src", exist_ok=True)
            with open("src/custom.txt", "w", encoding="utf-8", newline="\n") as f:
                f.write(custom_txt_b64.strip())
            print("Success: custom.txt written successfully")
        except Exception as e:
            print(f"Error: Failed to write custom.txt: {e}")

    # ==========================================
    # Part 4.5: Custom background image decryption and write
    # ==========================================
    bg_png_b64 = os.getenv("BG_PNG_BASE64", "")
    if bg_png_b64:
        try:
            bg_data = base64.b64decode(bg_png_b64.strip())
            # Save in root
            with open("bg.png", "wb") as f:
                f.write(bg_data)
            print("Success: bg.png written successfully in root")
            # Save in flutter assets
            if os.path.exists("flutter/assets"):
                with open("flutter/assets/bg.png", "wb") as f:
                    f.write(bg_data)
                print("Success: bg.png written successfully to flutter/assets")
        except Exception as e:
            print(f"Error: Failed to write custom background image: {e}")

    # ==========================================
    # Part 5: Git patch auto-injection engine
    # ==========================================
    apply_patches_str = os.getenv("APPLY_PATCHES", "")
    patch_ids = [p.strip() for p in apply_patches_str.split(",") if p.strip()] if apply_patches_str else []
    
    # Auto-enable patch 09 (printer Win32 crash check) to prevent native DLL crashes in customized clients
    if "09" not in patch_ids:
        print("Info: Custom client detected, auto enabling patch '09' (printer DLL Win32 check)")
        patch_ids.append("09")

    if patch_ids:
        print(f"Info: Found patches to apply: {patch_ids}")
        
        patch_dir = "patches"
        if os.path.exists(patch_dir):
            for filename in sorted(os.listdir(patch_dir)):
                if filename.endswith(".patch"):
                    parts = filename.split("_", 1)
                    if parts:
                        idx = parts[0].strip()
                        if idx in patch_ids:
                            print(f"Info: Applying patch: {filename}")
                            patch_path = os.path.join(patch_dir, filename)
                            cmd = ["git", "apply", "--recount", "--ignore-whitespace", "--whitespace=nowarn", patch_path]
                            res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                            if res.returncode == 0:
                                print(f"Success: Applied patch successfully: {filename}")
                            else:
                                print(f"Error: Failed to apply patch {filename}: {res.stderr}")

if __name__ == '__main__':
    apply_customization()