import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalKit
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
            checkFollowedApp()
            checkDisplaySleep()
            checkAnalyzerRecovers()
            try checkTrailsSurviveResizing()
            try checkFlashing()
            try checkWaterfallInLoudMusic(directory: directory)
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

    private static func checkFollowedApp() {
        let music = AudioApp(id: "music", name: "Music", objects: [10])
        let browser = AudioApp(id: "browser", name: "Browser", objects: [21])
        func follow(_ id: String, _ available: [AudioApp], _ previous: AudioApp?) -> AudioApp? {
            VisualizerEngine.appToFollow(source: .app(id), available: available, previous: previous)
        }
        check("a paused app is still the one followed", follow("music", [browser], music) == music)
        check("switching apps forgets the old one", follow("browser", [browser], music) == browser)
        check("quiet browser tabs stay covered",
              follow("browser", [browser], AudioApp(id: "browser", name: "Browser", objects: [20]))?.objects == [20, 21])
        check("the whole system follows no app",
              VisualizerEngine.appToFollow(source: .entireSystem, available: [music], previous: music) == nil)
    }

    private static func checkDisplaySleep() {
        let engine = VisualizerEngine(defaults: nil)
        engine.isFullScreen = true
        var frame = AudioFrame.empty(bands: 1, waveform: 1)
        frame.isSilent = false
        engine.show(frame, at: 100)
        engine.updateReadings(now: 100.1)
        let whilePlaying = engine.keepsDisplayAwake
        engine.updateReadings(now: 130)         // covered: no new frames for half a minute
        check("the display stays awake only while the picture is showing",
              whilePlaying && !engine.keepsDisplayAwake)
    }

    /// Real capture is messier than a clean loop: devices stop mid-note, and a misbehaving
    /// app can put NaN into the system mix.
    private static func checkAnalyzerRecovers() {
        let analyzer = SpectrumAnalyzer()
        analyzer.idleAnimation = false
        let ring = AudioRingBuffer()
        let song = SyntheticSong()
        func play(_ frames: Int) -> AudioFrame {
            var frame = AudioFrame.empty(bands: 1, waveform: 1)
            for _ in 0..<frames {
                song.write(to: ring, frames: 800)
                frame = analyzer.analyze(ring: ring, deltaTime: 1 / 60)
            }
            return frame
        }
        let playing = play(180)
        check("music registers as music", !playing.isSilent && playing.level > 0.2, "level \(playing.level)")

        // The device stops: nothing more is written, but the last notes are still in the ring.
        var stopped = playing
        for _ in 0..<240 { stopped = analyzer.analyze(ring: ring, deltaTime: 1 / 60) }
        check("the picture settles when audio stops arriving", stopped.isSilent && stopped.level < 0.02,
              "level \(stopped.level)")

        let bad = [Float](repeating: .nan, count: 800)
        ring.write(left: bad, right: bad, count: 800)
        _ = analyzer.analyze(ring: ring, deltaTime: 1 / 60)
        let after = play(180)
        check("one burst of invalid samples isn't fatal",
              after.level.isFinite && after.level > 0.2 && after.bass.isFinite && after.stereoWidth.isFinite
              && after.spectrum.allSatisfy(\.isFinite) && after.waveformLeft.allSatisfy(\.isFinite), "level \(after.level)")
    }

    /// Dragging a window edge resizes several times between two frames.
    private static func checkTrailsSurviveResizing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        /// Brightness of the first frame after resizing, with nothing new drawn into it.
        func brightness(afterResizes sizes: [CGFloat]) throws -> Double {
            let renderer = try Renderer(device: device, shaderSource: ShaderLoader.source(), pixelFormat: .rgba16Float)
            renderer.quality = .full
            renderer.mode = .vectorscope
            renderer.finishTransition()
            renderer.trail = 0.9
            let analyzer = SpectrumAnalyzer(), ring = AudioRingBuffer(), song = SyntheticSong()
            for _ in 0..<60 {
                song.write(to: ring, frames: 800)
                _ = renderer.renderOffscreen(analyzer.analyze(ring: ring, deltaTime: 1 / 60), delta: 1.0 / 60,
                                             into: try makeTarget(device, 320, 180))
            }
            let view = MTKView(frame: .zero, device: device)
            for width in sizes { renderer.mtkView(view, drawableSizeWillChange: CGSize(width: width, height: 180)) }
            let target = try makeTarget(device, 400, 180)
            let silence = AudioFrame.empty(bands: SpectrumAnalyzer.bandCount, waveform: SpectrumAnalyzer.waveformCount)
            _ = renderer.renderOffscreen(silence, delta: 1.0 / 60, into: target)
            var half = [Float16](repeating: 0, count: 400 * 180 * 4)
            target.getBytes(&half, bytesPerRow: 400 * 8, from: MTLRegionMake2D(0, 0, 400, 180), mipmapLevel: 0)
            return half.reduce(0) { $0 + Double($1) } / Double(half.count)
        }
        let once = try brightness(afterResizes: [400]), often = try brightness(afterResizes: [350, 380, 400])
        check("trails survive a fast resize", abs(once - often) < once * 0.05,
              String(format: "%.4f and %.4f", once, often))
    }

    /// The two worst offenders before the flash limiter; `--flash` measures every mode.
    private static func checkFlashing() throws {
        for mode in [VisualMode.waveform, .bars] {
            let meter = try measureFlashing(mode, busy: true, headroom: 3, motion: 1)
            check("\(mode.title) doesn't flash in busy music", meter.hazardousArea < 0.25 && meter.jump < 0.55,
                  String(format: "%.0f%% of the picture, jumps of %.0f%%", meter.hazardousArea * 100, meter.jump * 100))
        }
        // Smoothing between frames that don't line up cancels the wave down to a flat line.
        let analyzer = SpectrumAnalyzer(), ring = AudioRingBuffer(), song = SyntheticSong(busy: true)
        var heights: [Float] = []
        for frame in 0..<480 {
            song.write(to: ring, frames: 800)
            let wave = analyzer.analyze(ring: ring, deltaTime: 1 / 60).waveformLeft
            if frame > 120 { heights.append((wave.max() ?? 0) - (wave.min() ?? 0)) }
        }
        let typical = heights.sorted()[heights.count / 2]
        check("the waveform keeps its height", typical > 0.8, "\(typical) of 2")
    }

    /// A dense, loud master fills every band at once. Notes and colors have to survive that:
    /// Waterfall used to burn out to a white slab with hard-edged blocks.
    private static func checkWaterfallInLoudMusic(directory: String) throws {
        // Album colors from opposite sides of the wheel, on top of the built-in palettes.
        let album = Palette(id: Palette.albumID, name: "Album", stops: [
            SIMD4(0.15, 0.04, 0.05, 1), SIMD4(0.95, 0.36, 0.40, 1), SIMD4(0.45, 1, 0.88, 1), SIMD4(0.86, 1, 0.98, 1)])
        var burnt = (share: 0.0, name: ""), edge = (change: Float(0), name: "")
        for palette in Palette.all.filter({ $0.name != "Mono" }) + [album] {
            let result = try measureWaterfall(palette, directory: directory)
            if CommandLine.arguments.contains("--verbose") {
                print(palette.name, result)
            }
            if result.burnt > burnt.share { burnt = (result.burnt, palette.name) }
            if result.edge > edge.change { edge = (result.edge, palette.name) }
        }
        check("Waterfall keeps its color in loud music", burnt.share < 0.03,
              String(format: "at most %.1f%% burnt out, in %@", burnt.share * 100, burnt.name))
        check("Waterfall's notes have soft edges", edge.change < 0.22,
              String(format: "steepest edges change %.0f%% in 6 pixels, in %@", edge.change * 100, edge.name))
    }

    /// The share of the last few seconds that is nearly white, at its worst from the first
    /// second on, and how abruptly brightness changes from one moment to the next.
    private static func measureWaterfall(_ palette: Palette, directory: String) throws -> (burnt: Double, edge: Float) {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        let renderer = try Renderer(device: device, shaderSource: ShaderLoader.source(), pixelFormat: .rgba16Float)
        renderer.quality = .full
        renderer.colorDrift = 0
        renderer.mode = .spectrogram
        renderer.trail = VisualMode.spectrogram.trail(softness: 0.5)
        renderer.palette = palette
        renderer.finishTransition()
        let width = 1280, height = 720, target = try makeTarget(device, width, height)
        let song = LoudMix(), analyzer = SpectrumAnalyzer(), ring = AudioRingBuffer()
        var half = [Float16](repeating: 0, count: width * height * 4)
        func light(_ x: Int, _ y: Int) -> Float {
            let i = (y * width + x) * 4
            return pow(min(1, max(0, Float(max(half[i], half[i + 1], half[i + 2])))), 1 / 2.2)
        }
        var worst = 0.0
        for frame in 1...600 {
            song.write(to: ring, frames: 800)
            _ = renderer.renderOffscreen(analyzer.analyze(ring: ring, deltaTime: 1 / 60), delta: 1.0 / 60,
                                         headroom: 3, into: target)
            guard [90, 240, 600].contains(frame) else { continue }
            try _ = write(target, to: "\(directory)/waterfall-loud-\(palette.name.lowercased())\(frame == 600 ? "" : "-\(frame)").png")
            target.getBytes(&half, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            var burnt = 0, total = 0
            for y in stride(from: 0, to: height, by: 3) {
                for x in max(560, 1126 - frame * 2)..<1110 {
                    let i = (y * width + x) * 4
                    total += 1
                    if min(half[i], half[i + 1], half[i + 2]) > 0.80 { burnt += 1 }
                }
            }
            worst = max(worst, Double(burnt) / Double(total))
        }
        var changes: [Float] = []
        for y in stride(from: 0, to: height, by: 3) {
            for x in 560..<1110 { changes.append(abs(light(x + 3, y) - light(x - 3, y))) }
        }
        changes.sort()
        return (worst, changes[changes.count * 999 / 1000])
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

    /// Prints how much each visualization flashes: `--flash [number]`, one mode or all.
    static func runFlash(mode number: Int?) -> Never {
        do {
            for (index, mode) in VisualMode.allCases.enumerated() where number == nil || number == index + 1 {
                // The last row is the worst the settings allow: full Punchy, full Dreamy.
                let cases: [(name: String, busy: Bool, headroom: Float, motion: Float, softness: Float)] = [
                    ("steady SDR", false, 1, 0.5, 0.5), ("steady HDR", false, 3, 0.5, 0.5),
                    ("busy   SDR", true, 1, 0.5, 0.5), ("busy   HDR", true, 3, 0.5, 0.5),
                    ("punchy HDR", true, 3, 1, 0.5), ("+dreamy   ", true, 3, 1, 1)]
                for (name, busy, headroom, motion, softness) in cases {
                    let meter = try measureFlashing(mode, busy: busy, headroom: headroom, motion: motion, softness: softness)
                    print(mode.title.padding(toLength: 12, withPad: " ", startingAt: 0), name,
                          String(format: "jump %3.0f%%  flashes %4.1f/s  hazardous area %3.0f%%",
                                 meter.jump * 100, meter.flashRate, meter.hazardousArea * 100))
                }
            }
        } catch {
            print("FAILED: \(error.localizedDescription)")
            exit(1)
        }
        exit(0)
    }

    private static func measureFlashing(_ mode: VisualMode, busy: Bool, headroom: Float, motion: Float,
                                        softness: Float = 0.5) throws -> FlashMeter {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
        let renderer = try Renderer(device: device, shaderSource: ShaderLoader.source(), pixelFormat: .rgba16Float)
        renderer.quality = .full
        renderer.colorDrift = 0
        renderer.mode = mode
        renderer.glow = softness
        renderer.trail = mode.trail(softness: softness)
        renderer.finishTransition()
        let target = try makeTarget(device, 640, 360)
        let engine = VisualizerEngine(defaults: nil)
        engine.motion = motion
        let song = SyntheticSong(busy: busy), analyzer = engine.analyzer, ring = AudioRingBuffer()
        var meter = FlashMeter()
        for frame in 0..<720 {
            song.write(to: ring, frames: 800)
            _ = renderer.renderOffscreen(analyzer.analyze(ring: ring, deltaTime: 1 / 60), delta: 1.0 / 60,
                                         headroom: headroom, into: target)
            if frame >= 180 { meter.add(FlashMeter.cells(of: target)) }
        }
        return meter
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

/// Kick, hats, bass and a wandering stereo pad at 120 BPM. The busy version is the worst
/// case for flashing: dense snare hits over it, and a dead stop every other bar.
private final class SyntheticSong {
    private let busy: Bool
    init(busy: Bool = false) { self.busy = busy }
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
            var l = kick + bass + padA + padB * 0.3 + hat + white * 0.004
            var r = kick + bass + padB + padA * 0.3 + hat * 0.7 + white * 0.004
            if busy {
                let inSnare = (beat * 3 - floor(beat * 3)) / 6
                let snare = (0.30 * white + 0.2 * kick) * exp(-inSnare * 28)
                let gate = beat.truncatingRemainder(dividingBy: 8) > 7 ? 0.02 : 1.0
                l = (l + snare) * gate
                r = (r + snare) * gate
            }
            left[frame] = Float(l)
            right[frame] = Float(r)
            position += 1
        }
        ring.write(left: left, right: right, count: frames)
    }
}

/// A loud, crowded master at 130 BPM: stacked chords that move every beat, a busy lead,
/// drums and cymbals, all pushed into a limiter.
private final class LoudMix {
    private var position = 0
    private var phase = [Double](repeating: 0, count: 7)
    private var noise: UInt64 = 0x9E3779B97F4A7C15
    private let chords: [[Double]] = [[110, 220, 277.2, 329.6], [98, 196, 246.9, 293.7],
                                      [130.8, 261.6, 329.6, 392], [87.3, 174.6, 220, 349.2]]
    private let lead: [Double] = [880, 987.8, 1108.7, 880, 740, 659.3, 740, 1318.5]

    func write(to ring: AudioRingBuffer, frames: Int) {
        var left = [Float](repeating: 0, count: frames)
        var right = left
        for frame in 0..<frames {
            let beat = Double(position) / 48_000 * 130 / 60
            let inBeat = (beat - floor(beat)) * 60 / 130
            let inHat = (beat * 4 - floor(beat * 4)) * 15 / 130
            let inSnare = ((beat + 1) / 2 - floor((beat + 1) / 2)) * 120 / 130
            // A saw-like tone: twelve harmonics is plenty to fill the picture.
            func voice(_ index: Int, _ hertz: Double) -> Double {
                phase[index] += hertz / 48_000
                var sum = 0.0
                for harmonic in 1...12 { sum += sin(2 * .pi * phase[index] * Double(harmonic)) / Double(harmonic) }
                return sum
            }
            noise = noise &* 6364136223846793005 &+ 1442695040888963407
            let white = Double(Int32(truncatingIfNeeded: noise >> 32)) / Double(Int32.max)
            let chord = chords[Int(beat / 2) % chords.count]
            var mix = 0.0, side = 0.0
            for note in 0..<4 {
                let tone = voice(note, chord[note]) * 0.16
                mix += tone
                side += note % 2 == 0 ? tone * 0.3 : -tone * 0.3
            }
            mix += voice(4, lead[Int(beat * 2) % lead.count]) * 0.16
            phase[5] += (48 + 90 * exp(-inBeat * 38)) / 48_000
            mix += 0.8 * sin(2 * .pi * phase[5]) * exp(-inBeat * 10)
            mix += white * (0.07 + 0.25 * exp(-inHat * 40) + 0.5 * exp(-inSnare * 18))
            left[frame] = Float(tanh((mix + side) * 1.4) * 0.9)
            right[frame] = Float(tanh((mix - side) * 1.4) * 0.9)
            position += 1
        }
        ring.write(left: left, right: right, count: frames)
    }
}
