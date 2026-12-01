import AppKit
import CoreGraphics

// Generates Lutra 1.0's native macOS 26 Solarium Liquid Glass Otter .iconset (16x16 up to 1024x1024)
// with true alpha-transparent outer corners, Dock drop shadow, and 45-degree specular glass rim.
let args = CommandLine.arguments
guard args.count > 1 else {
    fputs("Usage: GenerateIcon <output.iconset> [masterArtworkPath]\n", stderr)
    exit(1)
}

let iconsetPath = args[1]
let masterPath = args.count > 2 ? args[2] : "Resources/LutraMasterArtwork.jpg"

guard let masterNSImage = NSImage(contentsOfFile: masterPath),
      let masterCG = masterNSImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Error: Could not load master icon artwork at \(masterPath)\n", stderr)
    exit(1)
}

let srcW = CGFloat(masterCG.width)
let srcH = CGFloat(masterCG.height)
let cropInset: CGFloat = 0.04
let croppedArtwork = masterCG.cropping(
    to: CGRect(
        x: round(srcW * cropInset),
        y: round(srcH * cropInset),
        width: round(srcW * (1.0 - cropInset * 2.0)),
        height: round(srcH * (1.0 - cropInset * 2.0))
    )
) ?? masterCG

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
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS standard squircle inset (81% body, 9.5% transparent padding for shadow)
    let pad = s * 0.095
    let dstRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = dstRect.width * 0.225
    let squircle = CGPath(roundedRect: dstRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Native macOS Dock drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.022),
        blur: s * 0.045,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.55)
    )
    ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0))
    ctx.addPath(squircle)
    ctx.fillPath()
    ctx.restoreGState()

    // Draw Lutra Liquid Glass Otter emblem inside clipped squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    ctx.draw(croppedArtwork, in: dstRect)
    ctx.restoreGState()

    // Solarium 45-degree specular glass rim highlight
    let rimWidth = max(s * 0.0075, 1.0)
    let rimRect = dstRect.insetBy(dx: rimWidth * 0.5, dy: rimWidth * 0.5)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(rimPath)
    ctx.setLineWidth(rimWidth)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let cs = CGColorSpaceCreateDeviceRGB()
    if let rimGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.40),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.09),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.24)
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    ) {
        ctx.drawLinearGradient(
            rimGrad,
            start: CGPoint(x: dstRect.minX, y: dstRect.maxY),
            end: CGPoint(x: dstRect.maxX, y: dstRect.minY),
            options: []
        )
    }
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
