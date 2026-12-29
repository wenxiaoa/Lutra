#!/usr/bin/env python3
"""
Generates proper Apple TV Assets.xcassets (App Icon & Top Shelf Image.brandassets)
from Resources/LutraMasterIcon.png with:
- True 3D parallax layering (opaque gradient Back layer + transparent RGBA logo Front layer)
- Strict aspect-ratio preservation (NEVER stretches the 1:1 source icon)
- @1x and @2x tvOS App Icon assets (400x240, 800x480, 1280x768)
- Unstretched dark-cinema Top Shelf banners (1920x720, 2320x720)
"""
import json
import math
import os
import sys
from PIL import Image, ImageDraw


def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2)


def extract_logo_rgba(src_path):
    """Extract the slate-navy play-triangle mark from LutraMasterIcon.png onto a clean RGBA canvas."""
    src = Image.open(src_path).convert("RGBA")
    w, h = src.size
    pixels = src.load()
    # Sample corner background color (light cool gray ~223, 226, 232)
    bg_r, bg_g, bg_b, _ = pixels[4, 4]

    out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    out_px = out.load()

    # Compute smooth anti-aliased alpha from color distance to background
    # Background is ~RGB(223,226,232), foreground mark is ~RGB(62,72,92)
    # Distance between bg and fg is ~255 in Euclidean RGB
    low_thresh = 16.0
    high_thresh = 150.0
    fg_r, fg_g, fg_b = 58, 69, 92

    for y in range(h):
        for x in range(w):
            r, g, b, a = pixels[x, y]
            dist = math.sqrt((r - bg_r) ** 2 + (g - bg_g) ** 2 + (b - bg_b) ** 2)
            if dist <= low_thresh:
                continue
            elif dist >= high_thresh:
                out_px[x, y] = (r, g, b, a)
            else:
                t = (dist - low_thresh) / (high_thresh - low_thresh)
                alpha = max(0, min(255, int(round(t * 255))))
                out_px[x, y] = (fg_r, fg_g, fg_b, alpha)

    bbox = out.getbbox()
    if bbox:
        out = out.crop(bbox)
    return out


def make_radial_gradient_bg(width, height, center_rgb, edge_rgb):
    """Create a smooth opaque radial gradient background (required opaque for Apple TV Back layer)."""
    # Render at 1/2 resolution and upscale smoothly with BICUBIC for speed & zero banding
    sw, sh = max(1, width // 2), max(1, height // 2)
    img = Image.new("RGB", (sw, sh), edge_rgb)
    px = img.load()
    cx, cy = sw * 0.5, sh * 0.45
    max_r = math.hypot(sw * 0.62, sh * 0.68)
    cr, cg, cb = center_rgb
    er, eg, eb = edge_rgb

    for y in range(sh):
        dy = y - cy
        for x in range(sw):
            t = min(1.0, math.hypot(x - cx, dy) / max_r)
            t = t * t * (3.0 - 2.0 * t)  # smoothstep
            px[x, y] = (
                int(round(cr + (er - cr) * t)),
                int(round(cg + (eg - cg) * t)),
                int(round(cb + (eb - cb) * t)),
            )
    return img.resize((width, height), Image.Resampling.BICUBIC)


def render_front_layer(logo_rgba, width, height, height_fraction=0.58):
    """Place proportionally scaled transparent logo centered on an RGBA canvas."""
    canvas = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    target_h = max(1, int(round(height * height_fraction)))
    scale = target_h / logo_rgba.height
    nw = max(1, int(round(logo_rgba.width * scale)))
    nh = target_h
    resized = logo_rgba.resize((nw, nh), Image.Resampling.LANCZOS)
    # Optical centering: play triangles look centered when nudged ~2% right
    ox = (width - nw) // 2 + max(1, int(round(width * 0.015)))
    oy = (height - nh) // 2
    canvas.paste(resized, (ox, oy), resized)
    return canvas


def render_top_shelf(logo_rgba, width, height):
    """Create a sleek dark-cinema Top Shelf banner with proportionally centered frosted-light logo."""
    bg = make_radial_gradient_bg(width, height, center_rgb=(28, 34, 48), edge_rgb=(10, 12, 18))
    # Tint logo to crisp silver-white for dark cinema banner
    tint = Image.new("RGBA", logo_rgba.size, (235, 240, 248, 255))
    _, _, _, alpha = logo_rgba.split()
    tint.putalpha(alpha)

    target_h = int(round(height * 0.46))
    scale = target_h / tint.height
    nw = max(1, int(round(tint.width * scale)))
    nh = target_h
    resized = tint.resize((nw, nh), Image.Resampling.LANCZOS)
    ox = (width - nw) // 2 + int(round(width * 0.008))
    oy = (height - nh) // 2
    bg.paste(resized, (ox, oy), resized)
    return bg


def write_layer_imageset(layer_dir, base_name, images_by_scale):
    """images_by_scale: list of (scale_str, filename, PIL.Image)"""
    imgset = os.path.join(layer_dir, "Content.imageset")
    os.makedirs(imgset, exist_ok=True)
    entries = []
    for scale_str, filename, img in images_by_scale:
        img.save(os.path.join(imgset, filename), "PNG")
        entries.append({"filename": filename, "idiom": "tv", "scale": scale_str})
    write_json(os.path.join(layer_dir, "Contents.json"), {"info": {"author": "xcode", "version": 1}})
    write_json(os.path.join(imgset, "Contents.json"), {
        "images": entries,
        "info": {"author": "xcode", "version": 1},
    })


def main():
    repo_root = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.getcwd()
    src_png = os.path.join(repo_root, "Resources", "LutraMasterIcon.png")
    if not os.path.isfile(src_png):
        raise FileNotFoundError(f"Missing master icon: {src_png}")

    assets_dir = os.path.join(repo_root, "tvOS", "Resources", "Assets.xcassets")
    brand_dir = os.path.join(assets_dir, "App Icon & Top Shelf Image.brandassets")

    logo_rgba = extract_logo_rgba(src_png)

    write_json(os.path.join(assets_dir, "Contents.json"), {"info": {"author": "xcode", "version": 1}})
    write_json(os.path.join(brand_dir, "Contents.json"), {
        "assets": [
            {
                "filename": "App Icon.imagestack",
                "idiom": "tv",
                "role": "primary-app-icon",
                "size": "400x240",
            },
            {
                "filename": "App Icon - App Store.imagestack",
                "idiom": "tv",
                "role": "primary-app-icon",
                "size": "1280x768",
            },
            {
                "filename": "Top Shelf Image.imageset",
                "idiom": "tv",
                "role": "top-shelf-image",
                "size": "1920x720",
            },
            {
                "filename": "Top Shelf Image Wide.imageset",
                "idiom": "tv",
                "role": "top-shelf-image-wide",
                "size": "2320x720",
            },
        ],
        "info": {"author": "xcode", "version": 1},
    })

    # Primary App Icon (400x240 @1x + 800x480 @2x for 4K Apple TV)
    app_stack = os.path.join(brand_dir, "App Icon.imagestack")
    write_json(os.path.join(app_stack, "Contents.json"), {
        "info": {"author": "xcode", "version": 1},
        "layers": [
            {"filename": "Front.imagestacklayer"},
            {"filename": "Back.imagestacklayer"},
        ],
    })
    write_layer_imageset(
        os.path.join(app_stack, "Front.imagestacklayer"),
        "front",
        [
            ("1x", "front.png", render_front_layer(logo_rgba, 400, 240, 0.56)),
            ("2x", "front@2x.png", render_front_layer(logo_rgba, 800, 480, 0.56)),
        ],
    )
    write_layer_imageset(
        os.path.join(app_stack, "Back.imagestacklayer"),
        "back",
        [
            ("1x", "back.png", make_radial_gradient_bg(400, 240, (234, 237, 242), (206, 212, 222))),
            ("2x", "back@2x.png", make_radial_gradient_bg(800, 480, (234, 237, 242), (206, 212, 222))),
        ],
    )

    # App Store App Icon (1280x768 @1x)
    store_stack = os.path.join(brand_dir, "App Icon - App Store.imagestack")
    write_json(os.path.join(store_stack, "Contents.json"), {
        "info": {"author": "xcode", "version": 1},
        "layers": [
            {"filename": "Front.imagestacklayer"},
            {"filename": "Back.imagestacklayer"},
        ],
    })
    write_layer_imageset(
        os.path.join(store_stack, "Front.imagestacklayer"),
        "front",
        [("1x", "front.png", render_front_layer(logo_rgba, 1280, 768, 0.56))],
    )
    write_layer_imageset(
        os.path.join(store_stack, "Back.imagestacklayer"),
        "back",
        [("1x", "back.png", make_radial_gradient_bg(1280, 768, (234, 237, 242), (206, 212, 222)))],
    )

    # Top Shelf Images (Standard 1920x720 + Wide 2320x720)
    for shelf_name, (w, h) in [
        ("Top Shelf Image.imageset", (1920, 720)),
        ("Top Shelf Image Wide.imageset", (2320, 720)),
    ]:
        shelf_dir = os.path.join(brand_dir, shelf_name)
        os.makedirs(shelf_dir, exist_ok=True)
        render_top_shelf(logo_rgba, w, h).save(os.path.join(shelf_dir, "shelf.png"), "PNG")
        write_json(os.path.join(shelf_dir, "Contents.json"), {
            "images": [{"filename": "shelf.png", "idiom": "tv", "scale": "1x"}],
            "info": {"author": "xcode", "version": 1},
        })

    print(f"Generated crisp parallax tvOS brandassets at {brand_dir}")


if __name__ == "__main__":
    main()
