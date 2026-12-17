// Draws the app icon: Resources/AppIcon.icns and the asset catalog the Xcode build uses.
// Usage, from dewpoint/: swift Scripts/make-icon.swift [path for the 1024 px master]
// The icon is a dew drop on a dark dawn plate, with a line of first light behind it.
import AppKit

func colour(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func gradient(_ top: UInt32, _ bottom: UInt32) -> CGGradient {
    CGGradient(colorsSpace: nil, colors: [colour(top), colour(bottom)] as CFArray, locations: [0, 1])!
}

/// A drop: round at the bottom, pointed at the top. The round part's centre is (x, y), radius r.
func drop(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let tip = CGPoint(x: x, y: y + r * 2.15)
    path.move(to: tip)
    path.addCurve(to: CGPoint(x: x + r, y: y), control1: CGPoint(x: x + r * 0.35, y: y + r * 1.45),
                  control2: CGPoint(x: x + r, y: y + r * 0.7))
    path.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: 0, endAngle: .pi, clockwise: true)
    path.addCurve(to: tip, control1: CGPoint(x: x - r, y: y + r * 0.7), control2: CGPoint(x: x - r * 0.35, y: y + r * 1.45))
    path.closeSubpath()
    return path
}

/// Draws the icon on a 1024-point canvas (y up), scaled to `pixels` square.
func iconPNG(pixels: Int) -> Data {
    let scale = CGFloat(pixels) / 1024
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: scale, y: scale)

    // The plate: dark blue, lighter at the top, like the sky before dawn.
    let plate = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                       cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: colour(0x000000, 0.35))
    ctx.addPath(plate)
    ctx.setFillColor(colour(0x0D1726))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    ctx.drawLinearGradient(gradient(0x1C2E4A, 0x0D1726), start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100),
                           options: [])
    ctx.restoreGState()

    // The first light: a thin line of warm horizon behind the drop.
    ctx.setFillColor(colour(0xF5B971, 0.9))
    ctx.fill(CGRect(x: 180, y: 318, width: 664, height: 10))

    // The drop, in a layer of its own so its shadow falls once.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 24 * scale, color: colour(0x000000, 0.35))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.addPath(drop(512, 400, 170))
    ctx.clip()
    ctx.drawLinearGradient(gradient(0xB8F1FF, 0x2F8FD8), start: CGPoint(x: 512, y: 770), end: CGPoint(x: 512, y: 230),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // A glint on the drop.
    ctx.setFillColor(colour(0xFFFFFF, 0.55))
    ctx.fillEllipse(in: CGRect(x: 512 - 170 * 0.55, y: 400 + 170 * 0.05, width: 170 * 0.28, height: 170 * 0.5))

    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    try iconPNG(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try iconPNG(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
if CommandLine.arguments.count > 1 {
    try iconPNG(pixels: 1024).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    print("Wrote \(CommandLine.arguments[1])")
}
// The same images as an asset catalog, for the Xcode build and the App Store.
let appiconset = URL(fileURLWithPath: "Resources/Assets.xcassets/AppIcon.appiconset")
try fm.createDirectory(at: appiconset, withIntermediateDirectories: true)
var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = "icon_\(points)x\(points)\(factor == 2 ? "@2x" : "").png"
        try iconPNG(pixels: points * factor).write(to: appiconset.appendingPathComponent(name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(factor)x", "size": "\(points)x\(points)"])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: appiconset.appendingPathComponent("Contents.json"))
try #"{"info":{"author":"xcode","version":1}}"#.write(
    to: appiconset.deletingLastPathComponent().appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote Resources/AppIcon.icns and Resources/Assets.xcassets")
