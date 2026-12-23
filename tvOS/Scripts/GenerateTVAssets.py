#!/usr/bin/env python3
"""
Generates Apple TV Assets.xcassets (App Icon & Top Shelf Image.brandassets)
from Resources/LutraMasterIcon.png using Pillow (or macOS sips fallback).
"""
import json
import os
import subprocess
import sys

def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2)

def resize_png(src, dst, width, height, bg_rgb=(12, 12, 18)):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    try:
        from PIL import Image
        img = Image.open(src).convert("RGBA")
        canvas = Image.new("RGB", (width, height), bg_rgb)
        scale = min(width / img.width, height / img.height) * 0.76
        nw, nh = max(1, int(img.width * scale)), max(1, int(img.height * scale))
        resized = img.resize((nw, nh), Image.Resampling.LANCZOS)
        ox, oy = (width - nw) // 2, (height - nh) // 2
        canvas.paste(resized, (ox, oy), resized)
        canvas.save(dst, "PNG")
        return
    except Exception:
        pass
    # Fallback to macOS sips
    subprocess.check_call(["sips", "-z", str(height), str(width), src, "--out", dst],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def make_imagestacklayer(layer_dir, filename, width, height, src_png, bg_rgb):
    imgset = os.path.join(layer_dir, "Content.imageset")
    os.makedirs(imgset, exist_ok=True)
    resize_png(src_png, os.path.join(imgset, filename), width, height, bg_rgb)
    write_json(os.path.join(layer_dir, "Contents.json"), {
        "info": {"author": "xcode", "version": 1}
    })
    write_json(os.path.join(imgset, "Contents.json"), {
        "images": [{"filename": filename, "idiom": "tv", "scale": "1x"}],
        "info": {"author": "xcode", "version": 1}
    })

def main():
    repo_root = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.getcwd()
    src_png = os.path.join(repo_root, "Resources", "LutraMasterIcon.png")
    assets_dir = os.path.join(repo_root, "tvOS", "Resources", "Assets.xcassets")
    brand_dir = os.path.join(assets_dir, "App Icon & Top Shelf Image.brandassets")

    write_json(os.path.join(assets_dir, "Contents.json"), {
        "info": {"author": "xcode", "version": 1}
    })
    write_json(os.path.join(brand_dir, "Contents.json"), {
        "assets": [
            {
                "filename": "App Icon.imagestack",
                "idiom": "tv",
                "role": "primary-app-icon",
                "size": "400x240"
            },
            {
                "filename": "App Icon - App Store.imagestack",
                "idiom": "tv",
                "role": "primary-app-icon",
                "size": "1280x768"
            },
            {
                "filename": "Top Shelf Image.imageset",
                "idiom": "tv",
                "role": "top-shelf-image",
                "size": "1920x720"
            },
            {
                "filename": "Top Shelf Image Wide.imageset",
                "idiom": "tv",
                "role": "top-shelf-image-wide",
                "size": "2320x720"
            }
        ],
        "info": {"author": "xcode", "version": 1}
    })

    for stack_name, (w, h) in [
        ("App Icon.imagestack", (400, 240)),
        ("App Icon - App Store.imagestack", (1280, 768)),
    ]:
        stack_dir = os.path.join(brand_dir, stack_name)
        write_json(os.path.join(stack_dir, "Contents.json"), {
            "info": {"author": "xcode", "version": 1},
            "layers": [
                {"filename": "Front.imagestacklayer"},
                {"filename": "Back.imagestacklayer"}
            ]
        })
        make_imagestacklayer(os.path.join(stack_dir, "Front.imagestacklayer"), "front.png", w, h, src_png, (223, 225, 230))
        make_imagestacklayer(os.path.join(stack_dir, "Back.imagestacklayer"), "back.png", w, h, src_png, (14, 15, 22))

    for shelf_name, (w, h) in [
        ("Top Shelf Image.imageset", (1920, 720)),
        ("Top Shelf Image Wide.imageset", (2320, 720)),
    ]:
        shelf_dir = os.path.join(brand_dir, shelf_name)
        os.makedirs(shelf_dir, exist_ok=True)
        resize_png(src_png, os.path.join(shelf_dir, "shelf.png"), w, h, (10, 11, 16))
        write_json(os.path.join(shelf_dir, "Contents.json"), {
            "images": [{"filename": "shelf.png", "idiom": "tv", "scale": "1x"}],
            "info": {"author": "xcode", "version": 1}
        })

    print(f"Generated tvOS brandassets at {brand_dir}")

if __name__ == "__main__":
    main()
