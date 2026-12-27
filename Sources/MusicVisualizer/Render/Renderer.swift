import Foundation
import Metal
import MetalKit
import simd

/// Must match `struct Uniforms` in Shaders.metal exactly (24 floats, then 4 float4s).
struct Uniforms {
    var resolution = SIMD2<Float>(1, 1)
    var time: Float = 0
    var dt: Float = 1.0 / 60
    var level: Float = 0
    var bass: Float = 0
    var mid: Float = 0
    var treble: Float = 0
    var beat: Float = 0
    var beatPhase: Float = 0
    var tempoPhase: Float = 0
    var bpm: Float = 0
    var road: Float = 0
    var trail: Float = 0
    var hue: Float = 0
    var edrScale: Float = 1
    var aspect: Float = 1
    var stereoWidth: Float = 0
    var balance: Float = 0
    var idle: Float = 0
    var spectrogramCursor: Float = 0
    var tempoConfidence: Float = 0
    var travel: Float = 0
    var padding: Float = 0
    var palette = (SIMD4<Float>(repeating: 0), SIMD4<Float>(repeating: 0),
                   SIMD4<Float>(repeating: 0), SIMD4<Float>(repeating: 0))
}

/// Must match `struct CompositeUniforms` in Shaders.metal (8 floats).
private struct CompositeUniforms {
    var decay: Float = 0
    var zoom: Float = 0
    var edrScale: Float = 1
    var time: Float = 0
    var grain: Float = 0.010
    /// 0 = outgoing scene only, 1 = incoming scene only. Drives mode crossfades.
    var transition: Float = 1
    var glow: Float = 0
    var padding: Float = 0
}

enum RenderQuality: Int, CaseIterable, Identifiable, Codable {
    case automatic, full, balanced, performance

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .automatic: "Auto"
        case .full: "Full"
        case .balanced: "Balanced"
        case .performance: "Performance"
        }
    }

    /// Fraction of the drawable the visualization is rendered at before upscaling.
    /// Nil means `QualityGovernor` decides from measured GPU time.
    var fixedScale: Float? {
        switch self {
        case .automatic: nil
        case .full: 1.0
        case .balanced: 0.75
        case .performance: 0.55
        }
    }
}

enum RendererError: LocalizedError {
    case noDevice
    case missingShaderSource
    case shaderCompilation(String)
    case missingFunction(String)

    var errorDescription: String? {
        switch self {
        case .noDevice: "This Mac has no Metal-capable GPU."
        case .missingShaderSource: "Shaders.metal is missing from the app bundle."
        case .shaderCompilation(let message): "Shader compilation failed:\n\(message)"
        case .missingFunction(let name): "Shader function '\(name)' was not found."
        }
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    /// Waterfall history: 512 rows at a fixed 60 per second, so the scroll speed
    /// doesn't depend on the display's refresh rate.
    static let spectrogramRows = 512
    static let spectrogramRate = 60.0
    /// Three per waveform sample, so the vectorscope trace bends smoothly. Must match the shader.
    static let traceSegments = 1536
    static let particleCount = 120_000
    private static let framesInFlight = 3
    private static let bloomLevels = 5

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let library: MTLLibrary
    private let vertexFunction: MTLFunction

    /// Filled from a background queue by `warmUp`, read on the main thread.
    private var scenePipelines: [VisualMode: MTLRenderPipelineState] = [:]
    private let pipelineLock = NSLock()
    private let trailPipeline: MTLRenderPipelineState
    private let presentPipeline: MTLRenderPipelineState
    private let copyPipeline: MTLRenderPipelineState
    private let bloomDownPipeline: MTLRenderPipelineState
    private let bloomUpPipeline: MTLRenderPipelineState
    private let limiterPipeline: MTLRenderPipelineState
    private let stereoTracePipeline: MTLRenderPipelineState
    private let particleStreakPipeline: MTLRenderPipelineState
    private let particleUpdatePipeline: MTLComputePipelineState

    private var sceneTextures: [MTLTexture] = []      // [current, outgoing]
    private var historyTextures: [MTLTexture] = []
    private var bloomTextures: [MTLTexture] = []
    /// One pixel each, read and written alternately: the flash limiter's memory.
    private let limiterTextures: [MTLTexture]
    private var limiterIndex = 0
    private var limiterIsBlank = true
    private var historyIndex = 0
    /// Trails from before a resize, waiting to be copied into the new targets.
    private var carriedHistory: MTLTexture?
    /// New textures hold whatever was in that memory before; the first trails start black.
    private var historyIsBlank = true
    private var renderSize = CGSize(width: 1, height: 1)
    private var drawableSize = CGSize(width: 1, height: 1)

    /// One set of data textures per in-flight frame: the CPU must never overwrite a
    /// texture the GPU is still reading.
    private let spectrumTextures: [MTLTexture]
    private let waveTextures: [MTLTexture]
    private let inFlight = DispatchSemaphore(value: Renderer.framesInFlight)
    private var frameSlot = 0
    private var curve = CurveRow()

    private let spectrogramTexture: MTLTexture
    private var spectrogramRow = 0
    private var spectrogramClock = 0.0
    /// Allocated the first time Flow is shown.
    private var particleBuffer: MTLBuffer?

    private var uniforms = Uniforms()
    private var lastFrameTime = CACurrentMediaTime()

    // Motion that depends on the music is integrated, never computed as time x level:
    // that product lurches further with every kick the longer the app has been open.
    private var elapsed = 0.0
    private var travel = 0.0
    /// Where the color shift is in its swing, and how much of it is applied.
    private var shiftPhase: Float = 0
    private var shiftAmount: Float = 0
    private var easedBeatPhase: Float = 0
    private var lastBeatPhase: Float = 0
    private var paletteStops = Palette.all[0].stops
    private var easedTrail: Float = 0
    private var beatLight = BeatLight()

    // MARK: - Settings (written from the UI thread)
    var mode: VisualMode = .aurora {
        didSet { beginTransition(from: oldValue) }
    }
    var palette: Palette = Palette.all[0]
    var trail: Float = 0.2
    var glow: Float = 0.5
    /// 0 keeps the palette still, 1 lets it swing.
    var colorDrift: Float = 1
    var edrEnabled = true
    var isPaused = false
    var quality: RenderQuality = .automatic {
        didSet {
            guard quality != oldValue else { return }
            governor.reset()
            allocateTargets(size: drawableSize)
        }
    }
    private var governor = QualityGovernor()

    /// Crossfade state: which mode is fading out, and how far along we are.
    private var outgoingMode: VisualMode?
    private var transition: Float = 1
    private let transitionDuration: Float = 0.8

    /// Supplies the latest analysis for a given frame duration, once per displayed frame.
    var frameProvider: ((Float) -> AudioFrame)?
    /// For measuring: `VISUALIZER_STATS=1` prints the frame rate twice a second.
    private static let printsFrameRate = ProcessInfo.processInfo.environment["VISUALIZER_STATS"] != nil
    private var frameCounter = 0
    private var frameRateClock = CACurrentMediaTime()

    // MARK: - Setup

    init(device: MTLDevice, shaderSource: String, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw RendererError.noDevice }
        commandQueue = queue

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: shaderSource, options: nil)
        } catch {
            throw RendererError.shaderCompilation(error.localizedDescription)
        }
        self.library = library
        func function(_ name: String) throws -> MTLFunction {
            guard let function = library.makeFunction(name: name) else {
                throw RendererError.missingFunction(name)
            }
            return function
        }
        let fullscreen = try function("fullscreen_vertex")
        vertexFunction = fullscreen

        func pipeline(_ fragment: String, vertex: MTLFunction? = nil,
                      format: MTLPixelFormat = .rgba16Float, additive: Bool = false) throws -> MTLRenderPipelineState {
            try Self.makePipeline(device: device, label: fragment, vertex: vertex ?? fullscreen,
                                  fragment: function(fragment), format: format, additive: additive)
        }
        trailPipeline = try pipeline("trail_fragment")
        presentPipeline = try pipeline("present_fragment", format: pixelFormat)
        copyPipeline = try pipeline("copy_fragment")
        bloomDownPipeline = try pipeline("bloom_down_fragment")
        bloomUpPipeline = try pipeline("bloom_up_fragment", additive: true)
        limiterPipeline = try pipeline("limiter_fragment")
        stereoTracePipeline = try pipeline("stereo_trace_fragment",
                                           vertex: function("stereo_trace_vertex"), additive: true)
        particleStreakPipeline = try pipeline("flow_streak_fragment",
                                             vertex: function("flow_vertex"), additive: true)
        particleUpdatePipeline = try device.makeComputePipelineState(function: function("flow_update"))

        // Every data texture carries left in .r and right in .g.
        func dataTexture(_ width: Int, _ height: Int) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg32Float, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RendererError.noDevice }
            return texture
        }
        spectrumTextures = try (0..<Self.framesInFlight).map { _ in try dataTexture(SpectrumAnalyzer.bandCount * CurveRow.detail, 1) }
        waveTextures = try (0..<Self.framesInFlight).map { _ in try dataTexture(SpectrumAnalyzer.waveformCount * CurveRow.detail, 1) }
        limiterTextures = try (0..<2).map { _ in
            guard let texture = Self.makeTarget(device, 1, 1) else { throw RendererError.noDevice }
            return texture
        }
        spectrogramTexture = try dataTexture(SpectrumAnalyzer.bandCount * CurveRow.detail, Self.spectrogramRows)

        super.init()

        // Not `precondition`: release builds are compiled with -Ounchecked, which drops those.
        guard MemoryLayout<Uniforms>.stride == 160, MemoryLayout<CompositeUniforms>.stride == 32 else {
            throw RendererError.shaderCompilation("The uniforms no longer match the layout in Shaders.metal.")
        }
        clearSpectrogram()
        _ = try scenePipeline(for: mode)
    }

    private static func makePipeline(device: MTLDevice, label: String, vertex: MTLFunction,
                                     fragment: MTLFunction, format: MTLPixelFormat,
                                     additive: Bool) throws -> MTLRenderPipelineState {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = label
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = format
        if additive {
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .one
        }
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Pipelines are built on first use so switching modes never stalls startup.
    private func scenePipeline(for mode: VisualMode) throws -> MTLRenderPipelineState {
        if let existing = pipelineLock.withLock({ scenePipelines[mode] }) { return existing }
        guard let fragment = library.makeFunction(name: mode.fragmentFunction) else {
            throw RendererError.missingFunction(mode.fragmentFunction)
        }
        let state = try Self.makePipeline(device: device, label: mode.fragmentFunction,
                                          vertex: vertexFunction, fragment: fragment,
                                          format: .rgba16Float, additive: false)
        pipelineLock.withLock { scenePipelines[mode] = state }
        return state
    }

    /// Compiles every mode ahead of time so the first switch is glitch-free.
    func warmUp() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for mode in VisualMode.allCases { _ = try? self?.scenePipeline(for: mode) }
        }
    }

    private func beginTransition(from previous: VisualMode) {
        guard previous != mode else { return }
        // Switching again mid-dissolve has to continue from what's on screen, or it jumps.
        if transition < 1, let fading = outgoingMode {
            if fading == mode {                 // straight back: run the same dissolve in reverse
                outgoingMode = previous
                transition = 1 - transition
                return
            }
            if transition < 0.5 { transition = 0; return }      // still mostly the older picture
        }
        outgoingMode = previous
        transition = 0
    }

    // MARK: - Render targets

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        governor.reset()
        allocateTargets(size: size)
    }

    private var renderScale: Float { quality.fixedScale ?? governor.scale }

    private func allocateTargets(size: CGSize) {
        drawableSize = size
        let width = max(1, Int((size.width * CGFloat(renderScale)).rounded()))
        let height = max(1, Int((size.height * CGFloat(renderScale)).rounded()))
        if sceneTextures.count == 2, Int(renderSize.width) == width, Int(renderSize.height) == height { return }
        renderSize = CGSize(width: width, height: height)
        // Resizing can happen several times between frames. Only the first of those still has
        // a picture in it; the rest were never drawn to.
        if historyTextures.count == 2, carriedHistory == nil, !historyIsBlank {
            carriedHistory = historyTextures[historyIndex]
        }

        func target(_ width: Int, _ height: Int) -> MTLTexture? { Self.makeTarget(device, width, height) }
        sceneTextures = (0..<2).compactMap { _ in target(width, height) }
        historyTextures = (0..<2).compactMap { _ in target(width, height) }
        bloomTextures = (1...Self.bloomLevels).compactMap { target(width >> $0, height >> $0) }
        historyIndex = 0
        historyIsBlank = true
    }

    private static func makeTarget(_ device: MTLDevice, _ width: Int, _ height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: max(1, width), height: max(1, height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    // MARK: - Frame

    func draw(in view: MTKView) {
        guard !isPaused, view.drawableSize.width >= 1, view.drawableSize.height >= 1 else { return }
        if view.drawableSize != drawableSize || sceneTextures.isEmpty { allocateTargets(size: view.drawableSize) }

        let now = CACurrentMediaTime()
        let interval = now - lastFrameTime
        let delta = min(0.1, interval)
        lastFrameTime = now

        let screen = view.window?.screen
        let headroom = Float(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        let audio = frameProvider?(Float(delta)) ?? .empty(bands: SpectrumAnalyzer.bandCount,
                                                          waveform: SpectrumAnalyzer.waveformCount)
        inFlight.wait()
        guard let drawable = view.currentDrawable,
              let descriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              encodeFrame(audio, delta: delta, headroom: headroom,
                          commandBuffer: commandBuffer, output: descriptor) else {
            inFlight.signal()
            return
        }
        reportFrameRate(now: now)

        let displayInterval = 1 / Double(max(60, min(view.preferredFramesPerSecond, screen?.maximumFramesPerSecond ?? 60)))
        commandBuffer.addCompletedHandler { [weak self, inFlight] buffer in
            inFlight.signal()
            let gpuTime = buffer.gpuEndTime - buffer.gpuStartTime
            DispatchQueue.main.async { self?.recordGPUTime(gpuTime, interval: interval, displayInterval: displayInterval) }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func recordGPUTime(_ time: Double, interval: Double, displayInterval: Double) {
        guard quality == .automatic, transition >= 1 else { return }
        if governor.record(gpuTime: time, interval: interval, displayInterval: displayInterval) {
            allocateTargets(size: drawableSize)
        }
    }

    /// Everything between "here is some audio" and "the output texture is full".
    private func encodeFrame(_ audio: AudioFrame, delta: Double, headroom: Float,
                             commandBuffer: MTLCommandBuffer,
                             output: MTLRenderPassDescriptor) -> Bool {
        guard sceneTextures.count == 2, historyTextures.count == 2,
              bloomTextures.count == Self.bloomLevels else { return false }

        frameSlot = (frameSlot + 1) % Self.framesInFlight
        upload(audio, delta: delta)
        updateUniforms(audio: audio, delta: delta, headroom: headroom)

        if transition < 1 {
            transition = min(1, transition + Float(delta) / transitionDuration)
            if transition >= 1 { outgoingMode = nil }
        }

        // Trails are tuned at 60 fps; raising to the elapsed share of a 60 Hz frame
        // makes them last equally long at any refresh rate.
        let steps = Float(delta * 60)
        // Eased, so leaving a mode with long trails doesn't cut them off mid-dissolve.
        easedTrail += (trail - easedTrail) * (1 - exp(-Float(delta) / 0.2))
        let trail = easedTrail
        var composite = CompositeUniforms(decay: pow(pow(max(0, trail), 0.6) * 0.95, steps),
                                          zoom: 0.004 * trail * steps,
                                          edrScale: uniforms.edrScale, time: uniforms.time,
                                          transition: smoothstep(transition), glow: glow * 0.9)

        if mode.overlay == .particles || outgoingMode?.overlay == .particles {
            updateParticles(commandBuffer)
        }

        if let source = carriedHistory {
            carriedHistory = nil
            fullscreenPass(commandBuffer, into: historyTextures[historyIndex], pipeline: copyPipeline) {
                $0.setFragmentTexture(source, index: 0)
            }
        } else if historyIsBlank {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = historyTextures[historyIndex]
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        }
        historyIsBlank = false

        // Pass 1 — the visualization(s). During a mode change both run, and the
        // trail pass blends them, so a switch dissolves instead of cutting.
        renderScene(mode, into: sceneTextures[0], commandBuffer: commandBuffer)
        if let outgoingMode {
            renderScene(outgoingMode, into: sceneTextures[1], commandBuffer: commandBuffer)
        }

        // Pass 2 — blend the (possibly crossfading) scene with the previous frame.
        let previousHistory = historyTextures[historyIndex]
        historyIndex = 1 - historyIndex
        let picture = historyTextures[historyIndex]
        fullscreenPass(commandBuffer, into: picture, pipeline: trailPipeline) {
            $0.setFragmentBytes(&composite, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
            $0.setFragmentTexture(self.sceneTextures[0], index: 0)
            $0.setFragmentTexture(previousHistory, index: 1)
            $0.setFragmentTexture(self.outgoingMode == nil ? self.sceneTextures[0] : self.sceneTextures[1], index: 2)
        }

        // Pass 3 — glow. The trails feed it but it never feeds back into them, or the
        // picture would brighten itself to white.
        renderBloom(from: picture, addsGlow: glow > 0.001, commandBuffer: commandBuffer)

        // Pass 4 — flash limiter.
        var weight: Float = limiterIsBlank ? 1 : 1 - exp(-Float(delta) / 0.5)
        limiterIsBlank = false
        let remembered = limiterTextures[limiterIndex]
        limiterIndex = 1 - limiterIndex
        let limiter = limiterTextures[limiterIndex]
        fullscreenPass(commandBuffer, into: limiter, pipeline: limiterPipeline) {
            $0.setFragmentBytes(&weight, length: MemoryLayout<Float>.size, index: 0)
            $0.setFragmentTexture(self.bloomTextures[Self.bloomLevels - 1], index: 0)
            $0.setFragmentTexture(remembered, index: 1)
        }

        // Pass 5 — tone map, upscale if we rendered below native, and present.
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: output) else { return false }
        encoder.setRenderPipelineState(presentPipeline)
        encoder.setFragmentBytes(&composite, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
        encoder.setFragmentTexture(picture, index: 0)
        encoder.setFragmentTexture(bloomTextures[0], index: 1)
        encoder.setFragmentTexture(limiter, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func fullscreenPass(_ commandBuffer: MTLCommandBuffer, into texture: MTLTexture,
                                pipeline: MTLRenderPipelineState, load: MTLLoadAction = .dontCare,
                                configure: (MTLRenderCommandEncoder) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = load
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        configure(encoder)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private func renderBloom(from picture: MTLTexture, addsGlow: Bool, commandBuffer: MTLCommandBuffer) {
        var source = picture
        for (level, texture) in bloomTextures.enumerated() {
            var threshold: Float = level == 0 ? 0.55 : 0
            fullscreenPass(commandBuffer, into: texture, pipeline: bloomDownPipeline) {
                $0.setFragmentBytes(&threshold, length: MemoryLayout<Float>.size, index: 0)
                $0.setFragmentTexture(source, index: 0)
            }
            source = texture
        }
        guard addsGlow else { return }          // the limiter only needs the shrunken picture
        for level in stride(from: bloomTextures.count - 1, to: 0, by: -1) {
            fullscreenPass(commandBuffer, into: bloomTextures[level - 1],
                           pipeline: bloomUpPipeline, load: .load) {
                $0.setFragmentTexture(self.bloomTextures[level], index: 0)
            }
        }
    }

    private func updateParticles(_ commandBuffer: MTLCommandBuffer) {
        if particleBuffer == nil {
            // Shared buffers start zeroed, which the kernel reads as "not born yet".
            particleBuffer = device.makeBuffer(length: Self.particleCount * 32, options: .storageModeShared)
        }
        guard let particleBuffer, let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(particleUpdatePipeline)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setBuffer(particleBuffer, offset: 0, index: 1)
        encoder.setTexture(spectrumTextures[frameSlot], index: 0)
        encoder.dispatchThreads(
            MTLSize(width: Self.particleCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: particleUpdatePipeline.threadExecutionWidth, height: 1, depth: 1))
        encoder.endEncoding()
    }

    private func renderScene(_ mode: VisualMode, into texture: MTLTexture,
                             commandBuffer: MTLCommandBuffer) {
        guard let scenePipeline = try? scenePipeline(for: mode) else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        encoder.setRenderPipelineState(scenePipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(spectrumTextures[frameSlot], index: 0)
        encoder.setFragmentTexture(waveTextures[frameSlot], index: 1)
        encoder.setFragmentTexture(spectrogramTexture, index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        switch mode.overlay {
        case .none:
            break
        case .stereoTrace:
            encoder.setRenderPipelineState(stereoTracePipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setVertexTexture(waveTextures[frameSlot], index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: Self.traceSegments)
        case .particles:
            guard let particleBuffer else { break }
            encoder.setRenderPipelineState(particleStreakPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setVertexBuffer(particleBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: Self.particleCount)
        }
        encoder.endEncoding()
    }

    private func updateUniforms(audio: AudioFrame, delta: Double, headroom: Float) {
        let width = Float(renderSize.width)
        let height = Float(renderSize.height)
        let dt = Float(delta)

        elapsed += delta
        travel += delta * Double(0.42 + audio.bass)
        // Each beat turns the scene a notch; ease into it so it reads as a push.
        easedBeatPhase += (audio.beatPhase - easedBeatPhase) * (1 - exp(-dt / 0.06))
        // Swing back and forth across the vivid middle of the palette. Going all the way
        // round would pass through its near-black and near-white ends.
        shiftPhase = fract(shiftPhase + dt / 45 + max(0, audio.beatPhase - lastBeatPhase) * 0.004)
        shiftAmount += (colorDrift - shiftAmount) * (1 - exp(-dt / 0.6))
        lastBeatPhase = audio.beatPhase
        let ease = 1 - exp(-dt / 0.30)
        for index in 0..<4 { paletteStops[index] += (palette.stops[index] - paletteStops[index]) * ease }

        uniforms.resolution = SIMD2(width, height)
        uniforms.aspect = max(0.1, width / max(height, 1))
        uniforms.time = Float(elapsed)
        uniforms.dt = dt
        uniforms.travel = Float(travel)
        // Wrapped while still a Double. After a few hours `travel` is too large for a Float
        // to move smoothly, and the lines nearest the viewer would judder.
        uniforms.road = Float((travel * 1.5).truncatingRemainder(dividingBy: 1))
        uniforms.level = audio.level
        uniforms.bass = audio.bass
        uniforms.mid = audio.mid
        uniforms.treble = audio.treble
        uniforms.beat = beatLight.follow(audio.beat, dt: dt)
        uniforms.beatPhase = easedBeatPhase
        uniforms.tempoPhase = audio.tempoPhase
        uniforms.bpm = audio.bpm
        uniforms.trail = trail
        uniforms.stereoWidth = audio.stereoWidth
        uniforms.balance = audio.balance
        uniforms.idle = audio.isIdle ? 1 : 0
        uniforms.tempoConfidence = audio.tempoConfidence
        // Sits between the last two rows, so the scroll is smooth at any frame rate.
        uniforms.spectrogramCursor = Float((Double(spectrogramRow) - 0.5 + spectrogramClock)
                                           / Double(Self.spectrogramRows))
        uniforms.hue = shiftAmount * (0.06 + 0.09 * sin(shiftPhase * 2 * .pi))
        // Twice ordinary white is plenty for a highlight. Beyond that, every thin bright line
        // that moves reads as a flash.
        uniforms.edrScale = edrEnabled ? min(2, max(1, headroom)) : 1
        uniforms.palette = (paletteStops[0], paletteStops[1], paletteStops[2], paletteStops[3])
    }

    private func upload(_ audio: AudioFrame, delta: Double) {
        func write(_ left: [Float], _ right: [Float], to texture: MTLTexture, row: Int) {
            let width = curve.draw(left, right)
            curve.points.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, row, width, 1), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!,
                                bytesPerRow: width * MemoryLayout<SIMD2<Float>>.stride)
            }
        }
        write(audio.waveformLeft, audio.waveformRight, to: waveTextures[frameSlot], row: 0)
        write(audio.spectrumLeft, audio.spectrumRight, to: spectrumTextures[frameSlot], row: 0)

        spectrogramClock += delta * Self.spectrogramRate
        while spectrogramClock >= 1 {
            spectrogramClock -= 1
            spectrogramRow = (spectrogramRow + 1) % Self.spectrogramRows
            write(audio.spectrumLeft, audio.spectrumRight, to: spectrogramTexture, row: spectrogramRow)
        }
    }

    /// New textures hold whatever was in that memory before; history must start silent.
    private func clearSpectrogram() {
        let width = spectrogramTexture.width
        let zeros = [SIMD2<Float>](repeating: .zero, count: width * Self.spectrogramRows)
        zeros.withUnsafeBytes { bytes in
            spectrogramTexture.replace(
                region: MTLRegionMake2D(0, 0, width, Self.spectrogramRows),
                mipmapLevel: 0, withBytes: bytes.baseAddress!,
                bytesPerRow: width * MemoryLayout<SIMD2<Float>>.stride)
        }
    }

    private func reportFrameRate(now: CFTimeInterval) {
        frameCounter += 1
        let interval = now - frameRateClock
        if interval >= 0.5 {
            if Self.printsFrameRate {
                print(String(format: "%.1f fps, %.0f%% resolution", Double(frameCounter) / interval, renderScale * 100))
                fflush(stdout)
            }
            frameCounter = 0
            frameRateClock = now
        }
    }

    // MARK: - Offscreen

    /// Renders one frame without a window and waits for it. Used by `--render`.
    /// Returns the GPU time in seconds.
    func renderOffscreen(_ audio: AudioFrame, delta: Double, headroom: Float = 1,
                         into texture: MTLTexture) -> Double {
        allocateTargets(size: CGSize(width: texture.width, height: texture.height))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              encodeFrame(audio, delta: delta, headroom: headroom,
                          commandBuffer: commandBuffer, output: pass) else { return 0 }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { print("GPU error: \(error.localizedDescription)") }
        return commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
    }

    /// Ends any crossfade and drops the trails, so a test render starts clean.
    func finishTransition() {
        outgoingMode = nil
        transition = 1
        easedTrail = trail
        historyIsBlank = true
        limiterIsBlank = true
        sceneTextures = []
        historyTextures = []
        carriedHistory = nil
    }
}

/// Redraws a row of values as a finer, smooth curve (a cubic B-spline).
///
/// The shaders join neighbouring values with straight lines, which shows as corners
/// wherever sound is drawn as an outline. Rounding the row once here, instead of at every
/// pixel, costs the GPU nothing.
struct CurveRow {
    /// Points drawn for each value that came in.
    static let detail = 4

    /// Left in .x, right in .y.
    private(set) var points: [SIMD2<Float>] = []

    private static let weights: [SIMD4<Float>] = (0..<detail).map { step in
        let f = ((Float(step) + 0.5) / Float(detail) + 0.5).truncatingRemainder(dividingBy: 1), g = 1 - f
        return SIMD4(g * g * g, 4 - 6 * f * f + 3 * f * f * f, 4 - 6 * g * g + 3 * g * g * g, f * f * f) / 6
    }

    /// Returns how many points were drawn.
    mutating func draw(_ left: [Float], _ right: [Float]) -> Int {
        let count = min(left.count, right.count), width = count * Self.detail
        if points.count < width { points = .init(repeating: .zero, count: width) }
        func value(_ index: Int) -> SIMD2<Float> {
            let index = min(max(index, 0), count - 1)
            return SIMD2(left[index], right[index])
        }
        for index in 0..<count {
            for step in 0..<Self.detail {
                // Points in the first half of a value's span lean on the value before it.
                let base = step < Self.detail / 2 ? index - 1 : index
                let weight = Self.weights[step]
                let before = value(base - 1) * weight.x + value(base) * weight.y
                points[index * Self.detail + step] = before + value(base + 1) * weight.z + value(base + 2) * weight.w
            }
        }
        return width
    }
}

/// Turns detected beats into light that swells instead of strobing.
///
/// The detector's pulse goes from nothing to full in one frame, up to eight times a
/// second. As light that is a strobe, so hits in quick succession are played down and
/// each one takes a few frames to arrive.
struct BeatLight {
    private var last: Float = 0
    private var sinceHit: Float = 1
    private var strength: Float = 1
    private var value: Float = 0

    mutating func follow(_ beat: Float, dt: Float) -> Float {
        sinceHit += dt
        if beat > last + 0.3 {
            strength = min(1, sinceHit / 0.45)
            sinceHit = 0
        }
        last = beat
        let target = beat * strength
        value += (target - value) * (1 - exp(-dt / (target > value ? 0.040 : 0.16)))
        return value
    }
}

/// Picks the render scale for `Auto` by noticing when the GPU can't keep up, not by
/// guessing which screen sizes are "too big" — that depends on the Mac and the mode.
///
/// GPU time alone is misleading: under light load the GPU lowers its clock, so easy
/// frames take nearly as long as hard ones. It is only overloaded when it is busy for
/// the whole interval between frames *and* those frames arrive late.
struct QualityGovernor {
    private static let steps: [Float] = [1, 0.85, 0.7, 0.55]
    private var step = 0
    private var averageTime = 0.0
    private var averageInterval = 0.0
    private var samples = 0
    /// Frames to wait before trying a sharper step again; doubles after each failure.
    private var patience = 600
    private var justSharpened = false

    var scale: Float { Self.steps[step] }

    mutating func reset() { self = QualityGovernor() }

    /// Feeds in one frame: how long the GPU worked, how long since the previous frame,
    /// and the shortest interval the display allows. Returns true when the scale changed.
    mutating func record(gpuTime: Double, interval: Double, displayInterval: Double) -> Bool {
        // Long gaps are the window being moved or uncovered, not a slow GPU.
        guard gpuTime > 0, interval > 0, interval < 0.25 else { return false }
        samples += 1
        let weight = samples == 1 ? 1 : 0.05
        averageTime += (gpuTime - averageTime) * weight
        averageInterval += (interval - averageInterval) * weight
        guard samples >= 90 else { return false }

        let isLate = averageInterval > displayInterval * 1.12
        let isSaturated = averageTime > averageInterval * 0.92
        if isLate, isSaturated {
            guard step < Self.steps.count - 1 else { return false }
            if justSharpened { patience = min(patience * 2, 40_000) }
            step += 1
            samples = 0
            justSharpened = false
            return true
        }
        if step > 0, !isSaturated, samples >= patience {
            step -= 1
            samples = 0
            justSharpened = true
            return true
        }
        return false
    }
}

private func fract(_ value: Float) -> Float { value - floor(value) }
private func smoothstep(_ t: Float) -> Float {
    let x = max(0, min(1, t))
    return x * x * (3 - 2 * x)
}
