// Draws the app icon at every size macOS needs into an .iconset folder,
// ready for `iconutil -c icns`. Usage: make-icon <output.iconset>

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon <output.iconset>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Draws on a 1024×1024 canvas following Apple's macOS icon grid
/// (an 824-point rounded tile with a 100-point margin).
func draw(_ ctx: CGContext, pixels: CGFloat) {
    let scale = pixels / 1024
    ctx.scaleBy(x: scale, y: scale)

    // Tile with a soft drop shadow (shadow sizes are in device pixels).
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: color(0x000000, 0.28))
    ctx.addPath(tile)
    ctx.setFillColor(color(0x3A4BD0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: sRGB, colors: [color(0x6A7BFF), color(0x2F3BB0)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    // Page.
    let page = CGPath(roundedRect: CGRect(x: 262, y: 196, width: 500, height: 632),
                      cornerWidth: 44, cornerHeight: 44, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * scale), blur: 20 * scale, color: color(0x10164F, 0.35))
    ctx.addPath(page)
    ctx.setFillColor(color(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    // Markdown mark: "M" and a down arrow.
    let ink = color(0x252B4A)
    let m = CGMutablePath()
    m.addLines(between: [CGPoint(x: 348, y: 520), CGPoint(x: 348, y: 724), CGPoint(x: 438, y: 618),
                         CGPoint(x: 528, y: 724), CGPoint(x: 528, y: 520)])
    ctx.addPath(m)
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(48)
    ctx.setLineJoin(.miter)
    ctx.setMiterLimit(10)
    ctx.strokePath()

    ctx.setFillColor(ink)
    ctx.fill(CGRect(x: 618, y: 610, width: 48, height: 124))
    let head = CGMutablePath()
    head.addLines(between: [CGPoint(x: 578, y: 630), CGPoint(x: 706, y: 630), CGPoint(x: 642, y: 516)])
    head.closeSubpath()
    ctx.addPath(head)
    ctx.fillPath()

    // Lines of text.
    ctx.setFillColor(color(0xC5CAE0))
    for (y, width) in [(420.0, 380.0), (350.0, 380.0), (280.0, 250.0)] {
        ctx.addPath(CGPath(roundedRect: CGRect(x: 322, y: y, width: width, height: 30),
                           cornerWidth: 15, cornerHeight: 15, transform: nil))
        ctx.fillPath()
    }
}

let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for variant in variants {
    guard let ctx = CGContext(data: nil, width: variant.pixels, height: variant.pixels, bitsPerComponent: 8,
                              bytesPerRow: 0, space: sRGB,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fatalError("could not create bitmap context") }
    draw(ctx, pixels: CGFloat(variant.pixels))
    let url = output.appending(path: "\(variant.name).png")
    guard let image = ctx.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fatalError("could not write \(url.path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(url.path)") }
}
