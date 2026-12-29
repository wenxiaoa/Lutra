import AppKit
import CoreGraphics
import SwiftUI

// Generates Lutra's native macOS 26 continuous-squircle .iconset (16x16 up to 1024x1024)
// with true alpha-transparent outer corners, native macOS Dock soft shadow, and crisp edge definition.
let args = CommandLine.arguments
guard args.count > 1 else {
    fputs("Usage: GenerateIcon <output.iconset> [masterArtworkPath]\n", stderr)
    exit(1)
}

let iconsetPath = args[1]
let masterPath = args.count > 2 ? args[2] : "Resources/LutraMasterIcon.png"

guard let masterNSImage = NSImage(contentsOfFile: masterPath),
      let masterCG = masterNSImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Error: Could not load master icon artwork at \(masterPath)\n", stderr)
    exit(1)
}

try FileManager.default.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        NSGraphicsContext.restoreGraphicsState()
        return nil
    }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS standard squircle footprint (~80.5% body, 9.75% transparent padding for Dock shadow)
    let pad = s * 0.0975
    let dstRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = dstRect.width * 0.228
    let squircle = RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: dstRect).cgPath

    // Native macOS Dock soft drop shadow with matching cool-alabaster backing (zero dark fringe)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.036,
        color: CGColor(red: 0.06, green: 0.08, blue: 0.14, alpha: 0.26)
    )
    ctx.setFillColor(CGColor(red: 223.0 / 255.0, green: 225.0 / 255.0, blue: 230.0 / 255.0, alpha: 1.0))
    ctx.addPath(squircle)
    ctx.fillPath()
    ctx.restoreGState()

    // Draw Lutra master emblem inside continuous squircle clip
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    ctx.draw(masterCG, in: dstRect)
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    guard let png = renderIcon(pixelSize: px) else {
        fputs("Failed rendering \(filename)\n", stderr)
        exit(1)
    }
    let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(filename)
    try png.write(to: outURL)
}

print("Generated Lutra iconset at \(iconsetPath)")
