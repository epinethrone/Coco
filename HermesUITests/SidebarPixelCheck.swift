import Foundation

// BEGIN SIDEBAR COLOR RULE
/// An independent visual invariant, not a copy of the app's color tokens.
/// 12/255 is a provisional regression budget, not an Apple requirement.
struct SidebarRGB: Equatable, CustomStringConvertible {
    let r: Int, g: Int, b: Int
    var maxChannel: Int { max(r, max(g, b)) }
    var minChannel: Int { min(r, min(g, b)) }
    var description: String { "rgb(\(r),\(g),\(b))" }
}

enum SidebarFooterColorRule {
    static let maxDelta = 12
    static func delta(_ a: SidebarRGB, _ b: SidebarRGB) -> Int {
        max(abs(a.r - b.r), max(abs(a.g - b.g), abs(a.b - b.b)))
    }
}
// END SIDEBAR COLOR RULE

import UIKit

/// Samples an actual screenshot, in points relative to its app frame.
/// A median resists a handful of compression/antialiasing edge pixels.
enum SidebarPixelSample {
    enum SamplingError: Error { case invalidGeometry, noImage, noContext }

    static func medianRGB(in image: UIImage, rect: CGRect, screen: CGRect) throws -> SidebarRGB {
        guard screen.width > 0, screen.height > 0,
              rect.width > 0, rect.height > 0, screen.contains(rect) else { throw SamplingError.invalidGeometry }
        guard let source = image.cgImage, image.imageOrientation == .up else { throw SamplingError.noImage }
        let sx = CGFloat(source.width) / screen.width
        let sy = CGFloat(source.height) / screen.height
        let region = CGRect(x: (rect.minX - screen.minX) * sx, y: (rect.minY - screen.minY) * sy,
                            width: rect.width * sx, height: rect.height * sy).integral
        guard let crop = source.cropping(to: region), crop.width > 0, crop.height > 0 else { throw SamplingError.invalidGeometry }
        var pixels = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: crop.width, height: crop.height,
                                          bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return true
        }
        guard ok else { throw SamplingError.noContext }
        func median(_ channel: Int) -> Int {
            let sorted = stride(from: channel, to: pixels.count, by: 4).map { Int(pixels[$0]) }.sorted()
            return sorted[sorted.count / 2]
        }
        return SidebarRGB(r: median(0), g: median(1), b: median(2))
    }
}
