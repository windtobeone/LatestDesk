import argparse
import base64
import io
import os
import sys
from PIL import Image, ImageDraw, ImageFont


def colorize_to_solid(img, color=(255, 255, 255, 255)):
    """Colorize non-transparent areas of a transparent PNG to a solid RGBA color."""
    if img.mode != "RGBA":
        img = img.convert("RGBA")
    _, _, _, a = img.split()
    solid_img = Image.new("RGBA", img.size, color)
    return Image.composite(solid_img, Image.new("RGBA", img.size, (0, 0, 0, 0)), a)


def load_base64_source(path_or_b64):
    """Read raw base64 string from a file path (if it exists) or treat input directly as base64."""
    if not path_or_b64:
        return ""
    candidate = str(path_or_b64).strip()
    if not candidate:
        return ""
    if os.path.isfile(candidate):
        print(f"Info: Reading base64 string from file: {candidate}")
        try:
            with open(candidate, "r", encoding="utf-8") as f:
                candidate = f.read().strip()
        except Exception as e:
            print(f"Error: Failed to read base64 file '{candidate}': {e}")
            return ""
    if "base64," in candidate:
        candidate = candidate.split("base64,", 1)[1].strip()
    return candidate


def decode_rgba_image(path_or_b64, label):
    """Decode a base64 PNG/image source into an RGBA PIL Image, or return None if empty."""
    b64_str = load_base64_source(path_or_b64)
    if not b64_str:
        return None
    try:
        raw = base64.b64decode(b64_str)
        img = Image.open(io.BytesIO(raw))
        if img.mode != "RGBA":
            img = img.convert("RGBA")
        return img
    except Exception as e:
        print(f"Warning: Failed to decode {label} image: {e}")
        return None


def fit_to_square_rgba(img):
    """Ensure app icon master is square without distorting non-square fallback logos."""
    if img.width == img.height:
        return img
    side = max(img.width, img.height)
    canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    offset_x = (side - img.width) // 2
    offset_y = (side - img.height) // 2
    canvas.paste(img, (offset_x, offset_y), img)
    return canvas


def fit_ui_logo_rgba(img, max_w=600, max_h=120):
    """
    Preserve uploaded UI logo aspect ratio and transparency.
    Keep up to 600x120 (@2x Retina for Flutter's 300x60 BoxFit.contain container);
    only downscale if larger, never upscale or stretch.
    """
    w, h = img.size
    if w <= max_w and h <= max_h:
        return img.copy()
    scale = min(max_w / float(w), max_h / float(h))
    new_w = max(1, int(round(w * scale)))
    new_h = max(1, int(round(h * scale)))
    return img.resize((new_w, new_h), Image.Resampling.LANCZOS)


def parse_hex_color(hex_str, fallback):
    s = (hex_str or "").strip()
    if s.startswith("#"):
        s = s[1:]
    if len(s) == 6:
        try:
            return (int(s[0:2], 16), int(s[2:4], 16), int(s[4:6], 16), 255)
        except ValueError:
            pass
    return fallback


def synthesize_ui_logo(icon_img, app_name, text_color):
    """Synthesize a crisp 600x120 (@2x) horizontal UI Logo from square icon + app_name."""
    logo_canvas = Image.new("RGBA", (600, 120), (0, 0, 0, 0))
    icon_h = 84
    icon_w = max(1, int(round(icon_img.width * (icon_h / float(icon_img.height)))))
    resized_ui_icon = icon_img.resize((icon_w, icon_h), Image.Resampling.LANCZOS)

    layout = os.getenv("LOGO_LAYOUT", "IconLeft").strip().lower()
    font_size_str = os.getenv("LOGO_FONT_SIZE", "22")
    try:
        base_font_size = int(font_size_str)
    except ValueError:
        base_font_size = 22
    font_size = max(16, base_font_size * 2)

    if layout == "iconright":
        logo_canvas.paste(resized_ui_icon, (570 - icon_w, 18), resized_ui_icon)
        text_x = 30
    else:
        logo_canvas.paste(resized_ui_icon, (30, 18), resized_ui_icon)
        text_x = 30 + icon_w + 24

    draw = ImageDraw.Draw(logo_canvas)
    font = None
    font_paths = [
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
        "msyh.ttc",
        "arial.ttf",
    ]
    for path in font_paths:
        try:
            font = ImageFont.truetype(path, font_size)
            break
        except IOError:
            continue
    if font is None:
        font = ImageFont.load_default()

    label = (app_name or "").strip()
    if label:
        if hasattr(draw, "textbbox"):
            bbox = draw.textbbox((0, 0), label, font=font)
            text_h = bbox[3] - bbox[1]
            text_y = 60 - text_h // 2 - bbox[1]
        elif hasattr(draw, "textsize"):
            _, text_h = draw.textsize(label, font=font)
            text_y = 60 - text_h // 2
        else:
            text_y = 40
        draw.text((text_x, text_y), label, fill=text_color, font=font)

    return logo_canvas


def resolve_auto_asset(explicit_arg, env_name, target_dir, filename):
    """
    Resolve an asset source in priority order:
      1. Explicit CLI argument
      2. Environment variable
      3. Auto-discovered `<target_dir>/custom_assets/<filename>` (ensures compatibility even
         when GitHub Actions runs an older workflow YAML from the default branch)
    """
    if explicit_arg and str(explicit_arg).strip():
        return explicit_arg
    env_val = os.getenv(env_name, "").strip()
    if env_val:
        return env_val
    auto_path = os.path.join(target_dir, "custom_assets", filename)
    if os.path.isfile(auto_path):
        return auto_path
    return ""


def generate_icons(
    icon_source,
    app_name,
    target_dir=".",
    light_logo_source="",
    dark_logo_source="",
):
    # Prefer dedicated custom_assets/icon_base64.txt when present so legacy workflow calls
    # passing `logo_base64.txt` still pick up the clean square app icon automatically.
    auto_icon_file = os.path.join(target_dir, "custom_assets", "icon_base64.txt")
    icon_img = None
    if os.path.isfile(auto_icon_file):
        icon_img = decode_rgba_image(auto_icon_file, "app icon (custom_assets/icon_base64.txt)")
    if icon_img is None:
        icon_img = decode_rgba_image(icon_source, "app icon")

    light_src = resolve_auto_asset(
        light_logo_source, "LIGHT_LOGO_BASE64_FILE", target_dir, "logo_light_base64.txt"
    )
    dark_src = resolve_auto_asset(
        dark_logo_source, "DARK_LOGO_BASE64_FILE", target_dir, "logo_dark_base64.txt"
    )

    light_logo_img = decode_rgba_image(light_src, "light theme logo")
    dark_logo_img = decode_rgba_image(dark_src, "dark theme logo")

    if icon_img is None and light_logo_img is None and dark_logo_img is None:
        print("Skip: No custom icon or light/dark logo base64 provided. Keeping default assets.")
        return

    print(
        f"Info: Starting multi-platform visual asset generation (App Name: {app_name}, "
        f"has_icon={icon_img is not None}, has_light_logo={light_logo_img is not None}, "
        f"has_dark_logo={dark_logo_img is not None})..."
    )

    res_dir = os.path.join(target_dir, "res")
    assets_dir = os.path.join(target_dir, "flutter", "assets")

    # ==========================================
    # Part A: Multi-platform App & Tray Icons (strictly from icon_img; padded square if non-square)
    # ==========================================
    if icon_img is not None:
        sq_icon = fit_to_square_rgba(icon_img)

        # 1. General asset templates and macOS launcher master
        if os.path.exists(res_dir):
            sq_icon.save(os.path.join(res_dir, "icon.png"), "PNG")

            mac_icon_large = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
            resized_85 = sq_icon.resize((870, 870), Image.Resampling.LANCZOS)
            mac_icon_large.paste(resized_85, (77, 77), resized_85)
            mac_icon_large.save(os.path.join(res_dir, "mac-icon.png"), "PNG")
            print("Success: Generated general asset templates and macOS launcher master icons.")
        else:
            print("Skip: res directory not found, skipping master template generation.")

        # 2. Windows app and tray icons (.ico)
        win_res_dir = os.path.join(target_dir, "flutter", "windows", "runner", "resources")
        if os.path.exists(win_res_dir):
            sq_icon.save(
                os.path.join(win_res_dir, "app_icon.ico"),
                format="ICO",
                sizes=[(16, 16), (32, 32), (48, 48), (128, 128), (256, 256)],
            )
            if os.path.exists(res_dir):
                sq_icon.save(
                    os.path.join(res_dir, "icon.ico"),
                    format="ICO",
                    sizes=[(16, 16), (32, 32), (48, 48), (128, 128), (256, 256)],
                )
                sq_icon.save(
                    os.path.join(res_dir, "tray-icon.ico"),
                    format="ICO",
                    sizes=[(16, 16), (32, 32)],
                )
            print("Success: Generated Windows app and tray icons.")
        else:
            print("Skip: Windows runner resource directory not found.")

        # 3. macOS Tray light and dark icons
        if os.path.exists(res_dir):
            mac_tray_dark = colorize_to_solid(sq_icon, (255, 255, 255, 255)).resize(
                (32, 32), Image.Resampling.LANCZOS
            )
            mac_tray_dark.save(os.path.join(res_dir, "mac-tray-dark-x2.png"), "PNG")

            mac_tray_light = colorize_to_solid(sq_icon, (0, 0, 0, 255)).resize(
                (32, 32), Image.Resampling.LANCZOS
            )
            mac_tray_light.save(os.path.join(res_dir, "mac-tray-light-x2.png"), "PNG")
            print("Success: Generated macOS tray icons (light and dark).")

        # 4. Linux multi-size app icons
        if os.path.exists(res_dir):
            sq_icon.resize((32, 32), Image.Resampling.LANCZOS).save(
                os.path.join(res_dir, "32x32.png"), "PNG"
            )
            sq_icon.resize((64, 64), Image.Resampling.LANCZOS).save(
                os.path.join(res_dir, "64x64.png"), "PNG"
            )
            sq_icon.resize((128, 128), Image.Resampling.LANCZOS).save(
                os.path.join(res_dir, "128x128.png"), "PNG"
            )
            sq_icon.resize((256, 256), Image.Resampling.LANCZOS).save(
                os.path.join(res_dir, "128x128@2x.png"), "PNG"
            )
            print("Success: Generated Linux multi-size app icons.")

        # 5. Flutter fallback UI icon (256x256 PNG)
        if os.path.exists(assets_dir):
            sq_icon.resize((256, 256), Image.Resampling.LANCZOS).save(
                os.path.join(assets_dir, "icon.png"), "PNG"
            )

        # 6. Android launcher, adaptive foreground, and notification icons
        android_sizes = {
            "mipmap-mdpi": (48, 24, 108),
            "mipmap-hdpi": (72, 36, 162),
            "mipmap-xhdpi": (96, 48, 216),
            "mipmap-xxhdpi": (144, 72, 324),
            "mipmap-xxxhdpi": (192, 96, 432),
        }
        android_base_path = os.path.join(
            target_dir, "flutter", "android", "app", "src", "main", "res"
        )
        if os.path.exists(android_base_path):
            for folder, (launcher_size, stat_size, fg_size) in android_sizes.items():
                folder_path = os.path.join(android_base_path, folder)
                os.makedirs(folder_path, exist_ok=True)

                resized_launcher = sq_icon.resize(
                    (launcher_size, launcher_size), Image.Resampling.LANCZOS
                )
                resized_launcher.save(os.path.join(folder_path, "ic_launcher.png"), "PNG")
                resized_launcher.save(
                    os.path.join(folder_path, "ic_launcher_round.png"), "PNG"
                )

                # Android 8.0+ (API 26+) Adaptive Icon foreground: center inside 66dp/108dp safe zone
                fg_canvas = Image.new("RGBA", (fg_size, fg_size), (0, 0, 0, 0))
                inner_size = max(1, round(fg_size * 66 / 108))
                inner_icon = sq_icon.resize(
                    (inner_size, inner_size), Image.Resampling.LANCZOS
                )
                offset = (fg_size - inner_size) // 2
                fg_canvas.paste(inner_icon, (offset, offset), inner_icon)
                fg_canvas.save(
                    os.path.join(folder_path, "ic_launcher_foreground.png"), "PNG"
                )

                white_stat_icon = colorize_to_solid(
                    sq_icon, (255, 255, 255, 255)
                ).resize((stat_size, stat_size), Image.Resampling.LANCZOS)
                white_stat_icon.save(os.path.join(folder_path, "ic_stat_logo.png"), "PNG")
            print(
                "Success: Generated Android launcher, adaptive foreground, and status notification icons."
            )
        else:
            print("Skip: Android res directory not found.")

        # 7. macOS AppIconset package generation
        mac_iconset_path = os.path.join(
            target_dir,
            "flutter",
            "macos",
            "Runner",
            "Assets.xcassets",
            "AppIcon.appiconset",
        )
        if os.path.exists(mac_iconset_path):
            no_padding = os.getenv("MACOS_NO_PADDING", "").strip().lower() in (
                "true",
                "1",
                "yes",
                "y",
            )
            mac_sizes = [
                ("app_icon_16.png", 16),
                ("app_icon_32.png", 32),
                ("app_icon_64.png", 64),
                ("app_icon_128.png", 128),
                ("app_icon_256.png", 256),
                ("app_icon_512.png", 512),
                ("app_icon_1024.png", 1024),
            ]
            for filename, size in mac_sizes:
                if no_padding:
                    out_img = sq_icon.resize((size, size), Image.Resampling.LANCZOS)
                else:
                    # Apple macOS HIG icon safe margin (~9% transparent padding + rounded mask)
                    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
                    inner_size = max(1, int(round(size * 0.82)))
                    offset = (size - inner_size) // 2
                    resized = sq_icon.resize(
                        (inner_size, inner_size), Image.Resampling.LANCZOS
                    )
                    radius = max(1, int(round(inner_size * 0.22)))
                    mask = Image.new("L", (inner_size, inner_size), 0)
                    draw = ImageDraw.Draw(mask)
                    draw.rounded_rectangle(
                        (0, 0, inner_size - 1, inner_size - 1), radius=radius, fill=255
                    )
                    canvas.paste(resized, (offset, offset), mask)
                    out_img = canvas
                out_img.save(os.path.join(mac_iconset_path, filename), "PNG")
            print(
                f"Success: Generated macOS AppIconset package (no_padding={no_padding})."
            )
        else:
            print("Skip: macOS Assets.xcassets directory not found.")
    else:
        print("Skip: No app icon source provided; keeping default platform app icons.")

    # ==========================================
    # Part B: Flutter Main Window Theme Logos (logo_light.png / logo_dark.png / logo.png)
    # ==========================================
    if os.path.exists(assets_dir):
        light_text_color = parse_hex_color(
            os.getenv("LOGO_TEXT_COLOR", "#222222"), (34, 34, 34, 255)
        )
        dark_text_color = parse_hex_color(
            os.getenv("LOGO_DARK_TEXT_COLOR", "#F2F2F2"), (242, 242, 242, 255)
        )

        out_light = None
        out_dark = None

        if light_logo_img is not None:
            out_light = fit_ui_logo_rgba(light_logo_img)
        if dark_logo_img is not None:
            out_dark = fit_ui_logo_rgba(dark_logo_img)

        if out_light is None and out_dark is None and icon_img is not None:
            # Neither custom UI logo uploaded: synthesize high-contrast light & dark logos from icon + app_name
            sq_icon = fit_to_square_rgba(icon_img)
            out_light = synthesize_ui_logo(sq_icon, app_name, light_text_color)
            out_dark = synthesize_ui_logo(sq_icon, app_name, dark_text_color)
            print(
                "Success: Synthesized light (#222222) and dark (#F2F2F2) horizontal UI logos from app icon."
            )
        else:
            if out_light is None:
                if icon_img is not None and out_dark is None:
                    out_light = synthesize_ui_logo(
                        fit_to_square_rgba(icon_img), app_name, light_text_color
                    )
                elif out_dark is not None:
                    out_light = out_dark.copy()
            if out_dark is None:
                if out_light is not None:
                    out_dark = out_light.copy()
                elif icon_img is not None:
                    out_dark = synthesize_ui_logo(
                        fit_to_square_rgba(icon_img), app_name, dark_text_color
                    )
            print(
                f"Success: Generated custom UI theme logos "
                f"(light={'custom' if light_logo_img is not None else 'fallback'}, "
                f"dark={'custom' if dark_logo_img is not None else 'fallback'})."
            )

        if out_light is not None:
            out_light.save(os.path.join(assets_dir, "logo_light.png"), "PNG")
            out_light.save(os.path.join(assets_dir, "logo.png"), "PNG")
        if out_dark is not None:
            out_dark.save(os.path.join(assets_dir, "logo_dark.png"), "PNG")
            if out_light is None:
                out_dark.save(os.path.join(assets_dir, "logo.png"), "PNG")
    else:
        print("Skip: flutter/assets directory not found.")

    print("All multi-platform customized visual assets generated successfully!")


def main():
    parser = argparse.ArgumentParser(
        description="Generate multi-platform custom client app icons and light/dark UI logos."
    )
    parser.add_argument(
        "icon_source",
        help="Path to base64 file (icon_base64.txt / logo_base64.txt) or raw base64 string",
    )
    parser.add_argument("app_name", help="Customized application display name")
    parser.add_argument(
        "target_dir",
        nargs="?",
        default=".",
        help="Target LatestDesk repository root directory (default: .)",
    )
    parser.add_argument(
        "--light-logo",
        dest="light_logo",
        default="",
        help="Optional path to light-theme UI logo base64 file or raw base64 string",
    )
    parser.add_argument(
        "--dark-logo",
        dest="dark_logo",
        default="",
        help="Optional path to dark-theme UI logo base64 file or raw base64 string",
    )
    args = parser.parse_args()
    generate_icons(
        args.icon_source,
        args.app_name,
        target_dir=args.target_dir,
        light_logo_source=args.light_logo,
        dark_logo_source=args.dark_logo,
    )


if __name__ == "__main__":
    main()
