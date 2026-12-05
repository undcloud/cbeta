#!/usr/bin/env python3
"""生成构建占位图标（白底 + 灰色圆角块）。

品牌图标（大象 logo）不随仓库分发：新克隆先跑本脚本，
`flutter build` / `flutter test` 即可正常进行；发版前用
`generate_app_icons.py`（需要本地未入库的源图）覆盖成品牌图标。

用法:
    python3 tool/image_tools/generate_placeholder_icons.py           # 只补缺失
    python3 tool/image_tools/generate_placeholder_icons.py --force   # 全部覆盖
    python3 tool/image_tools/generate_placeholder_icons.py --check   # 发版护栏

--check 语义：若 App 图标仍是占位图则以退出码 1 阻断发版
（release 流程在 generate_app_icons.py 之后跑它，防止把白图标包发出去）。

依赖: Pillow。占位图是确定性的纯几何图形，任何机器跑出字节一致，
--check 按像素比较（重编码 PNG 跨 Pillow 版本可能有差异，不用文件哈希）。
"""

import argparse
import sys
from pathlib import Path

from PIL import Image, ImageDraw

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

# 与 generate_app_icons.py 的输出清单一致（少了任何一项构建都会报错）。
LEGACY_SIZES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}
ADAPTIVE_SIZES = {
    "mipmap-mdpi": 108,
    "mipmap-hdpi": 162,
    "mipmap-xhdpi": 216,
    "mipmap-xxhdpi": 324,
    "mipmap-xxxhdpi": 432,
}

# 灰色与品牌图标的描边色一致，占位版看起来像「没上色的正式版」。
FILL = (152, 160, 174, 255)
CONTENT_RATIO = 0.60  # 内容长边 / 画布长边
CORNER_RATIO = 0.18   # 圆角半径 / 画布长边


def targets(root: Path) -> dict[Path, int]:
    out: dict[Path, int] = {}
    res = root / "android/app/src/main/res"
    for directory, size in LEGACY_SIZES.items():
        out[res / directory / "ic_launcher.png"] = size
    for directory, size in ADAPTIVE_SIZES.items():
        out[res / directory / "ic_launcher_foreground.png"] = size
    out[root / "assets/app_icon.png"] = 256
    # 分享彈窗的下載二維碼（pubspec 已宣告，缺檔會斷構建）。
    # 佔位版是白底灰塊；真碼用 generate_download_qr.py 生成（含大象圖標）。
    out[root / "assets/download_qr.png"] = 240
    out[root / "web/favicon.png"] = 32
    for name, size in (
        ("Icon-192.png", 192),
        ("Icon-512.png", 512),
        ("Icon-maskable-192.png", 192),
        ("Icon-maskable-512.png", 512),
    ):
        out[root / "web/icons" / name] = size
    return out


def render(size: int) -> Image.Image:
    image = Image.new("RGBA", (size, size), (255, 255, 255, 255))
    draw = ImageDraw.Draw(image)
    margin = round(size * (1 - CONTENT_RATIO) / 2)
    draw.rounded_rectangle(
        [margin, margin, size - 1 - margin, size - 1 - margin],
        radius=round(size * CORNER_RATIO),
        fill=FILL,
    )
    return image


def is_placeholder(path: Path, size: int) -> bool:
    """按像素判断文件是否等于占位图（缺文件也视为占位）。"""
    if not path.exists():
        return True
    try:
        with Image.open(path) as handle:
            actual = handle.convert("RGBA")
    except OSError:
        return False
    if actual.size != (size, size):
        return False
    return actual.tobytes() == render(size).tobytes()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--force", action="store_true", help="覆盖已有文件")
    parser.add_argument(
        "--check", action="store_true", help="占位图仍存在时退出码 1（发版护栏）"
    )
    args = parser.parse_args()

    files = targets(args.root)

    if args.check:
        stale = [
            path.relative_to(args.root)
            for path, size in files.items()
            if is_placeholder(path, size)
        ]
        if stale:
            print("以下图标仍是占位图，发版前请先跑 generate_app_icons.py：")
            for path in stale:
                print(f"  {path}")
            return 1
        print("品牌图标已就位。")
        return 0

    written = skipped = 0
    for path, size in files.items():
        if path.exists() and not args.force:
            skipped += 1
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        render(size).save(path, "PNG", optimize=True)
        written += 1
    print(f"写出 {written} 个占位图标，跳过已存在 {skipped} 个（--force 可覆盖）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
