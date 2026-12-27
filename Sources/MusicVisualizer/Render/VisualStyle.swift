import Foundation
import simd

/// Raw values are what settings files hold, so they stay put when modes come and go.
enum VisualMode: Int, CaseIterable, Identifiable, Codable {
    case aurora = 0, bars = 1, waveform = 2, grid = 7
    case spectrogram = 8, vectorscope = 10, flow = 11, ridges = 12

    /// Reads a saved mode. Ones that have since been removed open Flow, the closest in
    /// spirit to most of them.
    init(saved rawValue: Int) { self = VisualMode(rawValue: rawValue) ?? .flow }

    /// The bare key that picks this mode: its place in the row, from 1.
    var shortcut: String { String((Self.allCases.firstIndex(of: self) ?? 0) + 1) }

    static func forShortcut(_ key: Character) -> VisualMode? {
        allCases.first { $0.shortcut == String(key) }
    }

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .aurora: "Aurora"
        case .bars: "Spectrum"
        case .waveform: "Waveform"
        case .grid: "Horizon"
        case .spectrogram: "Waterfall"
        case .vectorscope: "Vectorscope"
        case .flow: "Flow"
        case .ridges: "Ridges"
        }
    }

    var subtitle: String {
        switch self {
        case .aurora: "Northern lights over a still lake"
        case .bars: "Frequency bars, low notes to high"
        case .waveform: "The shape of the sound itself"
        case .grid: "Driving into a sunset"
        case .spectrogram: "Everything you just heard, sliding past"
        case .vectorscope: "Left against right, drawn by the music"
        case .flow: "A hundred thousand drifting sparks"
        case .ridges: "The last few seconds as mountains"
        }
    }

    var symbol: String {
        switch self {
        case .aurora: "sparkles"
        case .bars: "chart.bar.fill"
        case .waveform: "waveform"
        case .grid: "sun.horizon.fill"
        case .spectrogram: "square.grid.3x3.fill"
        case .vectorscope: "circle.dotted"
        case .flow: "wind"
        case .ridges: "mountain.2.fill"
        }
    }

    var fragmentFunction: String {
        switch self {
        case .aurora: "aurora_fragment"
        case .bars: "bars_fragment"
        case .waveform: "waveform_fragment"
        case .grid: "grid_fragment"
        case .spectrogram: "spectrogram_fragment"
        case .vectorscope: "vectorscope_fragment"
        case .flow: "flow_fragment"
        case .ridges: "ridges_fragment"
        }
    }

    /// How much motion blur suits this mode, 0...1.
    private var naturalTrail: Float {
        switch self {
        case .aurora: 0.15
        case .bars: 0.06
        case .waveform: 0.22
        case .grid: 0.10
        case .spectrogram: 0
        case .vectorscope: 0.50
        case .flow: 0.80
        case .ridges: 0
        }
    }

    /// Trail length at a given softness. Half way is the mode's own; crisp has none.
    /// Modes that already draw their history stay sharp, or they'd smear it.
    func trail(softness: Float) -> Float {
        guard naturalTrail > 0 else { return 0 }
        return softness <= 0.5
            ? naturalTrail * softness * 2
            : naturalTrail + (0.94 - naturalTrail) * (softness - 0.5) * 1.6
    }

    /// Extra geometry drawn on top of the fullscreen pass.
    ///
    /// The vectorscope draws a line through every audio sample, and Flow a particle
    /// simulation. As geometry each costs a few vertices apiece; in a fragment shader
    /// it would be hundreds of lookups per pixel.
    var overlay: Overlay {
        switch self {
        case .vectorscope: .stereoTrace
        case .flow: .particles
        default: .none
        }
    }

    enum Overlay {
        case none
        case stereoTrace
        case particles
    }
}

struct Palette: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let stops: [SIMD4<Float>]

    static let albumID = 100

    private static func rgb(_ hex: UInt32) -> SIMD4<Float> {
        SIMD4(Float((hex >> 16) & 0xFF) / 255,
              Float((hex >> 8) & 0xFF) / 255,
              Float(hex & 0xFF) / 255,
              1)
    }

    /// Four stops per palette; shaders wrap around from the last back to the first.
    static let all: [Palette] = [
        Palette(id: 0, name: "Sunset",
                stops: [rgb(0x2A0B4E), rgb(0xFF3D81), rgb(0xFF9A3C), rgb(0xFFE9C4)]),
        Palette(id: 1, name: "Neon",
                stops: [rgb(0x050B24), rgb(0x00E5FF), rgb(0x7C4DFF), rgb(0xFF2D9B)]),
        Palette(id: 2, name: "Ocean",
                stops: [rgb(0x001B2E), rgb(0x0FA3B1), rgb(0x7FE3D4), rgb(0xE9FFF9)]),
        Palette(id: 3, name: "Ember",
                stops: [rgb(0x14060A), rgb(0xC1121F), rgb(0xF77F00), rgb(0xFFD166)]),
        Palette(id: 4, name: "Verdant",
                stops: [rgb(0x04150F), rgb(0x1B998B), rgb(0xA3E635), rgb(0xF2FFD6)]),
        Palette(id: 5, name: "Mono",
                stops: [rgb(0x05070A), rgb(0x33414F), rgb(0x9FB2C6), rgb(0xF4F8FF)])
    ]
}
