import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Metal
import SwiftUI
import UniformTypeIdentifiers

/// Renders every visualization offscreen: `MusicVisualizer --render <directory>`.
///
/// Feeds synthetic music through the real analyzer and renderer, writes a PNG per
/// mode, times the GPU at 4K, and checks the logic a picture can't show.
@MainActor
enum RenderCheck {
    private static var failures = 0

    static func run(directory: String) -> Never {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            checkSettingsSurviveRelaunch()
            checkDragTargets()
            checkArtworkPalettes()
            checkQualityGovernor()
            try renderModes(to: directory)
        } catch {
            print("FAILED: \(error.localizedDescription)")
            exit(1)
        }
        print(failures == 0 ? "\nall checks passed" : "\n\(failures) check(s) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }

    // MARK: - Logic

    private static func checkSettingsSurviveRelaunch() {
        let suite = "com.visualizer.rendercheck"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = VisualizerEngine(defaults: defaults)
        first.mode = .ridges
        first.paletteIndex = 4
        first.motion = 0.8
        first.softness = 0.2
        first.shiftsColors = false
        first.edrEnabled = false
        first.quality = .balanced

        let second = VisualizerEngine(defaults: defaults)
        check("settings survive a relaunch",
              second.mode == .ridges && second.paletteIndex == 4 && second.motion == 0.8
              && second.softness == 0.2 && !second.shiftsColors && !second.edrEnabled && second.quality == .balanced)
        second.resetSettings()
        check("reset restores the defaults",
              second.motion == 0.5 && second.softness == 0.5 && second.shiftsColors && second.quality == .automatic
              && second.mode == .ridges && second.paletteIndex == 4)

        // What version 2.0 left behind, for someone who never touched a slider...
        func upgraded(_ old: [String: Any]) -> VisualizerEngine {
            defaults.removePersistentDomain(forName: suite)
            for (key, value) in old { defaults.set(value, forKey: key) }
            return VisualizerEngine(defaults: defaults)
        }
        let untouched = upgraded(["mode": 8, "palette": 3, "sensitivity": 1.0, "smoothing": 0.5, "glow": 0.5, "colorDrift": 0.35])
        check("old default sliders land in the middle",
              untouched.mode == .spectrogram && untouched.paletteIndex == 3 && abs(untouched.motion - 0.5) < 0.001
              && untouched.softness == 0.5 && untouched.shiftsColors
              && abs(untouched.analyzer.sensitivity - 1) < 0.001 && abs(untouched.analyzer.smoothing - 0.5) < 0.001)
        // ... and for someone who did.
        let tuned = upgraded(["mode": 0, "sensitivity": 1.8, "smoothing": 0.1, "glow": 0.9, "colorDrift": 0.0])
        check("old custom sliders carry over", tuned.motion > 0.85 && tuned.softness == 0.9 && !tuned.shiftsColors)
        check("removed visualizations open Flow",
              [3, 4, 5, 6, 9].allSatisfy { upgraded(["mode": $0]).mode == .flow })
        check("every visualization has its own key",
              VisualMode.allCases.allSatisfy { VisualMode.forShortcut(Character($0.shortcut)) == $0 })
    }

    /// The window once claimed every drag for itself, sliders included. Simulated drags
    /// don't move even a plain `NSSlider` offscreen, so this checks who gets the click.
    private static func checkDragTargets() {
        let engine = VisualizerEngine(defaults: nil)
        engine.showsSettings = true
        final class RecordingWindow: NSWindow {
            var fullScreenRequests = 0
            override func toggleFullScreen(_ sender: Any?) { fullScreenRequests += 1 }
        }
        let window = RecordingWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ContentView(engine: engine))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        for _ in 0..<8 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        defer { window.close() }

        func sliders(in view: NSView) -> [NSSlider] {
            ((view as? NSSlider).map { [$0] } ?? []) + view.subviews.flatMap(sliders)
        }
        /// The root view has no superview, so its coordinates are the window's.
        func target(_ point: NSPoint) -> NSView? { hosting.superview?.hitTest(point) }

        let found = sliders(in: hosting)
        let caught = found.allSatisfy { slider in
            let frame = slider.convert(slider.bounds, to: nil)
            return [0.02, 0.25, 0.5, 0.75, 0.98].allSatisfy {
                target(NSPoint(x: frame.minX + frame.width * $0, y: frame.midY)) === slider
            }
        }
        check("sliders catch their own drags", found.count == 2 && caught, "\(found.count) sliders")
        check("only the empty picture moves the window",
              target(NSPoint(x: 500, y: 350)) is PictureView && !window.isMovableByWindowBackground)

        if let doubleClick = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 500, y: 350),
                                                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 2, pressure: 1) {
            target(doubleClick.locationInWindow)?.mouseDown(with: doubleClick)
        }
        check("double-clicking the picture fills the screen", window.fullScreenRequests == 1)

        // Buttons are drawn by SwiftUI, not views of their own. A click that fell through
        // one to the picture would move the window instead of pressing it.
        let fellThrough = stride(from: 120.0, through: 880, by: 8).flatMap { x in
            stride(from: 30.0, through: 190, by: 8).map { NSPoint(x: x, y: $0) }
        }.filter { target($0) is PictureView }
        check("no click falls through the control panel", fellThrough.isEmpty,
              fellThrough.isEmpty ? "" : "\(fellThrough.count) points, e.g. \(fellThrough[0])")

        for slider in found {
            slider.doubleValue = 0.9
            slider.sendAction(slider.action, to: slider.target)
        }
        check("moving the sliders changes the settings", engine.motion > 0.85 && engine.softness > 0.85,
              "\(engine.motion), \(engine.softness)")
    }

    private static func checkArtworkPalettes() {
        func cover(_ colors: [(CGColor, CGFloat)]) -> CGImage {
            let context = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            var y: CGFloat = 0
            for (color, share) in colors {
                context.setFillColor(color)
                context.fill(CGRect(x: 0, y: y, width: 300, height: 300 * share))
                y += 300 * share
            }
            return context.makeImage()!
        }
        func hue(_ stop: SIMD4<Float>) -> Float { ArtworkPalette.hsv(SIMD3(stop.x, stop.y, stop.z)).x * 360 }

        let blueOrange = ArtworkPalette.stops(from: cover([
            (CGColor(srgbRed: 0.05, green: 0.15, blue: 0.7, alpha: 1), 0.7),
            (CGColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1), 0.3)]))!
        let hues = [hue(blueOrange[1]), hue(blueOrange[2])].sorted()
        check("cover colors are found", abs(hues[0] - 30) < 8 && abs(hues[1] - 231) < 10,
              "hues \(Int(hues[0]))° and \(Int(hues[1]))°")
        // Red sits on the wrap between 0° and 360°, where naive averaging gives cyan.
        let red = ArtworkPalette.stops(from: cover([
            (CGColor(srgbRed: 0.8, green: 0.0, blue: 0.03, alpha: 1), 0.5),
            (CGColor(srgbRed: 0.8, green: 0.03, blue: 0.0, alpha: 1), 0.5)]))!
        check("red covers stay red", hue(red[1]) < 8 || hue(red[1]) > 352, "\(Int(hue(red[1])))°")
        let grey = ArtworkPalette.stops(from: cover([(CGColor(gray: 0.1, alpha: 1), 0.6), (CGColor(gray: 0.8, alpha: 1), 0.4)]))!
        check("black-and-white covers stay neutral",
              grey.allSatisfy { ArtworkPalette.hsv(SIMD3($0.x, $0.y, $0.z)).y < 0.2 })
        check("AppleScript image data decodes",
              NowPlaying.data(fromLiteral: "«data tdtaFFd8FF00»") == Data([0xFF, 0xD8, 0xFF, 0x00]))
    }

    private static func checkQualityGovernor() {
        let display = 1.0 / 120
        /// `cost` is GPU seconds at full scale; `cap` is the refresh the system allows.
        func settle(cost: Double, cap: Double, throttledClock: Bool = false) -> (scale: Float, changes: Int) {
            var governor = QualityGovernor()
            var changes = 0
            for _ in 0..<6000 {
                let work = cost * Double(governor.scale * governor.scale)
                let interval = max(cap, work)
                // A lightly loaded GPU slows down until the work nearly fills the frame.
                let time = throttledClock ? max(work, interval * 0.88) : work
                if governor.record(gpuTime: time, interval: interval, displayInterval: display) { changes += 1 }
            }
            return (governor.scale, changes)
        }
        let light = settle(cost: display * 0.3, cap: display)
        let throttled = settle(cost: display * 0.3, cap: display, throttledClock: true)
        let capped = settle(cost: display * 0.3, cap: display * 2, throttledClock: true)
        let heavy = settle(cost: display * 1.4, cap: display)
        check("auto quality stays sharp when it can", light.changes == 0)
        check("auto quality ignores a slowed-down GPU clock", throttled.changes == 0 && capped.changes == 0)
        check("auto quality settles under load", heavy.scale < 1 && heavy.changes <= 9,
              "scale \(heavy.scale) after \(heavy.changes) change(s)")
    }

    // MARK: - Pictures

    private static func renderModes(to directory: String) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        let renderer = try Renderer(device: device, shaderSource: ShaderLoader.source(), pixelFormat: .rgba16Float)
        renderer.quality = .full
        let small = try makeTarget(device, 1280, 720)
        let large = try makeTarget(device, 3840, 2160)

        print("\nmode            mean   peak   GPU at 4K")
        for (index, mode) in VisualMode.allCases.enumerated() {
            renderer.mode = mode
            renderer.trail = mode.trail(softness: 0.5)
            renderer.palette = Palette.all[[4, 1, 0, 0, 3, 1, 2, 2][index % 8]]
            renderer.finishTransition()
            let song = SyntheticSong()
            let analyzer = SpectrumAnalyzer()
            let ring = AudioRingBuffer()
            func step(_ texture: MTLTexture) -> Double {
                song.write(to: ring, frames: 800)
                return renderer.renderOffscreen(analyzer.analyze(ring: ring, deltaTime: 1 / 60),
                                                delta: 1.0 / 60, into: texture)
            }
            for _ in 0..<540 { _ = step(small) }
            let (mean, peak) = try write(small, to: "\(directory)/\(index + 1)-\(mode.title.lowercased()).png")
            var times = (0..<40).map { _ in step(large) }
            times.sort()
            print(mode.title.padding(toLength: 14, withPad: " ", startingAt: 0),
                  String(format: "%5.3f  %5.3f   %5.2f ms", mean, peak, times[20] * 1000))
            check("\(mode.title) draws something visible", mean > 0.01 && mean < 0.6 && peak > 0.3)
        }
    }

    private static func makeTarget(_ device: MTLDevice, _ width: Int, _ height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RendererError.noDevice }
        return texture
    }

    /// Encodes the texture as an ordinary sRGB PNG and returns its mean and peak.
    private static func write(_ texture: MTLTexture, to path: String) throws -> (Double, Double) {
        let width = texture.width, height = texture.height
        var half = [Float16](repeating: 0, count: width * height * 4)
        texture.getBytes(&half, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var sum = 0.0, peak = 0.0
        for pixel in 0..<(width * height) {
            for channel in 0..<3 {
                let value = pow(min(1, max(0, Double(half[pixel * 4 + channel]))), 1 / 2.2)
                sum += value
                peak = max(peak, value)
                bytes[pixel * 4 + channel] = UInt8(value * 255)
            }
        }
        let image = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        if let image, let destination = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
        return (sum / Double(width * height * 3), peak)
    }
}

/// Kick, hats, bass and a wandering stereo pad at 120 BPM.
private final class SyntheticSong {
    private var position = 0
    private var phase = [Double](repeating: 0, count: 6)
    private var noise: UInt64 = 0x9E3779B97F4A7C15

    func write(to ring: AudioRingBuffer, frames: Int) {
        var left = [Float](repeating: 0, count: frames)
        var right = left
        for frame in 0..<frames {
            let t = Double(position) / 48_000
            let beat = t * 2
            let inBeat = (beat - floor(beat)) / 2
            let inHat = (beat * 2 - floor(beat * 2)) / 4
            func oscillator(_ index: Int, _ hertz: Double) -> Double {
                phase[index] += 2 * .pi * hertz / 48_000
                return sin(phase[index])
            }
            noise = noise &* 6364136223846793005 &+ 1442695040888963407
            let white = Double(Int32(truncatingIfNeeded: noise >> 32)) / Double(Int32.max)
            let kick = 0.5 * oscillator(0, 48 + 90 * exp(-inBeat * 38)) * exp(-inBeat * 12)
            let bass = 0.16 * oscillator(1, floor(beat / 4).truncatingRemainder(dividingBy: 2) == 0 ? 55 : 65.4)
            let padA = 0.08 * oscillator(2, 330) + 0.05 * oscillator(3, 990 + 200 * sin(t))
            let padB = 0.08 * oscillator(4, 392) + 0.05 * oscillator(5, 1760 + 400 * sin(t * 0.7))
            let hat = 0.10 * white * exp(-inHat * 70)
            left[frame] = Float(kick + bass + padA + padB * 0.3 + hat + white * 0.004)
            right[frame] = Float(kick + bass + padB + padA * 0.3 + hat * 0.7 + white * 0.004)
            position += 1
        }
        ring.write(left: left, right: right, count: frames)
    }
}
