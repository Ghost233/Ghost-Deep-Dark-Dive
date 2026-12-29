import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let space = CGColorSpaceCreateDeviceRGB()
let colors = [
    CGColor(red: 0.02, green: 0.81, blue: 0.97, alpha: 1),
    CGColor(red: 0.09, green: 0.42, blue: 0.99, alpha: 1),
    CGColor(red: 0.25, green: 0.09, blue: 0.74, alpha: 1),
]
let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 0.55, 1])!

for side in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = "icon_\(side)x\(side)" + (factor == 2 ? "@2x" : "") + ".png"
        let size = side * factor
        let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let scale = CGFloat(size) / 1024
        ctx.scaleBy(x: scale, y: scale)
        ctx.addPath(
            CGPath(
                roundedRect: CGRect(x: 82, y: 82, width: 860, height: 860),
                cornerWidth: 200, cornerHeight: 200, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 100, y: 912), end: CGPoint(x: 912, y: 100), options: [])
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(82)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        for y: CGFloat in [730, 505] {
            ctx.addLines(between: [CGPoint(x: 290, y: y), CGPoint(x: 512, y: y - 205), CGPoint(x: 734, y: y)])
            ctx.strokePath()
        }
        let dest = CGImageDestinationCreateWithURL(
            directory.appendingPathComponent(name) as CFURL,
            UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
}
