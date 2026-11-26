#!/usr/bin/env swift
// Generates the DualDesk app icon (two overlapping rounded screens on a gradient) into
// mac/DualDesk/Assets.xcassets/AppIcon.appiconset with every size macOS needs.
// Pure CoreGraphics, no external assets. Deterministic: re-running gives the same PNGs.
//
//   swift scripts/make-icon.swift            # from the repo root
//   swift scripts/make-icon.swift <outdir>   # another appiconset folder

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let repoRoot = scriptDir.deletingLastPathComponent()
let outDir = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : repoRoot.appendingPathComponent("mac/DualDesk/Assets.xcassets/AppIcon.appiconset")

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [
        CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
        CGFloat(hex & 0xFF) / 255, alpha,
    ])!
}

/// Draws the icon on a 1024-unit canvas scaled to `pixels`.
func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(pixels) / 1024
    ctx.scaleBy(x: s, y: s)
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)

    // Background tile: Apple's macOS icon grid (824 x 824 on 1024, corner radius ~185).
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft drop shadow under the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.30))
    ctx.addPath(tilePath)
    ctx.setFillColor(color(0x2B5BD7))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill (top: light blue, bottom: deep indigo).
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space,
                              colors: [color(0x4FA8FF), color(0x3A5BEF), color(0x5B2FC9)] as CFArray,
                              locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()

    // One screen: bezel, display area, small stand.
    func screen(_ frame: CGRect, display: (UInt32, UInt32), standColor: UInt32) {
        let bezel = CGPath(roundedRect: frame, cornerWidth: 34, cornerHeight: 34, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: color(0x10104A, 0.45))
        ctx.addPath(bezel)
        ctx.setFillColor(color(0x1A1F33))
        ctx.fillPath()
        ctx.restoreGState()

        let inner = frame.insetBy(dx: 20, dy: 20)
        let innerPath = CGPath(roundedRect: inner, cornerWidth: 18, cornerHeight: 18, transform: nil)
        ctx.saveGState()
        ctx.addPath(innerPath)
        ctx.clip()
        let g = CGGradient(colorsSpace: space, colors: [color(display.0), color(display.1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: inner.minX, y: inner.maxY),
                               end: CGPoint(x: inner.maxX, y: inner.minY), options: [])
        ctx.restoreGState()

        // Stand: neck and foot under the bezel.
        let neck = CGRect(x: frame.midX - 26, y: frame.minY - 46, width: 52, height: 50)
        let foot = CGRect(x: frame.midX - 90, y: frame.minY - 62, width: 180, height: 22)
        ctx.setFillColor(color(standColor))
        ctx.fill(neck)
        ctx.addPath(CGPath(roundedRect: foot, cornerWidth: 11, cornerHeight: 11, transform: nil))
        ctx.fillPath()
    }

    // Back screen (upper left), then front screen (lower right) overlapping it.
    screen(CGRect(x: 178, y: 470, width: 440, height: 300), display: (0xE8F1FF, 0xB9CCFF), standColor: 0xD5DEFF)
    screen(CGRect(x: 386, y: 300, width: 460, height: 314), display: (0xFFFFFF, 0xCFE3FF), standColor: 0xEEF2FF)

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// (point size, scale) pairs required for a macOS AppIcon.
let variants: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var images: [[String: String]] = []
var cache: [Int: CGImage] = [:]
for (pt, scale) in variants {
    let px = pt * scale
    let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
    let image = cache[px] ?? render(pixels: px)
    cache[px] = image
    writePNG(image, to: outDir.appendingPathComponent(name))
    images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(pt)x\(pt)"])
    print("wrote \(name) (\(px)x\(px))")
}

let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: outDir.appendingPathComponent("Contents.json"))

let catalog = outDir.deletingLastPathComponent().appendingPathComponent("Contents.json")
let catalogJSON = try JSONSerialization.data(withJSONObject: ["info": ["author": "xcode", "version": 1]],
                                             options: [.prettyPrinted, .sortedKeys])
try catalogJSON.write(to: catalog)
print("done: \(outDir.path)")
