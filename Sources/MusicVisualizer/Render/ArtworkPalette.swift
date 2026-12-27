import CoreGraphics
import Foundation
import ImageIO
import simd

/// Boils an album cover down to the four stops the shaders expect: a near-black
/// base, two saturated colors, and a pale highlight.
enum ArtworkPalette {
    static func stops(from data: Data) -> [SIMD4<Float>]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return stops(from: image)
    }

    static func stops(from image: CGImage) -> [SIMD4<Float>]? {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        // Vote for hues, weighting vivid mid-bright pixels: a small neon title says more
        // about a cover's character than a large grey sky does.
        let bins = 24
        var weight = [Float](repeating: 0, count: bins)
        var vector = [SIMD2<Float>](repeating: .zero, count: bins)     // hue as a direction
        var saturation = [Float](repeating: 0, count: bins)
        var total: Float = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let rgb = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2])) / 255
            let hsv = Self.hsv(rgb)
            let vote = hsv.y * hsv.y * hsv.z
            let bin = min(bins - 1, Int(hsv.x * Float(bins)))
            weight[bin] += vote
            vector[bin] += SIMD2(cos(hsv.x * 2 * .pi), sin(hsv.x * 2 * .pi)) * vote
            saturation[bin] += hsv.y * vote
            total += vote
        }

        // Black-and-white covers get a neutral palette, not an invented color.
        guard total / Float(side * side) > 0.006 else {
            return [rgb(0.6, 0.15, 0.05), rgb(0.6, 0.10, 0.42), rgb(0.6, 0.06, 0.75), rgb(0.6, 0.02, 1)]
        }

        // Neighbouring bins share a color that happens to straddle the boundary.
        func strength(_ bin: Int) -> Float {
            weight[bin] + 0.5 * (weight[(bin + 1) % bins] + weight[(bin + bins - 1) % bins])
        }
        func color(_ bin: Int) -> (hue: Float, saturation: Float) {
            var sum = SIMD2<Float>.zero, sat: Float = 0, w: Float = 0
            for offset in [-1, 0, 1] {
                let index = (bin + offset + bins) % bins
                sum += vector[index]; sat += saturation[index]; w += weight[index]
            }
            let hue = atan2(sum.y, sum.x) / (2 * .pi)
            return (hue < 0 ? hue + 1 : hue, w > 0 ? sat / w : 0)
        }
        let first = (0..<bins).max { strength($0) < strength($1) }!
        let primary = color(first)
        // The second must be a clearly different hue with real presence on the cover.
        let others = (0..<bins).filter { min(abs($0 - first), bins - abs($0 - first)) >= 3 }
        let second = others.max { strength($0) < strength($1) }!
        let accent = strength(second) > strength(first) * 0.08
            ? color(second)
            : (hue: fract(primary.hue + 0.08), saturation: primary.saturation * 0.9)

        // Take hue from the cover but set brightness ourselves; a faithful copy of a
        // murky cover would leave the visuals too dark to see.
        let vividA = min(1, max(0.60, primary.saturation * 1.1))
        let vividB = min(1, max(0.50, accent.saturation * 1.05))
        return [rgb(primary.hue, min(0.9, vividA), 0.15), rgb(primary.hue, vividA, 0.95),
                rgb(accent.hue, vividB, 1), rgb(accent.hue, 0.14, 1)]
    }

    static func hsv(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let high = c.max(), low = c.min(), range = high - low
        guard range > 1e-5 else { return SIMD3(0, 0, high) }
        var hue: Float
        if high == c.x { hue = (c.y - c.z) / range } else if high == c.y { hue = 2 + (c.z - c.x) / range }
        else { hue = 4 + (c.x - c.y) / range }
        return SIMD3(fract(hue / 6), range / high, high)
    }

    private static func rgb(_ h: Float, _ s: Float, _ v: Float) -> SIMD4<Float> {
        func channel(_ n: Float) -> Float {
            let k = (n + h * 6).truncatingRemainder(dividingBy: 6)
            return v - v * s * max(0, min(k, 4 - k, 1))
        }
        return SIMD4(channel(5), channel(3), channel(1), 1)
    }

    private static func fract(_ x: Float) -> Float { x - floor(x) }
}
