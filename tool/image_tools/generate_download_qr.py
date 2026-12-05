#!/usr/bin/env python3
"""生成「扫码下载」二维码（中心带 App 图标）。

用法:
    python3 tool/image_tools/generate_download_qr.py

依赖: qrcode, Pillow
    apt-get install -y python3-qrcode        # 或 pip install "qrcode[pil]"

输出:
    docs/download_qr.png   位图，发行页／宣传图用（扫码器兼容性最好）
    docs/download_qr.svg   矢量，中心图标以 base64 <image> 内嵌
    assets/download_qr.png App 内「分享 App」弹窗用的同一张图
                           （不入库，見 .gitignore；缺檔時 App 顯示白塊）

要点（改这里之前先读）:
  * 纠错等级固定 H（约 30% 可恢复）。中心衬底+图标盖掉的面积只有 ~7%，
    留足余量；换成 L/M 就可能扫不出来。
  * 当前 APK 直链 84 字符 → 版本 8（49×49 模块）。v8 正中央 (24,24)
    有一个校正图形（alignment pattern），被图标整块盖住是预期行为，
    H 等级会把它当错误数据补回来。
  * 图标只盖正中，绝不碰四角 7×7 的定位图形（位置探测图形）。
  * 白色衬底必须有：app_icon 的象身偏深色，直接压黑模块会粘连。
  * 整张图（含静区）边长必须是网格数的整数倍，且衬底/图标尺寸取整到
    奇数个模块，否则缩放后模块边缘插值糊掉，小尺寸就扫不出来。
  * 想换下载目标用 --data。内容越短，QR 版本越低、模块越大，
    图标还能再放大。
"""

import argparse
import base64
import io
import sys
from pathlib import Path

import qrcode
from qrcode.constants import ERROR_CORRECT_H
from PIL import Image, ImageDraw

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

DEFAULT_DATA = (
    "https://gitee.com/undclouds/cbeta/releases/download/latest/"
    "app-arm64-v8a-release.apk"
)
DEFAULT_ICON = ROOT / "assets" / "app_icon.png"
DEFAULT_PNG = ROOT / "docs" / "download_qr.png"
DEFAULT_SVG = ROOT / "docs" / "download_qr.svg"
# App 內「分享 App」彈窗用的同一張圖（Image.asset），與 docs 版內容一致。
DEFAULT_ASSET = ROOT / "assets" / "download_qr.png"

# 静区按模块数计。整张图必须落在模块网格上（边长 = 网格数 × 整数），
# 否则缩图时模块边缘会被插值糊掉，实测 240–256px 就扫不出来。
BORDER = 2
# 图标与白色衬底相对「模块区」的比例，取整到奇数个模块才能正中对称。
#
# 这两个比例是量出来的上限：最严格的解码器 zbar 在 v8（49 模块）上，
# 衬底 13 模块（面积 7%）能读、15 模块（9%）就读不出。虽然手机相机
# （微信、Google Lens、系统相机）比 zbar 宽容得多，但取 zbar 也过得
# 去的尺寸最稳。要更大 logo 就换更短的数据（QR 版本降低、模块变大）。
LOGO_RATIO = 0.22
PLATE_RATIO = 0.27
# 衬底与图标之间至少留这么多模块的白边，图标深色才不会渗进黑模块。
PLATE_MIN_MARGIN = 1
# 衬底圆角半径 / 衬底边长
PLATE_CORNER = 0.22


def build_matrix(data: str) -> qrcode.QRCode:
    qr = qrcode.QRCode(
        version=None,  # 由数据长度自动决定
        error_correction=ERROR_CORRECT_H,
        box_size=1,
        border=BORDER,
    )
    qr.add_data(data)
    qr.make(fit=True)
    return qr


def load_icon(path: Path) -> Image.Image:
    with Image.open(path) as handle:
        icon = handle.convert("RGBA")
    if icon.width != icon.height:
        raise SystemExit(f"图标需要是正方形，实际 {icon.size}：{path}")
    return icon


def _odd_modules(count: int, ratio: float, minimum: int = 5) -> int:
    """把比例换算成奇数个模块，保证衬底与图标都能正中对称。"""
    value = max(minimum, round(count * ratio))
    return value if value % 2 else value + 1


def _logo_modules(modules: int) -> tuple[int, int]:
    """回傳（衬底模块数, 图标模块数），两者都是奇数且衬底居中包住图标。"""
    icon_modules = _odd_modules(modules, LOGO_RATIO)
    plate_modules = _odd_modules(modules, PLATE_RATIO)
    # 衬底至少比图标每边宽 PLATE_MIN_MARGIN 个模块。
    plate_modules = max(plate_modules, icon_modules + 2 * PLATE_MIN_MARGIN)
    if plate_modules % 2 == 0:
        plate_modules += 1
    return plate_modules, icon_modules


def _rounded_plate(plate_modules: int, icon_modules: int, module_px: int) -> Image.Image:
    """白底圆角衬底，图标居中贴在上方，返回可直接 paste 的 RGBA。

    尺寸全按整数模块算（module_px = 每模块像素），边缘对齐网格，
    缩图才不会糊。圆角只切掉四角各一小块白，不影响扫码。
    """
    side = plate_modules * module_px
    icon_side = icon_modules * module_px
    plate = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    draw = ImageDraw.Draw(plate)
    radius = max(1, int(side * PLATE_CORNER))
    draw.rounded_rectangle(
        [0, 0, side - 1, side - 1], radius=radius, fill=(255, 255, 255, 255)
    )
    icon = load_icon_cached(ICON_PATH).resize(
        (icon_side, icon_side), Image.LANCZOS
    )
    offset = (side - icon_side) // 2
    plate.alpha_composite(icon, (offset, offset))
    return plate


ICON_PATH: Path = DEFAULT_ICON


def load_icon_cached(path: Path) -> Image.Image:
    cached = getattr(load_icon_cached, "_cache", None)
    if cached is None or cached[0] != path:
        cached = (path, load_icon(path))
        load_icon_cached._cache = cached
    return cached[1]


def render_png(qr: qrcode.QRCode, module_px: int) -> Image.Image:
    """按「每模块 module_px 像素」整数倍渲染，边长一定落在网格上。"""
    matrix = qr.get_matrix()
    size = len(matrix)  # 含静区
    modules = size - 2 * BORDER
    pixels = size * module_px

    base = Image.new("RGB", (pixels, pixels), "#ffffff")
    draw = ImageDraw.Draw(base)
    for y, row in enumerate(matrix):
        for x, dark in enumerate(row):
            if dark:
                draw.rectangle(
                    [x * module_px, y * module_px,
                     (x + 1) * module_px - 1, (y + 1) * module_px - 1],
                    fill="#000000",
                )

    plate_modules, icon_modules = _logo_modules(modules)
    plate = _rounded_plate(plate_modules, icon_modules, module_px)

    origin = (pixels - plate.width) // 2
    base = base.convert("RGBA")
    base.alpha_composite(plate, (origin, origin))
    return base.convert("RGB")


def render_svg(qr: qrcode.QRCode, icon: Image.Image, pixels: int) -> str:
    """自己序列化 SVG，不用 qrcode 的 SVG factory。

    factory 輸出以 mm 為單位（`viewBox="0 0 25 25"`），要按它算圖標位置很彆扭；
    直接走模組矩陣可以沿用「1 單位 = 1 模組」，也和既有檔案的寫法一致。
    """
    matrix = qr.get_matrix()
    size = len(matrix)
    modules = size - 2 * BORDER

    # 逐列合併連續的黑模組，湊成尽量少的矩形，檔案才不會幾十 KB。
    segments = []
    for y, row in enumerate(matrix):
        x = 0
        while x < size:
            if not row[x]:
                x += 1
                continue
            run = 1
            while x + run < size and row[x + run]:
                run += 1
            segments.append(f"M{x} {y}h{run}v1h-{run}z")
            x += run
    path = "".join(segments)

    plate_modules, icon_modules = _logo_modules(modules)
    plate_side = float(plate_modules)
    icon_side = float(icon_modules)
    plate_x = BORDER + (modules - plate_side) / 2
    icon_x = BORDER + (modules - icon_side) / 2
    radius = plate_side * PLATE_CORNER

    buffer = io.BytesIO()
    icon.resize((128, 128), Image.LANCZOS).save(buffer, format="PNG")
    href = "data:image/png;base64," + base64.b64encode(
        buffer.getvalue()
    ).decode("ascii")

    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" '
        f'xmlns:xlink="http://www.w3.org/1999/xlink" '
        f'width="{pixels}" height="{pixels}" '
        f'viewBox="0 0 {size} {size}" shape-rendering="crispEdges">\n'
        f'  <rect width="100%" height="100%" fill="#ffffff"/>\n'
        f'  <path fill="#000000" d="{path}"/>\n'
        f'  <rect x="{plate_x:.3f}" y="{plate_x:.3f}" '
        f'width="{plate_side:.3f}" height="{plate_side:.3f}" '
        f'rx="{radius:.3f}" fill="#ffffff"/>\n'
        f'  <image x="{icon_x:.3f}" y="{icon_x:.3f}" '
        f'width="{icon_side:.3f}" height="{icon_side:.3f}" '
        f'preserveAspectRatio="xMidYMid meet" '
        f'shape-rendering="geometricPrecision" href="{href}"/>\n'
        f"</svg>\n"
    )


def main() -> int:
    global ICON_PATH

    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--data", default=DEFAULT_DATA, help="二维码内容")
    parser.add_argument("--icon", type=Path, default=DEFAULT_ICON)
    parser.add_argument("--png", type=Path, default=DEFAULT_PNG)
    parser.add_argument("--svg", type=Path, default=DEFAULT_SVG)
    parser.add_argument(
        "--asset",
        type=Path,
        default=DEFAULT_ASSET,
        help="App 內 Image.asset 用的同一張圖",
    )
    parser.add_argument("--pixels", type=int, default=912)
    parser.add_argument(
        "--check",
        action="store_true",
        help="生成后解回内容，确认中心图标没破坏可扫性",
    )
    args = parser.parse_args()

    ICON_PATH = args.icon
    if not ICON_PATH.exists():
        raise SystemExit(f"找不到图标：{ICON_PATH}")

    qr = build_matrix(args.data)
    print(f"内容 {len(args.data)} 字符 → 版本 {qr.version}，"
          f"{qr.modules_count}×{qr.modules_count} 模块，纠错 H")

    # 整张图（含静区）的边长必须落在模块网格上，所以真正输出的边长是
    # 「网格数 × 每模块像素」，--pixels 只是目标值，会就近取整。
    # get_matrix() 已含静区，网格数就是矩阵边长。
    grid = len(qr.get_matrix())
    module_px = max(1, round(args.pixels / grid))
    pixels = grid * module_px

    args.png.parent.mkdir(parents=True, exist_ok=True)
    image = render_png(qr, module_px)
    image.save(args.png)
    args.svg.write_text(
        render_svg(qr, load_icon(ICON_PATH), pixels), encoding="utf-8"
    )
    args.asset.parent.mkdir(parents=True, exist_ok=True)
    image.save(args.asset)
    print(f"写出 {args.png}（{pixels}×{pixels}，每模块 {module_px}px）")
    print(f"写出 {args.svg}")
    print(f"写出 {args.asset}")

    if args.check:
        check(args.png, args.data)
    return 0


def check(png_path: Path, expected: str) -> None:
    """用 pyzbar 解回内容；库不在就跳过并提示。"""
    try:
        from pyzbar.pyzbar import decode
    except ImportError:
        print("（跳过解码验证：未安装 pyzbar，"
              "可 apt-get install -y python3-pyzbar libzbar0）")
        return
    results = decode(Image.open(png_path))
    if not results:
        raise SystemExit(f"解码失败：{png_path} 扫不出来")
    text = results[0].data.decode("utf-8")
    if text != expected:
        raise SystemExit(f"解码内容不符：\n  {text}\n  {expected}")
    print(f"解码验证通过：{results[0].type} → {text}")


if __name__ == "__main__":
    sys.exit(main())
