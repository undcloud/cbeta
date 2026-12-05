#!/usr/bin/env python3
"""从单张源图生成全部 App 图标。

桌面图标：保留原图白底（不透明）；
Web / 应用内图标：透明背景 + 细描边。

用法:
    python3 tool/image_tools/generate_app_icons.py [源图路径]

默认源图: tool/image_tools/微信图片_2026-11-05_173334_233.jpg
依赖: Pillow, numpy

处理流程:
  1. 从图片四边泛洪，只去掉与边缘连通的白色背景，保留象身内部白色；
  2. 边缘羽化并从白色反混合，消除 JPEG 白边；
  3. 清理被包住的纯白小块（例如象鼻与书本之间的空隙）；
  4. 桌面图标把抠好的象放回白底；Web / 应用内另加一圈浅灰细描边；
  5. 按 Android / Web / 应用内尺寸输出。
"""

import sys
from collections import deque
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
DEFAULT_SOURCE = HERE / "微信图片_2026-11-05_173334_233.jpg"
MASTER_PREVIEW = HERE / "app_icon_master.png"

# 背景判定：亮度接近纯白，且不带蓝色调。
# 背景是中性白（含少量 JPEG 噪点），象身即使很亮也带蓝紫色（B-R 约 18-30），
# 用蓝通道差可以避免泛洪从耳缘渗进耳朵。
BACKGROUND_TOL = 26
BACKGROUND_BLUE_TINT = 16
# 封闭白块清理：只清理“非常纯的白”，且面积不超过整图的该比例
HOLE_TOL = 8
HOLE_MAX_RATIO = 0.012
# 边缘羽化半径（源图像素）
ALPHA_FEATHER = 0.8
# 描边颜色与宽度（宽度为内容长边的比例）
OUTLINE_COLOR = (152, 160, 174)
OUTLINE_ALPHA = 210
OUTLINE_RATIO = 0.005
# 各平台内容占比（内容长边 / 画布长边）
LEGACY_RATIO = 0.86
ADAPTIVE_RATIO = 0.60
MASKABLE_RATIO = 0.72
FAVICON_RATIO = 0.92
INAPP_RATIO = 0.90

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


def border_background(rgb: np.ndarray, tol: int) -> np.ndarray:
    """从四边泛洪，返回与边缘连通的中性白背景掩码。"""
    h, w, _ = rgb.shape
    rgb16 = rgb.astype(np.int16)
    bright_enough = (255 - rgb16.min(axis=2)) <= tol
    neutral = (rgb16[..., 2] - rgb16[..., 0]) <= BACKGROUND_BLUE_TINT
    near_white = bright_enough & neutral
    visited = np.zeros((h, w), dtype=bool)
    queue = deque()

    def seed(y: int, x: int) -> None:
        if near_white[y, x] and not visited[y, x]:
            visited[y, x] = True
            queue.append((y, x))

    for x in range(w):
        seed(0, x)
        seed(h - 1, x)
    for y in range(h):
        seed(y, 0)
        seed(y, w - 1)

    while queue:
        y, x = queue.popleft()
        if y > 0:
            seed(y - 1, x)
        if y + 1 < h:
            seed(y + 1, x)
        if x > 0:
            seed(y, x - 1)
        if x + 1 < w:
            seed(y, x + 1)
    return visited


def enclosed_white_holes(rgb: np.ndarray, background: np.ndarray) -> np.ndarray:
    """找出被图案包住的纯白小块（不连通到边缘）。"""
    h, w, _ = rgb.shape
    near_white = (255 - rgb.min(axis=2)) <= HOLE_TOL
    low_saturation = (rgb.max(axis=2) - rgb.min(axis=2)) <= 6
    candidates = near_white & low_saturation & ~background

    holes = np.zeros((h, w), dtype=bool)
    limit = int(h * w * HOLE_MAX_RATIO)
    visited = np.zeros((h, w), dtype=bool)
    ys, xs = np.nonzero(candidates)
    for y0, x0 in zip(ys, xs):
        if visited[y0, x0]:
            continue
        component = []
        queue = deque([(y0, x0)])
        visited[y0, x0] = True
        too_big = False
        while queue:
            y, x = queue.popleft()
            component.append((y, x))
            if len(component) > limit:
                too_big = True
                break
            for ny, nx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
                if 0 <= ny < h and 0 <= nx < w and candidates[ny, nx] and not visited[ny, nx]:
                    visited[ny, nx] = True
                    queue.append((ny, nx))
        if not too_big:
            for y, x in component:
                holes[y, x] = True
    return holes


def decontaminate_white(rgb: np.ndarray, alpha: np.ndarray) -> np.ndarray:
    """半透明边缘从白色反混合，去掉白边。"""
    a = (alpha.astype(np.float32) / 255.0)[..., None]
    safe = np.maximum(a, 1e-3)
    rgb_f = rgb.astype(np.float32)
    straight = np.clip((rgb_f - (1.0 - a) * 255.0) / safe, 0.0, 255.0)
    out = np.where(a > 0.02, straight, 0.0)
    return np.clip(out, 0, 255).astype(np.uint8)


def add_outline(image: Image.Image) -> Image.Image:
    alpha = image.getchannel("A")
    silhouette = alpha.point(lambda v: 255 if v > 160 else 0)
    # 中值滤波去掉 JPEG 噪点与细小毛刺，否则描边会出现长条锯齿
    silhouette = silhouette.filter(ImageFilter.MedianFilter(5))
    width = max(2, int(round(max(image.size) * OUTLINE_RATIO)))
    grown = silhouette.filter(ImageFilter.MaxFilter(width * 2 + 1))
    grown = grown.filter(ImageFilter.GaussianBlur(max(0.8, width * 0.3)))
    grown = grown.point(lambda v: int(v * OUTLINE_ALPHA / 255))
    outline = Image.new("RGBA", image.size, OUTLINE_COLOR + (0,))
    outline.putalpha(grown)
    return Image.alpha_composite(outline, image)


def resize_rgba(image: Image.Image, size: tuple[int, int]) -> Image.Image:
    # 用预乘 alpha 缩放，避免透明边缘出现黑边
    return image.convert("RGBa").resize(size, Image.LANCZOS).convert("RGBA")


def render(content: Image.Image, canvas: int, ratio: float) -> Image.Image:
    cw, ch = content.size
    scale = (canvas * ratio) / max(cw, ch)
    nw, nh = max(1, round(cw * scale)), max(1, round(ch * scale))
    scaled = resize_rgba(content, (nw, nh))
    out = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    out.alpha_composite(scaled, ((canvas - nw) // 2, (canvas - nh) // 2))
    return out


def render_on_white(content: Image.Image, canvas: int, ratio: float) -> Image.Image:
    """桌面图标使用原图的白底，不透明。"""
    layered = render(content, canvas, ratio)
    out = Image.new("RGB", layered.size, (255, 255, 255))
    out.paste(layered, (0, 0), layered)
    return out


def build_content(source: Path) -> Image.Image:
    image = Image.open(source)
    if image.mode == "RGBA":
        plate = Image.new("RGBA", image.size, (255, 255, 255, 255))
        image = Image.alpha_composite(plate, image)
    rgb = np.asarray(image.convert("RGB"))

    background = border_background(rgb, BACKGROUND_TOL)
    holes = enclosed_white_holes(rgb, background)

    # 靠近背景的边缘按亮度软化，清掉水彩纸的白色晕边（不影响内部高光）
    minc = rgb.min(axis=2).astype(np.float32)
    band_radius = max(3, round(max(rgb.shape[:2]) * 0.01))
    grown = Image.fromarray(np.where(background, 255, 0).astype(np.uint8))
    grown = grown.filter(ImageFilter.MaxFilter(band_radius * 2 + 1))
    band = (np.asarray(grown) > 0) & ~background
    soft = np.clip((248.0 - minc) / 13.0, 0.0, 1.0)

    alpha = np.where(background, 0, 255).astype(np.uint8)
    alpha[band] = (soft[band] * 255).astype(np.uint8)
    alpha_img = Image.fromarray(alpha).filter(ImageFilter.GaussianBlur(ALPHA_FEATHER))
    alpha_arr = np.array(alpha_img)
    alpha_arr[holes] = 0

    rgba = np.dstack([decontaminate_white(rgb, alpha_arr), alpha_arr])
    content = Image.fromarray(rgba, "RGBA")

    bbox = content.getchannel("A").point(lambda v: 255 if v > 8 else 0).getbbox()
    if bbox:
        content = content.crop(bbox)
    return content


def save(image: Image.Image, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    image.save(path, "PNG", optimize=True)
    print(f"  {path.relative_to(ROOT)}  {image.width}x{image.height}")


def write_adaptive_xml() -> None:
    xml = """<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@android:color/white" />
    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
</adaptive-icon>
"""
    path = ROOT / "android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(xml, encoding="utf-8")
    print(f"  {path.relative_to(ROOT)}")


def main() -> None:
    source = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_SOURCE
    if not source.is_file():
        raise SystemExit(
            f"找不到源图: {source}\n把图片放到该路径，或传入图片路径：python3 tool/image_tools/generate_app_icons.py <图片>"
        )

    plain = build_content(source)
    outlined = add_outline(plain)
    print(f"源图 {source.name} -> 内容区域 {plain.width}x{plain.height}")

    save(render(outlined, 1024, LEGACY_RATIO), MASTER_PREVIEW)

    res = ROOT / "android/app/src/main/res"
    for directory, size in LEGACY_SIZES.items():
        save(render_on_white(plain, size, LEGACY_RATIO), res / directory / "ic_launcher.png")
    for directory, size in ADAPTIVE_SIZES.items():
        save(render(plain, size, ADAPTIVE_RATIO), res / directory / "ic_launcher_foreground.png")
    write_adaptive_xml()

    save(render(outlined, 192, LEGACY_RATIO), ROOT / "web/icons/Icon-192.png")
    save(render(outlined, 512, LEGACY_RATIO), ROOT / "web/icons/Icon-512.png")
    save(render(outlined, 192, MASKABLE_RATIO), ROOT / "web/icons/Icon-maskable-192.png")
    save(render(outlined, 512, MASKABLE_RATIO), ROOT / "web/icons/Icon-maskable-512.png")
    save(render(outlined, 32, FAVICON_RATIO), ROOT / "web/favicon.png")

    save(render(outlined, 256, INAPP_RATIO), ROOT / "assets/app_icon.png")


if __name__ == "__main__":
    main()
