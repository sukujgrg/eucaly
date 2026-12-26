#!/usr/bin/env swift
// Generate a minimalist DMG background image using CoreGraphics.
// Supports .tiff (multi-resolution 1x + 2x Retina via tiffutil) and .png (1x).

import AppKit
import Foundation

let logicalWidth: CGFloat = 602
let logicalHeight: CGFloat = 320

func usage() -> Never {
    FileHandle.standardError.write(
        Data("Usage: generate-dmg-background.swift --output <path.{tiff|png}>\n".utf8)
    )
    exit(2)
}

var outputPath: String?
var index = 1
let args = CommandLine.arguments
while index < args.count {
    switch args[index] {
    case "--output", "-o":
        guard index + 1 < args.count else { usage() }
        outputPath = args[index + 1]
        index += 2
    case "--help", "-h":
        usage()
    default:
        usage()
    }
}
guard let output = outputPath else { usage() }

func drawBackground(scale: CGFloat) -> Data {
    let pixelWidth = Int(logicalWidth * scale)
    let pixelHeight = Int(logicalHeight * scale)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fputs("error: failed to allocate bitmap\n", stderr)
        exit(1)
    }
    rep.size = NSSize(width: logicalWidth, height: logicalHeight)

    guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
        fputs("error: failed to create graphics context\n", stderr)
        exit(1)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let cg = context.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    // 1. Soft light outer surface.
    cg.setFillColor(red: 0.965, green: 0.968, blue: 0.975, alpha: 1.0)
    cg.fill(CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight))

    // 2. Subtle dot matrix texture on the outer margin.
    cg.setFillColor(red: 0.85, green: 0.86, blue: 0.89, alpha: 0.65)
    let spacing: CGFloat = 8
    let dotSize: CGFloat = 2.0
    var y: CGFloat = 4
    while y < logicalHeight {
        var x: CGFloat = 4
        while x < logicalWidth {
            cg.fill(CGRect(x: x, y: y, width: dotSize, height: dotSize))
            x += spacing
        }
        y += spacing
    }

    // 3. Crisp white rounded card with a soft drop shadow.
    let cardInset: CGFloat = 22
    let cardRect = CGRect(
        x: cardInset,
        y: cardInset,
        width: logicalWidth - cardInset * 2,
        height: logicalHeight - cardInset * 2
    )
    let cardPath = CGPath(
        roundedRect: cardRect,
        cornerWidth: 12,
        cornerHeight: 12,
        transform: nil
    )

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -2),
        blur: 12,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.08)
    )
    cg.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    cg.addPath(cardPath)
    cg.fillPath()
    cg.restoreGState()

    // Subtle hairline border around the card.
    cg.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.06)
    cg.setLineWidth(1.0)
    cg.addPath(cardPath)
    cg.strokePath()

    // 4. Minimalist centered right-pointing arrow (aligned with icons at y ≈ 155 from top).
    // CoreGraphics origin is bottom-left: y = 320 - 155 = 165.
    let centerX: CGFloat = 290
    let centerY: CGFloat = logicalHeight - 155
    let shaftHalf: CGFloat = 20
    let headSize: CGFloat = 14

    cg.setStrokeColor(red: 0.42, green: 0.43, blue: 0.46, alpha: 1.0)
    cg.setLineWidth(2.6)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)

    cg.beginPath()
    cg.move(to: CGPoint(x: centerX - shaftHalf, y: centerY))
    cg.addLine(to: CGPoint(x: centerX + shaftHalf, y: centerY))
    cg.move(to: CGPoint(x: centerX + shaftHalf - headSize, y: centerY + headSize))
    cg.addLine(to: CGPoint(x: centerX + shaftHalf, y: centerY))
    cg.addLine(to: CGPoint(x: centerX + shaftHalf - headSize, y: centerY - headSize))
    cg.strokePath()

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fputs("error: failed to encode PNG\n", stderr)
        exit(1)
    }
    return png
}

let outputURL = URL(fileURLWithPath: output)
try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

let ext = outputURL.pathExtension.lowercased()
if ext == "png" {
    try drawBackground(scale: 1.0).write(to: outputURL)
} else if ext == "tiff" || ext == "tif" {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("eucaly-dmg-bg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let oneX = tempDir.appendingPathComponent("background.png")
    let twoX = tempDir.appendingPathComponent("background@2x.png")
    try drawBackground(scale: 1.0).write(to: oneX)
    try drawBackground(scale: 2.0).write(to: twoX)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
    process.arguments = ["-cathidpicheck", oneX.path, twoX.path, "-out", outputURL.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        fputs("error: tiffutil failed with status \(process.terminationStatus)\n", stderr)
        exit(process.terminationStatus)
    }
} else {
    fputs("error: unsupported extension '.\(ext)' (use .tiff or .png)\n", stderr)
    exit(2)
}
