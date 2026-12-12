import Foundation
import CoreGraphics
import CoreText
import ImageIO

// Native vector drawing only. The font is rendered, not redistributed.
// Use a fresh output directory; existing artwork is never overwritten.
guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: generate-app-icon OUTPUT_DIRECTORY")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fm = FileManager.default
try fm.createDirectory(at: output, withIntermediateDirectories: true)
for name in ["AppIcon.png", "AppIcon.icns"] {
    guard !fm.fileExists(atPath: output.appendingPathComponent(name).path) else {
        fatalError("Icon already exists; use a fresh output directory for regeneration")
    }
}
let temporary = fm.temporaryDirectory.appendingPathComponent("DictationIcon-" + UUID().uuidString)
let iconset = temporary.appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: temporary) }

let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 680, nil)
guard CTFontCopyPostScriptName(font) as String == "HelveticaNeue-Medium" else {
    fatalError("Required system font unavailable")
}
var character: UniChar = 0x53
var glyph: CGGlyph = 0
guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1),
      let letter = CTFontCreatePathForGlyph(font, glyph, nil),
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
    fatalError("Cannot create icon artwork")
}
let bounds = letter.boundingBoxOfPath

func render(_ size: Int, to destination: URL) throws {
    guard let context = CGContext(data: nil, width: size, height: size,
        bitsPerComponent: 8, bytesPerRow: size * 4, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Cannot create bitmap")
    }
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    // Transparent exterior provides the usual macOS icon inset. No shadow or gradient.
    context.setFillColor(red: 32 / 255, green: 33 / 255, blue: 36 / 255, alpha: 1)
    context.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
        cornerWidth: 184, cornerHeight: 184, transform: nil))
    context.fillPath()
    context.translateBy(x: 512 - bounds.midX, y: 512 - bounds.midY)
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.addPath(letter)
    context.fillPath()
    guard let image = context.makeImage(),
          let writer = CGImageDestinationCreateWithURL(destination as CFURL, "public.png" as CFString, 1, nil) else {
        fatalError("Cannot encode PNG")
    }
    CGImageDestinationAddImage(writer, image, nil)
    guard CGImageDestinationFinalize(writer) else { fatalError("PNG write failed") }
}

try render(1024, to: output.appendingPathComponent("AppIcon.png"))
for pointSize in [16, 32, 128, 256, 512] {
    try render(pointSize, to: iconset.appendingPathComponent("icon_\(pointSize)x\(pointSize).png"))
    try render(pointSize * 2, to: iconset.appendingPathComponent("icon_\(pointSize)x\(pointSize)@2x.png"))
}
let converter = Process()
converter.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
converter.arguments = ["-c", "icns", "-o", output.appendingPathComponent("AppIcon.icns").path, iconset.path]
try converter.run()
converter.waitUntilExit()
guard converter.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Created 1024px AppIcon.png and multi-resolution AppIcon.icns in \(output.path)")
