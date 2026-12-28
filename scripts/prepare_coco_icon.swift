#!/usr/bin/env swift
// Run on macOS, using the existing bundled Coco avatar rather than a new character.
// No network or AI image generation; the Apple Vision mask is computed locally.
import Foundation
import AVFoundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let video = root.appendingPathComponent("Hermes/Avatar.mp4")
let destination = root.appendingPathComponent("Hermes/Coco.icon/Assets/Coco.png")
let fm = FileManager.default
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space])

func context(width: Int, height: Int) throws -> CGContext {
    guard let c = CGContext(data: nil, width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                CGBitmapInfo.byteOrder32Big.rawValue) else {
        throw NSError(domain: "CocoIcon", code: 1)
    }
    c.interpolationQuality = .high
    return c
}

func mask(_ frame: CGImage) throws -> CGImage? {
    guard #available(macOS 14.0, *) else { return nil }
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: frame)
    try handler.perform([request])
    guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }
    let pixel = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
    let input = CIImage(cgImage: frame)
    let maskImage = CIImage(cvPixelBuffer: pixel)
    let background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: input.extent)
    let result = input.applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: maskImage
    ]).cropped(to: input.extent)
    guard let alpha = ciContext.createCGImage(result, from: input.extent) else { return nil }

    // Trim transparent outer pixels so the character's silhouette, not the
    // portrait video's aspect ratio, determines the icon's optical center.
    let width = alpha.width, height = alpha.height
    let scan = try context(width: width, height: height)
    scan.draw(alpha, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let buffer = scan.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    var minX = width, minY = height, maxX = -1, maxY = -1
    for y in 0..<height {
        for x in 0..<width where buffer[(y * width + x) * 4 + 3] > 28 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX > minX, maxY > minY else { return nil }
    let bounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    guard bounds.width >= CGFloat(width) * 0.18, bounds.height >= CGFloat(height) * 0.18 else { return nil }
    return alpha.cropping(to: bounds)
}

@MainActor
func generate() async throws {
    guard fm.fileExists(atPath: video.path) else {
        throw NSError(domain: "CocoIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing original Hermes/Avatar.mp4"])
    }
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
    generator.appliesPreferredTrackTransform = true
    let (frame, _) = try await generator.image(at: .zero)
    let canvas = try context(width: 1024, height: 1024)
    if let character = try? mask(frame) {
        let scale = min(800.0 / CGFloat(character.width), 800.0 / CGFloat(character.height))
        let width = CGFloat(character.width) * scale, height = CGFloat(character.height) * scale
        canvas.draw(character, in: CGRect(x: (1024 - width) / 2, y: (1024 - height) / 2,
                                          width: width, height: height))
        print("Coco icon: isolated original avatar foreground.")
    } else {
        // If Vision cannot isolate the character, retain the original
        // circular profile portrait rather than inventing another mascot.
        let diameter: CGFloat = 790
        let box = CGRect(x: (1024 - diameter) / 2, y: (1024 - diameter) / 2,
                         width: diameter, height: diameter)
        canvas.saveGState()
        canvas.addEllipse(in: box); canvas.clip()
        let scale = max(diameter / CGFloat(frame.width), diameter / CGFloat(frame.height))
        let width = CGFloat(frame.width) * scale, height = CGFloat(frame.height) * scale
        canvas.draw(frame, in: CGRect(x: (1024 - width) / 2, y: (1024 - height) / 2,
                                      width: width, height: height))
        canvas.restoreGState()
        print("Coco icon: Vision mask unavailable; using original portrait crop. Review in Icon Composer.")
    }
    guard let image = canvas.makeImage() else { throw NSError(domain: "CocoIcon", code: 3) }
    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".Coco-\(UUID().uuidString).png")
    defer { try? fm.removeItem(at: temporary) }
    guard let writer = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "CocoIcon", code: 4)
    }
    CGImageDestinationAddImage(writer, image, nil)
    guard CGImageDestinationFinalize(writer) else { throw NSError(domain: "CocoIcon", code: 5) }
    if fm.fileExists(atPath: destination.path) {
        _ = try fm.replaceItemAt(destination, withItemAt: temporary)
    } else {
        try fm.moveItem(at: temporary, to: destination)
    }
    print("Coco icon layer ready at \(destination.path)")
}

do { try await generate() }
catch {
    FileHandle.standardError.write(Data(("Coco icon generation failed: \(error.localizedDescription)\n").utf8))
    exit(1)
}
