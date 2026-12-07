#!/usr/bin/env swift
// Draws the app icon into Heatwave/Assets.xcassets/AppIcon.appiconset: a white
// rounded tile with the Heatwave glyph in the critical red (#D92D20), as the tile in
// design/Notifications.dc.html (glyph 22 of 36 px, stroke 2.4 of viewBox 24, corner
// radius 9 of 36). The tile follows Apple's macOS icon grid: 824 of 1024 px.
// The glyph's waves are HeatwaveGlyph's: M4 y c2.5-2.5 5 2.5 8 0 s5.5 2.5 8 0.
//
//   swift scripts/app-icon.swift

import AppKit

let directory = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
    .appending(path: "../Heatwave/Assets.xcassets/AppIcon.appiconset").standardizedFileURL

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    // Flipped coordinates in a 1024 canvas, as the SVG.
    let transform = NSAffineTransform()
    transform.translateX(by: 0, yBy: CGFloat(pixels))
    transform.scaleX(by: CGFloat(pixels) / 1024, yBy: -CGFloat(pixels) / 1024)
    transform.concat()

    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let radius = 824 * 9 / 36.0
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = 20
    shadow.shadowOffset = NSSize(width: 0, height: -8)
    shadow.set()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius).fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    // The glyph: 22 of 36 of the tile, centered; its viewBox is 24.
    let glyph = 824 * 22 / 36.0
    let scale = glyph / 24
    let origin = 512 - glyph / 2
    func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: origin + x * scale, y: origin + y * scale) }
    let path = NSBezierPath()
    for y: CGFloat in [7, 12, 17] {
        path.move(to: point(4, y))
        path.curve(to: point(12, y), controlPoint1: point(6.5, y - 2.5), controlPoint2: point(9, y + 2.5))
        path.curve(to: point(20, y), controlPoint1: point(15, y - 2.5), controlPoint2: point(17.5, y + 2.5))
    }
    path.lineWidth = 2.4 * scale
    path.lineCapStyle = .round
    NSColor(srgbRed: 0xD9 / 255.0, green: 0x2D / 255.0, blue: 0x20 / 255.0, alpha: 1).setStroke()
    path.stroke()

    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [String] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try png(pixels: points * scale).write(to: directory.appending(path: name))
        images.append(#"    { "idiom" : "mac", "scale" : "\#(scale)x", "size" : "\#(points)x\#(points)", "filename" : "\#(name)" }"#)
    }
}
let contents = """
{
  "images" : [
\(images.joined(separator: ",\n"))
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}

"""
try contents.write(to: directory.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
print(directory.path)
