import AppKit

// Run with swift Scripts/icon.swift path/to/AI-Desk.iconset
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    throw NSError(domain: "AI Desk", code: 1,
                  userInfo: [NSLocalizedDescriptionKey: "请指定一个 .iconset 输出目录"])
}
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ opacity: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat(hex >> $0 & 255) / 255 } + [opacity]
    return CGColor(colorSpace: rgb, components: components)!
}

func icon(_ pixels: Int) throws -> Data {
    guard let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                 bytesPerRow: pixels * 4, space: rgb,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let scale = CGFloat(pixels) / 1024
    canvas.scaleBy(x: scale, y: scale)
    canvas.translateBy(x: 0, y: 1024)
    canvas.scaleBy(x: 1, y: -1)

    func shade(_ path: CGPath, from: CGColor, to: CGColor, shadow: CGFloat, tint: CGColor) {
        canvas.saveGState()
        canvas.setShadow(offset: CGSize(width: 0, height: -shadow * scale),
                         blur: shadow * 2 * scale, color: tint)
        canvas.addPath(path)
        canvas.setFillColor(from)
        canvas.fillPath()
        canvas.restoreGState()
        canvas.saveGState()
        canvas.addPath(path)
        canvas.clip()
        let bounds = path.boundingBoxOfPath
        let gradient = CGGradient(colorsSpace: rgb, colors: [from, to] as CFArray, locations: [0, 1])!
        canvas.drawLinearGradient(gradient, start: CGPoint(x: bounds.minX, y: bounds.minY),
                                  end: CGPoint(x: bounds.maxX, y: bounds.maxY), options: [])
        canvas.restoreGState()
    }
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 188, cornerHeight: 188, transform: nil)
    shade(tile, from: color(0xffffff), to: color(0xe9f0f8), shadow: 16, tint: color(0x10294d, 0.24))
    canvas.addPath(tile)
    canvas.setLineWidth(3)
    canvas.setStrokeColor(color(0xffffff, 0.90))
    canvas.strokePath()

    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 221, y: 277))
    arrow.addQuadCurve(to: CGPoint(x: 277, y: 221), control: CGPoint(x: 193, y: 193))
    arrow.addLine(to: CGPoint(x: 606, y: 324))
    arrow.addQuadCurve(to: CGPoint(x: 609, y: 384), control: CGPoint(x: 672, y: 352))
    arrow.addLine(to: CGPoint(x: 465, y: 439))
    arrow.addQuadCurve(to: CGPoint(x: 439, y: 465), control: CGPoint(x: 446, y: 446))
    arrow.addLine(to: CGPoint(x: 384, y: 609))
    arrow.addQuadCurve(to: CGPoint(x: 324, y: 606), control: CGPoint(x: 352, y: 672))
    arrow.closeSubpath()
    if pixels <= 32 {
        canvas.translateBy(x: -51.2, y: -51.2)
        canvas.scaleBy(x: 1.1, y: 1.1)
    }
    shade(arrow, from: color(0x20bd95), to: color(0x087c64), shadow: 9, tint: color(0x07644c, 0.20))
    var opposite = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 1024, ty: 1024)
    shade(arrow.copy(using: &opposite)!, from: color(0x508cfe), to: color(0x154cd9),
          shadow: 9, tint: color(0x224ac6, 0.22))

    guard let cg = canvas.makeImage(),
          let bytes = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return bytes
}

for base in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let suffix = factor == 2 ? "@2x" : ""
        let name = "icon_\(base)x\(base)\(suffix).png"
        try icon(base * factor).write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
