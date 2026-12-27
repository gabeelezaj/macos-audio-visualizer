import Accelerate
import Foundation

/// One frame of analysis, sized and scaled for direct consumption by the shaders.
struct AudioFrame {
    var spectrum: [Float]        // mono, `bandCount` log-spaced bands, 0...1
    var spectrumLeft: [Float]
    var spectrumRight: [Float]
    var waveformLeft: [Float]    // `waveformCount` samples, -1...1, aligned to the previous frame
    var waveformRight: [Float]
    var level: Float             // smoothed loudness, 0...1
    var bass: Float
    var mid: Float
    var treble: Float
    var beat: Float              // 1 on the transient, decaying afterwards
    var beatPhase: Float         // increments by 1 per detected beat
    var tempoPhase: Float        // continuous, advances one per beat at the tracked tempo
    var bpm: Float               // 0 until a tempo is established
    var tempoConfidence: Float   // 0...1
    var stereoWidth: Float       // 0 = mono, 1+ = wide
    var balance: Float           // -1 hard left ... +1 hard right
    var isSilent: Bool
    /// Bit-exact zero for several seconds — the signature of a missing capture grant.
    var isDigitalSilence: Bool
    var isIdle: Bool             // silence, with the idle animation driving the visuals

    static func empty(bands: Int, waveform: Int) -> AudioFrame {
        AudioFrame(spectrum: .init(repeating: 0, count: bands),
                   spectrumLeft: .init(repeating: 0, count: bands),
                   spectrumRight: .init(repeating: 0, count: bands),
                   waveformLeft: .init(repeating: 0, count: waveform),
                   waveformRight: .init(repeating: 0, count: waveform),
                   level: 0, bass: 0, mid: 0, treble: 0, beat: 0, beatPhase: 0,
                   tempoPhase: 0, bpm: 0, tempoConfidence: 0,
                   stereoWidth: 0, balance: 0,
                   isSilent: true, isDigitalSilence: false, isIdle: false)
    }
}

/// Windowing, FFT scratch and magnitudes for a single channel.
private final class ChannelProcessor {
    let samples: UnsafeMutablePointer<Float>
    private var windowed: [Float]
    private var realPart: [Float]
    private var imagPart: [Float]
    private(set) var magnitudes: [Float]
    private let size: Int
    private let halfSize: Int

    init(size: Int) {
        self.size = size
        halfSize = size / 2
        samples = .allocate(capacity: size)
        samples.initialize(repeating: 0, count: size)
        windowed = .init(repeating: 0, count: size)
        realPart = .init(repeating: 0, count: halfSize)
        imagPart = .init(repeating: 0, count: halfSize)
        magnitudes = .init(repeating: 0, count: halfSize)
    }

    deinit {
        samples.deinitialize(count: size)
        samples.deallocate()
    }

    /// Takes the newest samples from the end of a longer buffer.
    func loadTail(of source: UnsafeMutablePointer<Float>, count: Int) {
        samples.update(from: source + (count - size), count: size)
    }

    func transform(window: [Float], fft: vDSP.FFT<DSPSplitComplex>) {
        let input = UnsafeBufferPointer(start: samples, count: size)
        window.withUnsafeBufferPointer { windowBuffer in
            windowed.withUnsafeMutableBufferPointer { output in
                vDSP_vmul(input.baseAddress!, 1, windowBuffer.baseAddress!, 1,
                          output.baseAddress!, 1, vDSP_Length(size))
            }
        }
        windowed.withUnsafeBufferPointer { input in
            realPart.withUnsafeMutableBufferPointer { real in
                imagPart.withUnsafeMutableBufferPointer { imaginary in
                    var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                    input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complex in
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(halfSize))
                    }
                    fft.forward(input: split, output: &split)
                    magnitudes.withUnsafeMutableBufferPointer { output in
                        vDSP_zvabs(&split, 1, output.baseAddress!, 1, vDSP_Length(halfSize))
                    }
                }
            }
        }
        vDSP.multiply(1 / Float(size), magnitudes, result: &magnitudes)
    }
}

/// Turns raw stereo samples into the handful of numbers a visualizer actually wants.
///
/// The chain is: Hann window → two real FFTs per channel (long for bass detail, short
/// for treble that lands on time) → magnitude → per-octave pink tilt → log-spaced bands → auto gain → asymmetric (fast-attack, slow-release)
/// smoothing. Auto gain is what keeps a quiet acoustic track as lively as a loud one.
final class SpectrumAnalyzer {
    static let bandCount = 128
    static let waveformCount = 512

    private struct BandRange {
        var lower: Int
        var upper: Int
        /// Fractional FFT bin at the band's centre, for bands narrower than one bin.
        var centreBin: Float
        var isNarrow: Bool
        var shortLower: Int
        var shortUpper: Int
        /// 0 = long window only, 1 = short window only.
        var shortMix: Float
        var tilt: Float
    }

    private let fftSize = 4096
    private let halfSize: Int
    private let fft: vDSP.FFT<DSPSplitComplex>
    private let leftChannel: ChannelProcessor
    private let rightChannel: ChannelProcessor

    // A 4096-sample window resolves bass but is 85 ms long, which smears a hi-hat
    // across several frames. Highs are read from this much shorter one instead.
    private let shortSize = 1024
    private let shortFFT: vDSP.FFT<DSPSplitComplex>
    private let shortLeft: ChannelProcessor
    private let shortRight: ChannelProcessor
    private let shortWindow: [Float]
    private var shortMono: [Float]

    private var sampleRate: Float = 48_000
    private var window: [Float]
    private var monoMagnitudes: [Float]
    private var monoSamples: [Float]

    private var smoothedBands: [Float]
    private var smoothedLeft: [Float]
    private var smoothedRight: [Float]
    private var displayBands: [Float]
    private var displayLeft: [Float]
    private var displayRight: [Float]
    private var bandRanges: [BandRange] = []
    private var waveformLeft: [Float]
    private var waveformRight: [Float]

    // Auto gain
    private var gain: Float = 1
    private var peakEnvelope: Float = 0.2

    // Band envelopes
    private var bassEnv: Float = 0
    private var midEnv: Float = 0
    private var trebleEnv: Float = 0
    private var levelEnv: Float = 0
    private var widthEnv: Float = 0
    private var balanceEnv: Float = 0

    // Onset detection
    private var previousMagnitudes: [Float]
    private var fluxReference: Float = 0
    private var fluxMean: Float = 0
    private var fluxVariance: Float = 0
    private var analysisTime: Float = 0
    private var timeSinceBeat: Float = 9
    private var beatPulse: Float = 0
    private var beatPhase: Float = 0
    private var silentTime: Float = 0
    private var digitalSilenceTime: Float = 0
    private var framesSeen = -1
    private var stalledTime: Float = 0
    /// Whether anything but bit-exact silence has ever arrived. Once it has, macOS is
    /// clearly letting us listen.
    private(set) var hasHeardAudio = false

    // Tempo tracking
    private static let envelopeRate: Float = 100
    private var onsetEnvelope = [Float](repeating: 0, count: 1024)
    private var envelopeIndex = 0
    private var envelopeFilled = 0
    private var envelopeClock: Float = 0
    private var envelopeSteps = 0
    private var previousOnset: Float = 0
    private var previousShort: [Float] = []
    private var shortReference: Float = 0
    private var timeSinceEstimate: Float = 0
    private var tempoTarget: Float = 0
    private var disagreements = 0
    private var beatPeriod: Float = 0
    private var tempoPhase: Float = 0
    private var tempoConfidence: Float = 0

    private var idleTime: Float = 0
    private var idleBlend: Float = 0

    /// 0.5 (tame) ... 2.0 (hot). Scales everything the shaders react to.
    var sensitivity: Float = 1.0
    /// 0 (instant, twitchy) ... 1 (glassy smooth).
    var smoothing: Float = 0.5
    /// Keeps the visuals gently moving when nothing is playing.
    var idleAnimation = true

    init(sampleRate: Double = 48_000) {
        halfSize = fftSize / 2
        guard let fft = vDSP.FFT(log2n: 12, radix: .radix2, ofType: DSPSplitComplex.self) else {
            fatalError("Could not create FFT setup")
        }
        guard let shortFFT = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self) else {
            fatalError("Could not create short FFT setup")
        }
        self.fft = fft
        self.shortFFT = shortFFT
        shortLeft = ChannelProcessor(size: shortSize)
        shortRight = ChannelProcessor(size: shortSize)
        shortWindow = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                  count: shortSize, isHalfWindow: false)
        shortMono = .init(repeating: 0, count: shortSize / 2)
        leftChannel = ChannelProcessor(size: fftSize)
        rightChannel = ChannelProcessor(size: fftSize)
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                             count: fftSize, isHalfWindow: false)
        monoMagnitudes = .init(repeating: 0, count: halfSize)
        monoSamples = .init(repeating: 0, count: fftSize)
        previousMagnitudes = .init(repeating: 0, count: halfSize)
        smoothedBands = .init(repeating: 0, count: Self.bandCount)
        smoothedLeft = .init(repeating: 0, count: Self.bandCount)
        smoothedRight = .init(repeating: 0, count: Self.bandCount)
        displayBands = .init(repeating: 0, count: Self.bandCount)
        displayLeft = .init(repeating: 0, count: Self.bandCount)
        displayRight = .init(repeating: 0, count: Self.bandCount)
        waveformLeft = .init(repeating: 0, count: Self.waveformCount)
        waveformRight = .init(repeating: 0, count: Self.waveformCount)
        updateSampleRate(sampleRate)
    }

    func updateSampleRate(_ rate: Double) {
        let newRate = Float(max(8_000, rate))
        guard newRate != sampleRate || bandRanges.isEmpty else { return }
        sampleRate = newRate
        buildBandRanges()
    }

    /// Splits 25 Hz – 18 kHz into perceptually even (log-spaced) buckets and
    /// precomputes each bucket's pink-noise tilt so highs aren't perpetually dim.
    private func buildBandRanges() {
        let minHz: Float = 25
        let maxHz: Float = min(18_000, sampleRate * 0.45)
        let binWidth = sampleRate / Float(fftSize)
        bandRanges = (0..<Self.bandCount).map { index in
            let t0 = Float(index) / Float(Self.bandCount)
            let t1 = Float(index + 1) / Float(Self.bandCount)
            let f0 = minHz * pow(maxHz / minHz, t0)
            let f1 = minHz * pow(maxHz / minHz, t1)
            let lower = max(1, Int(f0 / binWidth))
            let upper = max(lower + 1, min(halfSize - 1, Int(f1 / binWidth) + 1))
            let shortWidth = sampleRate / Float(shortSize)
            let shortLower = max(1, Int(f0 / shortWidth))
            let shortUpper = max(shortLower + 1, min(shortSize / 2 - 1, Int(f1 / shortWidth) + 1))
            let centre = sqrt(f0 * f1)
            let tilt = min(20, max(-6, 3.2 * log2(centre / 180)))   // dB
            // Crossfade between the two windows over the octave above 900 Hz.
            let mix = min(1, max(0, log2(centre / 900)))
            return BandRange(lower: lower, upper: upper, centreBin: centre / binWidth,
                             isNarrow: f1 - f0 < binWidth * 1.5,
                             shortLower: shortLower, shortUpper: shortUpper,
                             shortMix: mix, tilt: tilt)
        }
    }

    private func binRange(_ lowHz: Float, _ highHz: Float) -> Range<Int> {
        let binWidth = sampleRate / Float(fftSize)
        let lower = max(1, Int(lowHz / binWidth))
        let upper = max(lower + 1, min(halfSize, Int(highHz / binWidth)))
        return lower..<upper
    }

    // MARK: - Per-frame analysis

    /// - Parameter deltaTime: seconds since the previous call. Every envelope below
    ///   is expressed as a time constant, so the visualization behaves identically
    ///   at 60 Hz and on a 120 Hz ProMotion display.
    func analyze(ring: AudioRingBuffer, deltaTime: Float) -> AudioFrame {
        let dt = min(0.1, max(1.0 / 240, deltaTime))
        analysisTime += dt

        let written = ring.readLatest(left: leftChannel.samples, right: rightChannel.samples, count: fftSize)
        // When the output device stops, so do the callbacks, leaving the last notes in the
        // ring. Reading them forever would freeze the picture mid-song. The longest device
        // buffers last under 0.1 s, so a longer gap means nothing is playing.
        stalledTime = written == framesSeen ? stalledTime + dt : 0
        framesSeen = written
        if stalledTime > 0.25 {
            leftChannel.samples.update(repeating: 0, count: fftSize)
            rightChannel.samples.update(repeating: 0, count: fftSize)
        }

        let leftBuffer = UnsafeBufferPointer(start: leftChannel.samples, count: fftSize)
        let rightBuffer = UnsafeBufferPointer(start: rightChannel.samples, count: fftSize)

        // Mid/side tells us the stereo image; mid is also what we analyse for level.
        var midRMS: Float = 0
        var sideRMS: Float = 0
        var leftRMS: Float = 0
        var rightRMS: Float = 0
        for i in 0..<fftSize {
            let l = leftBuffer[i]
            let r = rightBuffer[i]
            let mid = (l + r) * 0.5
            let side = (l - r) * 0.5
            monoSamples[i] = mid
            midRMS += mid * mid
            sideRMS += side * side
            leftRMS += l * l
            rightRMS += r * r
        }
        let inverseCount = 1 / Float(fftSize)
        midRMS = sqrt(midRMS * inverseCount)
        sideRMS = sqrt(sideRMS * inverseCount)
        leftRMS = sqrt(leftRMS * inverseCount)
        rightRMS = sqrt(rightRMS * inverseCount)

        let rms = max(midRMS, sideRMS)      // a fully anti-phase signal isn't silence
        silentTime = rms < 2e-5 ? silentTime + dt : 0
        let isSilent = silentTime > 1.5

        let isDigitallySilent = leftRMS == 0 && rightRMS == 0
        digitalSilenceTime = isDigitallySilent ? digitalSilenceTime + dt : 0
        if !isDigitallySilent { hasHeardAudio = true }

        leftChannel.transform(window: window, fft: fft)
        rightChannel.transform(window: window, fft: fft)
        for bin in 0..<halfSize {
            monoMagnitudes[bin] = (leftChannel.magnitudes[bin] + rightChannel.magnitudes[bin]) * 0.5
        }

        shortLeft.loadTail(of: leftChannel.samples, count: fftSize)
        shortRight.loadTail(of: rightChannel.samples, count: fftSize)
        shortLeft.transform(window: shortWindow, fft: shortFFT)
        shortRight.transform(window: shortWindow, fft: shortFFT)
        for bin in 0..<(shortSize / 2) {
            shortMono[bin] = (shortLeft.magnitudes[bin] + shortRight.magnitudes[bin]) * 0.5
        }

        // --- Display bands ---------------------------------------------------
        // Even at the twitchy end these stay slow enough that fast drums don't strobe.
        let attack = coefficient(tau: 0.026 + 0.023 * smoothing, dt: dt)
        let release = coefficient(tau: 0.150 + 0.21 * smoothing, dt: dt)
        var loudestBand: Float = 0

        for (index, range) in bandRanges.enumerated() {
            let mono = bandValue(monoMagnitudes, shortMono, range)
            loudestBand = max(loudestBand, mono)
            smoothedBands[index] = follow(smoothedBands[index], min(1.4, mono * gain * sensitivity),
                                          attack: attack, release: release)
            smoothedLeft[index] = follow(smoothedLeft[index],
                                         min(1.4, bandValue(leftChannel.magnitudes, shortLeft.magnitudes, range) * gain * sensitivity),
                                         attack: attack, release: release)
            smoothedRight[index] = follow(smoothedRight[index],
                                          min(1.4, bandValue(rightChannel.magnitudes, shortRight.magnitudes, range) * gain * sensitivity),
                                          attack: attack, release: release)
        }

        // --- Auto gain -------------------------------------------------------
        // Chase the loudest band upward quickly, drift back down over ~2.5 s so
        // quiet passages open up without the whole scene pumping.
        peakEnvelope = loudestBand > peakEnvelope
            ? peakEnvelope + (loudestBand - peakEnvelope) * coefficient(tau: 0.09, dt: dt)
            : peakEnvelope + (loudestBand - peakEnvelope) * coefficient(tau: 2.5, dt: dt)
        let targetGain = isSilent ? 1 : min(4.5, max(0.7, 0.92 / max(peakEnvelope, 0.16)))
        gain += (targetGain - gain) * coefficient(tau: 0.5, dt: dt)

        // --- Bands -----------------------------------------------------------
        let bassRaw = energy(of: monoMagnitudes, in: binRange(25, 160), floor: -70, ceiling: -14)
        let midRaw = energy(of: monoMagnitudes, in: binRange(160, 2_000), floor: -74, ceiling: -18)
        // The same sound reads 6 dB hotter per bin in a window a quarter as long.
        let shortWidth = sampleRate / Float(shortSize)
        let trebleBins = Int(2_000 / shortWidth)..<min(shortSize / 2, Int(12_000 / shortWidth))
        let trebleRaw = energy(of: shortMono, in: trebleBins, floor: -78, ceiling: -20)
        // Typical music sits near -18 dBFS RMS; this puts that around 0.6 and
        // leaves genuine peaks room to reach 1.0 instead of pinning there.
        let levelRaw = min(1.2, sqrt(rms * 2.4))

        bassEnv = envelope(bassEnv, bassRaw * gain * sensitivity, attackTau: 0.018, releaseTau: 0.13, dt: dt)
        midEnv = envelope(midEnv, midRaw * gain * sensitivity, attackTau: 0.022, releaseTau: 0.11, dt: dt)
        trebleEnv = envelope(trebleEnv, trebleRaw * gain * sensitivity, attackTau: 0.015, releaseTau: 0.075, dt: dt)
        levelEnv = envelope(levelEnv, levelRaw * gain * sensitivity, attackTau: 0.030, releaseTau: 0.20, dt: dt)

        // --- Stereo image ----------------------------------------------------
        let widthRaw = min(1.5, sideRMS / (midRMS + 1e-6))
        let balanceRaw = (rightRMS - leftRMS) / (rightRMS + leftRMS + 1e-6)
        widthEnv += (widthRaw - widthEnv) * coefficient(tau: 0.35, dt: dt)
        balanceEnv += (balanceRaw - balanceEnv) * coefficient(tau: 0.35, dt: dt)

        let onset = spectralFlux(in: binRange(25, 220), dt: dt)
        detectBeat(onset: onset, isSilent: isSilent, dt: dt)
        // Kicks carry most of the pulse, but hats and snares settle which one it is.
        trackTempo(onset: min(3, onset) + 0.5 * min(3, highFlux(dt: dt)), isSilent: isSilent, dt: dt)
        blurBands()
        buildWaveform(dt: dt, left: leftBuffer, right: rightBuffer)

        var frame = AudioFrame(spectrum: displayBands,
                               spectrumLeft: displayLeft,
                               spectrumRight: displayRight,
                               waveformLeft: waveformLeft,
                               waveformRight: waveformRight,
                               level: min(1.3, levelEnv),
                               bass: min(1.3, bassEnv),
                               mid: min(1.3, midEnv),
                               treble: min(1.3, trebleEnv),
                               beat: beatPulse,
                               beatPhase: beatPhase,
                               tempoPhase: tempoPhase,
                               bpm: beatPeriod > 0 ? 60 / beatPeriod : 0,
                               tempoConfidence: tempoConfidence,
                               stereoWidth: max(0, widthEnv),
                               balance: max(-1, min(1, balanceEnv)),
                               isSilent: isSilent,
                               isDigitalSilence: digitalSilenceTime > 2.5,
                               isIdle: false)

        // Ease in and out of the idle motion; cutting between the two is a visible jump.
        let wantsIdle = isSilent && idleAnimation
        idleBlend += ((wantsIdle ? 1 : 0) - idleBlend) * coefficient(tau: wantsIdle ? 0.8 : 0.08, dt: dt)
        if idleBlend > 0.002 {
            applyIdleAnimation(to: &frame, amount: idleBlend, dt: dt)
        } else {
            idleTime = 0
        }
        frame.isIdle = wantsIdle
        return frame
    }

    private func bandValue(_ long: [Float], _ short: [Float], _ range: BandRange) -> Float {
        var decibels: Float = 0
        if range.shortMix < 1 {
            // In the deep bass several bands share one FFT bin. Interpolating between
            // bins gives a smooth curve where picking a bin would draw a staircase.
            let value: Float
            if range.isNarrow {
                let bin = min(halfSize - 2, max(1, Int(range.centreBin)))
                let fraction = min(1, max(0, range.centreBin - Float(bin)))
                value = long[bin] + (long[bin + 1] - long[bin]) * fraction
            } else {
                value = blendedPeak(long, range.lower, range.upper)
            }
            decibels += 20 * log10(value + 1e-9) * (1 - range.shortMix)
        }
        if range.shortMix > 0 {
            // Tones read the same in both windows and noise reads 6 dB hotter in the
            // short one; music is a mix, so split the difference.
            let value = blendedPeak(short, range.shortLower, range.shortUpper)
            decibels += (20 * log10(value + 1e-9) - 3) * range.shortMix
        }
        return min(1.6, max(0, (decibels + range.tilt + 78) / 66))   // -78 dBFS ... -12 dBFS
    }

    /// Peak keeps transients punchy, mean keeps the shape stable.
    private func blendedPeak(_ magnitudes: [Float], _ lower: Int, _ upper: Int) -> Float {
        var peak: Float = 0
        var sum: Float = 0
        for bin in lower..<upper {
            peak = max(peak, magnitudes[bin])
            sum += magnitudes[bin]
        }
        return peak * 0.7 + (sum / Float(upper - lower)) * 0.3
    }

    private func follow(_ current: Float, _ target: Float, attack: Float, release: Float) -> Float {
        target > current ? current + (target - current) * attack
                         : current + (target - current) * release
    }

    private func energy(of magnitudes: [Float], in range: Range<Int>, floor: Float, ceiling: Float) -> Float {
        guard !range.isEmpty else { return 0 }
        var sum: Float = 0
        for bin in range { sum += magnitudes[bin] * magnitudes[bin] }
        let mean = sqrt(sum / Float(range.count))
        let decibels = 20 * log10(mean + 1e-9)
        return min(1.5, max(0, (decibels - floor) / (ceiling - floor)))
    }

    /// Per-step weight for an exponential filter with time constant `tau`.
    private func coefficient(tau: Float, dt: Float) -> Float {
        1 - exp(-dt / max(tau, 1e-4))
    }

    private func envelope(_ current: Float, _ target: Float,
                          attackTau: Float, releaseTau: Float, dt: Float) -> Float {
        let clamped = max(0, target)
        let tau = clamped > current ? attackTau : releaseTau
        return current + (clamped - current) * coefficient(tau: tau, dt: dt)
    }

    /// Blurs neighbouring bands together.
    ///
    /// Bin-to-bin jitter is inherent to an FFT, and any shader that maps frequency
    /// across space turns that jitter into a hard zigzag — a spiky flower edge, a
    /// combed horizon. Smoothing once here fixes every visualization at the source.
    private func blurBands() {
        blur(smoothedBands, into: &displayBands)
        blur(smoothedLeft, into: &displayLeft)
        blur(smoothedRight, into: &displayRight)
    }

    private func blur(_ source: [Float], into destination: inout [Float]) {
        let kernel: [Float] = [0.08, 0.22, 0.40, 0.22, 0.08]
        let count = source.count
        for index in 0..<count {
            var sum: Float = 0
            for (offset, weight) in kernel.enumerated() {
                sum += source[min(count - 1, max(0, index + offset - 2))] * weight
            }
            destination[index] = sum
        }
    }

    // MARK: - Onset and tempo

    /// Rise in low-frequency content since the last frame, relative to how loud
    /// that region has been running.
    ///
    /// Plain energy thresholding fails on material with a sustained bass note: the
    /// note keeps the average high, so the kick on top of it barely stands out.
    /// Flux only counts bins that *grew*, which is what an onset actually is, and
    /// normalising by the running level makes the threshold volume-independent.
    private func spectralFlux(in range: Range<Int>, dt: Float) -> Float {
        var rise: Float = 0
        var total: Float = 0
        for bin in range {
            let magnitude = monoMagnitudes[bin]
            rise += max(0, magnitude - previousMagnitudes[bin])
            total += magnitude
            previousMagnitudes[bin] = magnitude
        }
        fluxReference += (total - fluxReference) * coefficient(tau: 1.5, dt: dt)
        // How much new material enters the analysis window scales with the hop, so
        // raw flux shrinks as the frame rate climbs. Normalise to a 60 Hz hop to
        // keep one threshold valid on both 60 Hz and 120 Hz displays.
        return rise / (fluxReference + 1e-7) * ((1.0 / 60.0) / dt)
    }

    /// The same measure for everything above 1.5 kHz, read from the short window.
    private func highFlux(dt: Float) -> Float {
        if previousShort.isEmpty { previousShort = shortMono }
        var rise: Float = 0
        var total: Float = 0
        for bin in Int(1_500 / (sampleRate / Float(shortSize)))..<(shortSize / 2) {
            rise += max(0, shortMono[bin] - previousShort[bin])
            total += shortMono[bin]
            previousShort[bin] = shortMono[bin]
        }
        shortReference += (total - shortReference) * coefficient(tau: 1.5, dt: dt)
        return rise / (shortReference + 1e-6) * ((1.0 / 60.0) / dt)
    }

    private func detectBeat(onset: Float, isSilent: Bool, dt: Float) {
        let threshold = fluxMean * (1.30 + min(0.9, fluxVariance * 9)) + 0.02

        timeSinceBeat += dt
        // Hold off until the running statistics mean something, or the first frames
        // (mean still at zero) all read as onsets.
        let settled = analysisTime > 0.5
        if settled, !isSilent, onset > threshold, onset > 0.05, timeSinceBeat > 0.12 {
            beatPulse = 1
            beatPhase += 1
            timeSinceBeat = 0
        } else {
            beatPulse *= exp(-dt / 0.10)
        }

        // Update after the test so a transient never contributes to the threshold
        // it is being measured against.
        let weight = coefficient(tau: 0.9, dt: dt)
        fluxMean += (onset - fluxMean) * weight
        let deviation = onset - fluxMean
        fluxVariance += (deviation * deviation - fluxVariance) * weight
    }

    /// Records onset strength on a fixed 100 Hz grid, whatever the display rate is.
    private func recordOnsetEnvelope(_ onset: Float, dt: Float) {
        let start = envelopeClock
        envelopeClock += dt * Self.envelopeRate
        while envelopeClock >= 1 {
            // Interpolate between the last two frames at the grid point's exact time.
            let step = dt * Self.envelopeRate
            let fraction = step > 0 ? min(1, max(0, (1 - start + Float(envelopeSteps)) / step)) : 1
            onsetEnvelope[envelopeIndex] = previousOnset + (onset - previousOnset) * fraction
            envelopeIndex = (envelopeIndex + 1) % onsetEnvelope.count
            envelopeFilled = min(onsetEnvelope.count, envelopeFilled + 1)
            envelopeClock -= 1
            envelopeSteps += 1
        }
        envelopeSteps = 0
        previousOnset = onset
    }

    /// Finds the beat period by autocorrelating the last ~10 s of onset strength.
    ///
    /// Timing the gap between successive hits only works when every hit is a beat; a
    /// kick on 1, 2-and and 3 has no two equal gaps in a row, yet the bar still
    /// repeats exactly. Autocorrelation sees that repetition. Scoring each candidate
    /// at its multiples too rewards periods the whole bar agrees with.
    private func estimateTempo() {
        let count = envelopeFilled
        guard count >= 450 else { return }
        let start = (envelopeIndex - count + onsetEnvelope.count) % onsetEnvelope.count
        var signal = (0..<count).map { min(4, onsetEnvelope[(start + $0) % onsetEnvelope.count]) }
        let mean = vDSP.mean(signal)
        vDSP.add(-mean, signal, result: &signal)
        // A light blur tolerates the few milliseconds a hit can move between frames.
        let sharp = signal
        for i in 2..<(count - 2) {
            signal[i] = sharp[i] * 0.4 + (sharp[i - 1] + sharp[i + 1]) * 0.2
                + (sharp[i - 2] + sharp[i + 2]) * 0.1
        }

        let maximumLag = min(420, count - 100)
        var correlation = [Float](repeating: 0, count: maximumLag + 1)
        signal.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for lag in 0...maximumLag {
                var sum: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &sum, vDSP_Length(count - lag))
                correlation[lag] = sum / Float(count - lag)
            }
        }
        guard correlation[0] > 1e-6 else { return }
        vDSP.multiply(1 / correlation[0], correlation, result: &correlation)

        func correlationAt(_ lag: Float) -> Float {
            let index = Int(lag)
            guard index + 1 <= maximumLag else { return 0 }
            return correlation[index] + (correlation[index + 1] - correlation[index]) * (lag - Float(index))
        }
        var bestScore: Float = -1
        var bestLag: Float = 0
        var lag: Float = 31                      // 194 BPM
        while lag <= 100 {                       // 60 BPM
            var score: Float = 0
            var weight: Float = 0
            for multiple in 1...4 where lag * Float(multiple) < Float(maximumLag) {
                // Later multiples pin the period down more precisely than the first.
                let w: Float = multiple == 1 ? 1 : (multiple == 3 ? 0.4 : 0.8)
                score += correlationAt(lag * Float(multiple)) * w
                weight += w
            }
            // People tap octave-ambiguous music near 120 BPM; lean the same way.
            let octaves = log2(60 * Self.envelopeRate / lag / 120)
            score = score / weight * exp(-0.5 * octaves * octaves / 0.8)
            if score > bestScore { bestScore = score; bestLag = lag }
            lag += 0.1
        }

        let candidate = bestLag / Self.envelopeRate
        tempoTarget = min(1, max(0, (bestScore - 0.14) / 0.22))
        guard tempoTarget > 0.4 else { return }
        if beatPeriod <= 0 {
            beatPeriod = candidate
        } else if abs(candidate - beatPeriod) < beatPeriod * 0.05 {
            beatPeriod += (candidate - beatPeriod) * 0.4
            disagreements = 0
        } else {
            // One odd estimate during a fill shouldn't move the readout; a run should.
            disagreements += 1
            if disagreements >= 4 { beatPeriod = candidate; disagreements = 0 }
        }
    }

    private func trackTempo(onset: Float, isSilent: Bool, dt: Float) {
        if isSilent {
            envelopeFilled = 0
            tempoTarget = 0
            beatPeriod = 0
        } else {
            recordOnsetEnvelope(onset, dt: dt)
            timeSinceEstimate += dt
            if timeSinceEstimate > 0.5 { timeSinceEstimate = 0; estimateTempo() }
        }
        tempoConfidence += (tempoTarget - tempoConfidence) * coefficient(tau: 1.0, dt: dt)

        guard beatPeriod > 0 else { return }
        tempoPhase += dt / beatPeriod
        // Nudge the phase toward the nearest whole beat when one actually lands, so
        // shaders get a continuous tempo-locked value. Off-beat hits don't count.
        if beatPulse == 1 {
            let error = tempoPhase.rounded() - tempoPhase
            if abs(error) < 0.22 { tempoPhase += error * 0.3 }
        }
    }

    // MARK: - Waveform

    /// Picks the stretch of audio that best continues the trace already on screen.
    ///
    /// Triggering on the first zero crossing isn't enough for music: a chord crosses
    /// zero many times per cycle, so each frame would lock onto a different one, and
    /// smoothing between misaligned frames cancels the wave down to a flat line.
    private func buildWaveform(dt: Float,
                               left: UnsafeBufferPointer<Float>,
                               right: UnsafeBufferPointer<Float>) {
        let span = Self.waveformCount * 2
        let newest = fftSize - span
        // Far enough back to hold a whole cycle of a 47 Hz bass note.
        let oldest = newest - 1024

        func similarity(at origin: Int) -> Float {
            var product: Float = 0
            var energy: Float = 1e-9
            for index in stride(from: 0, to: Self.waveformCount, by: 4) {
                let sample = monoSamples[origin + index * 2]
                product += sample * (waveformLeft[index] + waveformRight[index])
                energy += sample * sample
            }
            return product / sqrt(energy)
        }
        var origin = newest
        var best = similarity(at: newest)
        for candidate in stride(from: newest - 8, through: oldest, by: -8) {
            let score = similarity(at: candidate)
            if score > best { best = score; origin = candidate }
        }
        let coarse = origin
        for candidate in max(oldest, coarse - 7)...min(newest, coarse + 7) {
            let score = similarity(at: candidate)
            if score > best { best = score; origin = candidate }
        }

        var peak: Float = 1e-4
        for index in 0..<span { peak = max(peak, abs(monoSamples[origin + index])) }
        // Turning the volume down shouldn't flatten the trace, but hiss shouldn't fill it.
        let scale = 0.85 / peak * min(1, peak / 0.004) * min(1.4, 0.35 + levelEnv)
        // Slow enough that a snare bends the trace instead of replacing it: redrawing the
        // whole string every frame looks like flicker.
        let smoothingWeight = coefficient(tau: 0.050, dt: dt)

        for index in 0..<Self.waveformCount {
            let offset = origin + index * 2
            let leftValue = (left[offset] + left[offset + 1]) * 0.5 * scale
            let rightValue = (right[offset] + right[offset + 1]) * 0.5 * scale
            waveformLeft[index] += (max(-1, min(1, leftValue)) - waveformLeft[index]) * smoothingWeight
            waveformRight[index] += (max(-1, min(1, rightValue)) - waveformRight[index]) * smoothingWeight
        }
    }

    // MARK: - Idle

    /// Keeps the scene breathing when nothing is playing.
    ///
    /// A frozen visualizer looks broken; a slowly drifting one looks like it is
    /// waiting. The values stay well below what real audio produces so there is no
    /// mistaking one for the other.
    private func applyIdleAnimation(to frame: inout AudioFrame, amount: Float, dt: Float) {
        idleTime += dt
        let t = idleTime
        let breathe = 0.5 + 0.5 * sin(t * 0.55)
        let slow = 0.5 + 0.5 * sin(t * 0.23 + 1.1)
        func blend(_ value: inout Float, _ idle: Float) { value += (idle - value) * amount }

        blend(&frame.level, 0.10 + 0.12 * breathe)
        blend(&frame.bass, 0.08 + 0.14 * slow)
        blend(&frame.mid, 0.07 + 0.10 * (0.5 + 0.5 * sin(t * 0.41 + 2.3)))
        blend(&frame.treble, 0.04 + 0.06 * (0.5 + 0.5 * sin(t * 0.67 + 4.1)))
        blend(&frame.beat, max(0, 0.35 * sin(t * 0.9)) * 0.5)
        blend(&frame.stereoWidth, 0.3 + 0.2 * slow)
        // Advance the real phase counters rather than substituting others, so shaders
        // that rotate by them never jump when the music comes back.
        beatPhase += dt * 0.35 * amount
        tempoPhase += dt * 0.35 * amount
        frame.beatPhase = beatPhase
        frame.tempoPhase = tempoPhase

        for index in 0..<frame.spectrum.count {
            let position = Float(index) / Float(frame.spectrum.count)
            let shape = exp(-position * 2.6) * (0.55 + 0.45 * sin(t * 0.7 + position * 9))
            let value = max(0, 0.26 * shape * (0.6 + 0.4 * breathe))
            blend(&frame.spectrum[index], value)
            blend(&frame.spectrumLeft[index], value * (0.85 + 0.15 * sin(t * 0.5)))
            blend(&frame.spectrumRight[index], value * (0.85 + 0.15 * cos(t * 0.5)))
        }
        for index in 0..<frame.waveformLeft.count {
            let position = Float(index) / Float(frame.waveformLeft.count)
            let value = 0.16 * sin(position * .pi * 4 + t * 1.3) * (0.5 + 0.5 * breathe)
            blend(&frame.waveformLeft[index], value)
            blend(&frame.waveformRight[index], value * 0.85 + 0.05 * sin(position * .pi * 6 - t))
        }
    }
}
