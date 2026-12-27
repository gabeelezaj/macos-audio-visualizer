import Foundation
import Metal

/// Measures how much a visualization flashes, by watching it rather than its inputs.
///
/// Photosensitivity guidance (WCAG 2.3.1) counts a flash as two opposing swings of at
/// least a tenth of full brightness, and calls more than three a second over a quarter
/// of the view a hazard. Well short of that a picture can still be tiring, so this also
/// reports how hard its overall brightness jumps.
struct FlashMeter {
    static let columns = 16, rows = 9
    private static let threshold: Float = 0.1

    private var anchors = [Float](repeating: 0, count: columns * rows)
    private var directions = [Float](repeating: 0, count: columns * rows)
    private var swings = [[Int]](repeating: [], count: columns * rows)
    private var overall: [Float] = []
    private var frame = 0
    let framesPerSecond: Int

    init(framesPerSecond: Int = 60) { self.framesPerSecond = framesPerSecond }

    /// Adds a frame given the mean linear brightness of each cell, 1 being ordinary white.
    mutating func add(_ cells: [Float]) {
        for (index, value) in cells.enumerated() {
            if frame == 0 { anchors[index] = value; continue }
            let change = value - anchors[index]
            if directions[index] != 0, change * directions[index] > 0 {
                anchors[index] = value              // still going the same way
            } else if abs(change) >= Self.threshold, min(value, anchors[index]) < 0.8 {
                directions[index] = change > 0 ? 1 : -1
                anchors[index] = value
                swings[index].append(frame)
            } else if directions[index] == 0 {
                anchors[index] = min(anchors[index], value)
            }
        }
        overall.append(cells.reduce(0, +) / Float(cells.count))
        frame += 1
    }

    /// The worst second: the share of the picture that flashed more than three times.
    var hazardousArea: Double {
        var worst = 0
        for start in stride(from: 0, to: max(1, frame - framesPerSecond), by: 6) {
            let window = start..<(start + framesPerSecond)
            worst = max(worst, swings.reduce(0) { $0 + ($1.filter(window.contains).count > 6 ? 1 : 0) })
        }
        return Double(worst) / Double(Self.columns * Self.rows)
    }

    /// Flashes a second in the busiest cell, averaged over the whole run.
    var flashRate: Double {
        Double(swings.map(\.count).max() ?? 0) / 2 / (Double(max(1, frame)) / Double(framesPerSecond))
    }

    /// How far overall brightness jumps within 50 ms, against its average: the 99th percentile.
    var jump: Double {
        let gap = max(1, framesPerSecond / 20)
        guard overall.count > gap else { return 0 }
        let mean = overall.reduce(0, +) / Float(overall.count)
        let jumps = (gap..<overall.count).map { abs(overall[$0] - overall[$0 - gap]) }.sorted()
        return Double(jumps[jumps.count * 99 / 100] / max(mean, 1e-5))
    }

    /// Mean brightness of each cell of a half-float picture.
    static func cells(of texture: MTLTexture) -> [Float] {
        let width = texture.width, height = texture.height
        var half = [Float16](repeating: 0, count: width * height * 4)
        texture.getBytes(&half, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var sums = [Float](repeating: 0, count: columns * rows)
        half.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                let row = y * rows / height * columns
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    sums[row + x * columns / width] += 0.2126 * Float(pixels[i]) + 0.7152 * Float(pixels[i + 1])
                        + 0.0722 * Float(pixels[i + 2])
                }
            }
        }
        let count = Float(width * height) / Float(columns * rows)
        return sums.map { $0 / count }
    }
}
