import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 255) / 255,
        green: CGFloat((hex >> 8) & 255) / 255,
        blue: CGFloat(hex & 255) / 255,
        alpha: alpha
    )
}

func tilePath() -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 333, y: 928))
    path.addLine(to: CGPoint(x: 691, y: 928))
    path.addCurve(to: CGPoint(x: 928, y: 691), control1: CGPoint(x: 863, y: 928),
                  control2: CGPoint(x: 928, y: 863))
    path.addLine(to: CGPoint(x: 928, y: 333))
    path.addCurve(to: CGPoint(x: 691, y: 96), control1: CGPoint(x: 928, y: 161),
                  control2: CGPoint(x: 863, y: 96))
    path.addLine(to: CGPoint(x: 333, y: 96))
    path.addCurve(to: CGPoint(x: 96, y: 333), control1: CGPoint(x: 161, y: 96),
                  control2: CGPoint(x: 96, y: 161))
    path.addLine(to: CGPoint(x: 96, y: 691))
    path.addCurve(to: CGPoint(x: 333, y: 928), control1: CGPoint(x: 96, y: 863),
                  control2: CGPoint(x: 161, y: 928))
    path.closeSubpath()
    return path
}

func rounded(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func shade(_ path: CGPath, in context: CGContext, colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil)!
    context.saveGState()
    context.addPath(path)
    context.clip()
    context.drawLinearGradient(
        gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()
}

func material(_ path: CGPath, in context: CGContext, fill: CGColor, shadow: CGColor, depth: CGFloat, blur: CGFloat) {
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -depth), blur: blur, color: shadow)
    context.addPath(path)
    context.setFillColor(fill)
    context.fillPath()
    context.restoreGState()
}

func draw(in context: CGContext) {
    let tile = tilePath()
    material(tile, in: context, fill: color(0xE6ECF8), shadow: color(0x1D2845, alpha: 0.22), depth: 18, blur: 31)
    shade(tile, in: context, colors: [color(0xFFFFFF), color(0xF2F5FD), color(0xCED8EB)],
          from: CGPoint(x: 304, y: 885), to: CGPoint(x: 690, y: 108))

    let screen = rounded(CGRect(x: 222, y: 313, width: 580, height: 398), radius: 105)
    material(screen, in: context, fill: color(0xD2DCFB), shadow: color(0x22336B, alpha: 0.32), depth: 21, blur: 33)
    shade(screen, in: context, colors: [color(0xFFFFFF), color(0xA8B8EE), color(0x8297D5)],
          from: CGPoint(x: 392, y: 705), to: CGPoint(x: 697, y: 317))

    let glass = rounded(CGRect(x: 235, y: 326, width: 554, height: 372), radius: 92)
    shade(glass, in: context, colors: [color(0x567CEB), color(0x2C4AA1), color(0x151F55)],
          from: CGPoint(x: 363, y: 686), to: CGPoint(x: 665, y: 338))
    context.saveGState()
    context.addPath(glass)
    context.clip()
    let reflection = CGGradient(
        colorsSpace: colorSpace,
        colors: [color(0xC6E2FF, alpha: 0.46), color(0xC6E2FF, alpha: 0)] as CFArray,
        locations: nil
    )!
    context.drawRadialGradient(
        reflection, startCenter: CGPoint(x: 339, y: 736), startRadius: 0,
        endCenter: CGPoint(x: 339, y: 736), endRadius: 383, options: [.drawsAfterEndLocation]
    )
    context.restoreGState()

    let triangle = CGMutablePath()
    triangle.move(to: CGPoint(x: 455, y: 610))
    triangle.addLine(to: CGPoint(x: 455, y: 414))
    triangle.addLine(to: CGPoint(x: 612, y: 512))
    triangle.closeSubpath()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -7), blur: 14, color: color(0x0F1B4E, alpha: 0.4))
    context.addPath(triangle)
    context.setFillColor(color(0xF2F7FF))
    context.setStrokeColor(color(0xF2F7FF))
    context.setLineWidth(30)
    context.setLineJoin(.round)
    context.drawPath(using: .fillStroke)
    context.restoreGState()
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let unit = CGFloat(pixels) / 1024
        context.scaleBy(x: unit, y: unit)
        draw(in: context)

        let suffix = scale == 1 ? "" : "@2x"
        let url = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
    }
}
