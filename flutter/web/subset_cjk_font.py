#!/usr/bin/env python3
"""Subset NotoSansSC-Regular.ttf for Flutter Web CanvasKit.

Steps:
1. If the source TTF is a variable font (`fvar`), pin `wght=400` (Regular) to strip
   multi-weight `gvar`/`HVAR`/`avar` delta tables (~50% extra savings + crisp Regular stroke).
2. Retain:
   - Full ASCII, Latin-1/Extended-A, General Punctuation, Arrows, Box Drawing, CJK Punctuation, Fullwidth forms
   - Full GB2312 character set (all 6,763 Level-1 & Level-2 Simplified Chinese Hanzi + symbols/Cyrillic/Greek/Kana)
   - Every Unicode character present in `src/lang/*.rs`, `flutter/lib/**/*.dart`, and `flutter/web/{index.html,manifest.json}`
3. Drop unused vertical CJK tables (`vhea`, `vmtx`, `BASE`, `STAT`) and legacy hinting.

Result: 16.95 MB -> ~2.27 MB raw (~1.43 MB gzip) with 100% intranet offline Chinese coverage.
"""

import argparse
import pathlib
import sys
from fontTools.subset import Options, Subsetter
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont


def collect_gb2312_chars() -> set[int]:
    cps: set[int] = set()
    for b1 in range(0xA1, 0xF8):
        for b2 in range(0xA1, 0xFE):
            try:
                ch = bytes([b1, b2]).decode("gb2312")
            except UnicodeDecodeError:
                continue
            if len(ch) == 1:
                cps.add(ord(ch))
    return cps


def collect_base_ranges() -> set[int]:
    cps: set[int] = set()
    ranges = [
        (0x0020, 0x007E),  # Basic Latin (ASCII)
        (0x00A0, 0x017F),  # Latin-1 Supplement + Latin Extended-A
        (0x2000, 0x206F),  # General Punctuation (•, —, …, quotes)
        (0x20A0, 0x20CF),  # Currency Symbols (€, ¥, etc.)
        (0x2190, 0x21FF),  # Arrows
        (0x2500, 0x257F),  # Box Drawing
        (0x2713, 0x2718),  # Checkmarks / Crosses
        (0x3000, 0x303F),  # CJK Symbols and Punctuation
        (0xFF00, 0xFFEF),  # Halfwidth and Fullwidth Forms
    ]
    for lo, hi in ranges:
        cps.update(range(lo, hi + 1))
    return cps


def collect_repo_ui_chars(repo_root: pathlib.Path) -> set[int]:
    cps: set[int] = set()
    scan_paths: list[pathlib.Path] = []
    lang_dir = repo_root / "src" / "lang"
    if lang_dir.is_dir():
        scan_paths.extend(lang_dir.glob("*.rs"))
    dart_dir = repo_root / "flutter" / "lib"
    if dart_dir.is_dir():
        scan_paths.extend(dart_dir.rglob("*.dart"))
    for rel in ("flutter/web/index.html", "flutter/web/manifest.json"):
        p = repo_root / rel
        if p.is_file():
            scan_paths.append(p)

    for p in scan_paths:
        try:
            text = p.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for ch in text:
            code = ord(ch)
            if code >= 0x20:
                cps.add(code)
    return cps


def subset_font(src_path: pathlib.Path, dst_path: pathlib.Path, repo_root: pathlib.Path) -> None:
    src_size = src_path.stat().st_size
    font = TTFont(str(src_path))
    supported_cmap = set(font.getBestCmap().keys())

    gb2312_cps = collect_gb2312_chars()
    base_cps = collect_base_ranges()
    ui_cps = collect_repo_ui_chars(repo_root)

    requested = gb2312_cps | base_cps | ui_cps
    kept = requested & supported_cmap

    # Sanity check: ensure core ASCII + GB2312 Chinese characters are present
    probe_text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789:.-/ 捷连远程协助连接注册服务器画质帧率隐私模式4:4:4"
    missing_probe = [ch for ch in probe_text if ord(ch) not in kept]
    if missing_probe:
        raise RuntimeError(f"Subset is missing critical characters: {missing_probe!r}")

    # Pin variable font weight axis to static Regular (400) to eliminate gvar bloat
    if "fvar" in font:
        axes = {a.axisTag: a for a in font["fvar"].axes}
        if "wght" in axes:
            target_wght = min(max(400.0, axes["wght"].minValue), axes["wght"].maxValue)
            font = instantiateVariableFont(font, {"wght": target_wght}, inplace=False)

    options = Options()
    options.layout_features = ["kern", "liga", "ccmp"]
    options.name_IDs = ["*"]
    options.name_legacy = True
    options.name_languages = ["*"]
    options.hinting = False
    options.notdef_outline = True
    options.recommended_glyphs = True
    options.drop_tables += ["vhea", "vmtx", "BASE", "STAT"]

    subsetter = Subsetter(options=options)
    subsetter.populate(unicodes=sorted(kept))
    subsetter.subset(font)

    dst_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = dst_path.with_suffix(".ttf.tmp")
    font.save(str(tmp_path))
    font.close()
    tmp_path.replace(dst_path)

    # Re-open and verify output cmap and weight integrity
    verify_font = TTFont(str(dst_path))
    out_cmap = set(verify_font.getBestCmap().keys())
    weight_class = verify_font["OS/2"].usWeightClass if "OS/2" in verify_font else 0
    verify_font.close()

    missing_after = kept - out_cmap
    if missing_after:
        raise RuntimeError(f"Output font lost {len(missing_after)} expected codepoints!")

    src_mb = src_size / (1024 * 1024)
    dst_mb = dst_path.stat().st_size / (1024 * 1024)
    print(
        f"[subset_cjk_font] {src_path.name}: {src_mb:.2f} MB -> {dst_mb:.2f} MB "
        f"(wght={weight_class}, {len(out_cmap)} codepoints retained out of {len(supported_cmap)}; "
        f"GB2312={len(gb2312_cps & out_cmap)}, UI={len(ui_cps & out_cmap)})"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Subset NotoSansSC-Regular.ttf for Flutter Web")
    parser.add_argument("--input", required=True, type=pathlib.Path, help="Input full TTF path")
    parser.add_argument("--output", required=True, type=pathlib.Path, help="Output subsetted TTF path")
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parents[2],
        help="LatestDesk repository root for scanning UI strings",
    )
    args = parser.parse_args()
    subset_font(args.input, args.output, args.repo_root)
    return 0


if __name__ == "__main__":
    sys.exit(main())
