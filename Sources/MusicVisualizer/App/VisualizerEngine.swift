import AppKit
import Combine
import CoreAudio
import Foundation

/// The numbers that change many times a second.
///
/// Kept apart from the engine so that a moving level meter only redraws the meter,
/// not every control in the window.
@MainActor
final class LiveReadings: ObservableObject {
    @Published fileprivate(set) var level: Float = 0
    @Published fileprivate(set) var stereoWidth: Float = 0
    @Published fileprivate(set) var bpm: Float = 0
    @Published fileprivate(set) var framesPerSecond: Double = 0
    @Published fileprivate(set) var renderScale: Float = 1
}

/// Owns the capture chain and every user-facing setting.
@MainActor
final class VisualizerEngine: ObservableObject {
    enum Status: Equatable {
        case idle
        case starting
        case running
        case needsPermission
        case failed(String)
    }

    enum Source: Equatable, Hashable {
        case entireSystem
        /// An `AudioApp.id`.
        case app(String)
    }

    /// `autoCycleInterval` value meaning "whenever the song changes".
    static let cycleOnTrackChange = -1.0

    // MARK: - Published state
    @Published private(set) var status: Status = .idle
    @Published private(set) var availableApps: [AudioApp] = []
    @Published private(set) var isSilent = true
    /// The tap is running but macOS is handing us digital silence while something
    /// is demonstrably playing — almost always a missing audio-recording grant.
    @Published private(set) var suspectsMissingPermission = false
    /// The song to announce; cleared a few seconds after it starts.
    @Published private(set) var announcedTrack: Track?
    /// The player refused to hand over its artwork (Privacy ▸ Automation).
    @Published private(set) var artworkDenied = false
    let readings = LiveReadings()

    @Published var source: Source = .entireSystem {
        didSet { if source != oldValue { start() } }
    }
    @Published var mode: VisualMode = .aurora {
        didSet {
            guard mode != oldValue else { return }
            renderer?.mode = mode
            isApplyingModeDefaults = true
            trail = trailByMode[mode] ?? mode.defaultTrail
            isApplyingModeDefaults = false
            save()
        }
    }
    @Published var paletteIndex: Int = 0 { didSet { applyPalette(); save() } }
    /// Takes the colors from the current album cover instead of a fixed palette.
    @Published var usesAlbumColors = false {
        didSet {
            nowPlaying.wantsArtwork = usesAlbumColors
            if !usesAlbumColors { artworkDenied = false }
            applyPalette()
            save()
        }
    }
    @Published private(set) var albumPalette: Palette?
    @Published var sensitivity: Float = 1.0 {
        didSet { analyzer.sensitivity = sensitivity; renderer?.sensitivity = sensitivity; save() }
    }
    @Published var smoothing: Float = 0.5 { didSet { analyzer.smoothing = smoothing; save() } }
    @Published var trail: Float = VisualMode.aurora.defaultTrail {
        didSet {
            renderer?.trail = trail
            guard !isApplyingModeDefaults else { return }
            trailByMode[mode] = trail
            save()
        }
    }
    @Published var glow: Float = 0.5 { didSet { renderer?.glow = glow; save() } }
    @Published var colorDrift: Float = 0.35 { didSet { renderer?.colorDrift = colorDrift; save() } }
    @Published var edrEnabled = true { didSet { renderer?.edrEnabled = edrEnabled; save() } }
    @Published var quality: RenderQuality = .automatic { didSet { renderer?.quality = quality; save() } }
    @Published var idleAnimation = true { didSet { analyzer.idleAnimation = idleAnimation; save() } }
    @Published var showsTrackTitles = true { didSet { save() } }
    /// Whether the tuning row is expanded. Persisted — someone who opens it once is
    /// usually still tuning next launch.
    @Published var showsTuning = false { didSet { save() } }
    /// Seconds between automatic mode changes; 0 is off, see also `cycleOnTrackChange`.
    @Published var autoCycleInterval: Double = 0 {
        didSet { restartAutoCycle(); save() }
    }

    /// Set by the window: readouts nobody can see aren't worth redrawing.
    var controlsVisible = true
    var isFullScreen = false

    // MARK: - Machinery
    private let tap = SystemAudioTap()
    let analyzer = SpectrumAnalyzer()
    let nowPlaying = NowPlaying()
    private(set) weak var renderer: Renderer?
    /// Serialises tap start/stop. Creating a process tap is a blocking Core Audio
    /// call that can stall for seconds — notably when another process is holding a
    /// tap open — so it must never run on the main thread, or the window never appears.
    private let controlQueue = DispatchQueue(label: "com.visualizer.tap.control")
    /// Identifies the newest start request, so a slow older one can't report over it.
    private var captureRequest = 0
    private var pendingRestart: DispatchWorkItem?
    private var appRefreshTimer: Timer?
    private var meterTimer: Timer?
    private var autoCycleTimer: Timer?
    private var announcementTimer: Timer?
    private var autoCycleCount = 0
    /// When an automatic switch came due; it then waits briefly for a beat to land on.
    private var switchDueSince: Date?
    private var permissionHintDismissed = false
    private var followedAppName = ""
    private var followedObjects: [AudioObjectID] = []
    private var displayAwakeToken: NSObjectProtocol?
    private var lastFrame = AudioFrame.empty(bands: SpectrumAnalyzer.bandCount,
                                             waveform: SpectrumAnalyzer.waveformCount)

    /// Trail lengths the user has chosen, by mode; others use the mode's own default.
    private var trailByMode: [VisualMode: Float] = [:]
    private var isApplyingModeDefaults = false
    private var isLoading = false
    /// Nil for tools and tests, which must not touch the user's settings.
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        load()
        analyzer.sensitivity = sensitivity
        analyzer.smoothing = smoothing
        analyzer.idleAnimation = idleAnimation

        tap.onDefaultDeviceChange = { [weak self] in
            // Speakers → headphones swaps the device out from under the tap.
            Task { @MainActor in self?.scheduleRestart() }
        }
        nowPlaying.onTrackChange = { [weak self] in self?.trackChanged(to: $0) }
        nowPlaying.onArtwork = { [weak self] stops in
            guard let self else { return }
            self.artworkDenied = false
            self.albumPalette = stops.map { Palette(id: Palette.albumID, name: "Album", stops: $0) }
            self.applyPalette()
        }
        nowPlaying.onAccessDenied = { [weak self] in self?.artworkDenied = true }
    }

    func attach(renderer: Renderer) {
        self.renderer = renderer
        renderer.mode = mode
        renderer.finishTransition()        // open on the saved mode, not a dissolve into it
        renderer.palette = palette
        renderer.sensitivity = sensitivity
        renderer.trail = trail
        renderer.glow = glow
        renderer.colorDrift = colorDrift
        renderer.edrEnabled = edrEnabled
        renderer.quality = quality
        renderer.frameProvider = { [weak self] deltaTime in
            self?.nextFrame(deltaTime: deltaTime)
                ?? .empty(bands: SpectrumAnalyzer.bandCount, waveform: SpectrumAnalyzer.waveformCount)
        }
        renderer.onFrameRate = { [weak self] rate, scale in
            MainActor.assumeIsolated {
                guard let self, self.controlsVisible, self.showsTuning else { return }
                self.readings.framesPerSecond = rate
                self.readings.renderScale = scale
            }
        }
        renderer.warmUp()
    }

    /// Called from the render loop on the main thread, once per displayed frame.
    nonisolated func nextFrame(deltaTime: Float) -> AudioFrame {
        MainActor.assumeIsolated {
            lastFrame = analyzer.analyze(ring: tap.ring, deltaTime: deltaTime)
            if let due = switchDueSince, lastFrame.beat == 1 || Date().timeIntervalSince(due) > 2 {
                switchDueSince = nil
                performAutoSwitch()
            }
            return lastFrame
        }
    }

    // MARK: - Capture control

    /// Starts capturing, or restarts with the current source. Returns immediately.
    func start() {
        pendingRestart?.cancel()
        captureRequest += 1
        let request = captureRequest
        let target = captureTarget()
        status = .starting
        permissionHintDismissed = false
        startTimers()
        nowPlaying.start()

        controlQueue.async { [weak self, tap] in
            let outcome: Status
            do {
                try tap.start(target: target)
                outcome = .running
            } catch AudioError.permissionDenied {
                outcome = .needsPermission
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            let sampleRate = tap.sampleRate
            DispatchQueue.main.async {
                guard let self, request == self.captureRequest else { return }
                if outcome == .running { self.analyzer.updateSampleRate(sampleRate) }
                self.status = outcome
            }
        }
    }

    private func captureTarget() -> SystemAudioTap.Target {
        guard case .app(let id) = source,
              let app = availableApps.first(where: { $0.id == id }) else { return .entireSystem }
        followedAppName = app.name
        followedObjects = app.objects
        return .processes(app.objects)
    }

    /// Plugging in headphones fires several device changes in a row; act on the last.
    private func scheduleRestart() {
        pendingRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
        pendingRestart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    func stop() {
        pendingRestart?.cancel()
        captureRequest += 1
        for timer in [appRefreshTimer, meterTimer, autoCycleTimer, announcementTimer] { timer?.invalidate() }
        keepDisplayAwake(false)
        status = .idle
        // Give the tap a moment to close cleanly, but never let a stuck one block quitting.
        let done = DispatchSemaphore(value: 0)
        controlQueue.async { [tap] in tap.stop(); done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    func openPrivacySettings(_ pane: String = "Privacy_AudioCapture") {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Periodic work

    private func startTimers() {
        refreshApps()
        guard meterTimer == nil else { return }
        // `.common` keeps both running while a menu is open or a slider is dragged.
        let refresh = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshApps() }
        }
        let meter = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReadings() }
        }
        RunLoop.main.add(refresh, forMode: .common)
        RunLoop.main.add(meter, forMode: .common)
        appRefreshTimer = refresh
        meterTimer = meter
    }

    private func updateReadings() {
        let frame = lastFrame
        if frame.isSilent != isSilent { isSilent = frame.isSilent }

        // macOS does not fail tap creation when the grant is missing — it silently
        // feeds zeros. The only way to tell that apart from "nothing is playing" is
        // to notice that some other process *is* pushing audio to the speakers.
        let suspicious = status == .running && frame.isDigitalSilence
            && !availableApps.isEmpty && source == .entireSystem
        if !suspicious { permissionHintDismissed = permissionHintDismissed && frame.isDigitalSilence }
        let suspects = suspicious && !permissionHintDismissed
        if suspects != suspectsMissingPermission { suspectsMissingPermission = suspects }

        keepDisplayAwake(isFullScreen && !frame.isSilent)

        guard controlsVisible else { return }
        // Rounded to what the readouts can show, so a still picture costs no redraw.
        let level = frame.isIdle ? 0 : (frame.level * 14).rounded() / 14
        let width = frame.isIdle ? 0 : (frame.stereoWidth * 14).rounded() / 14
        if level != readings.level { readings.level = level }
        if width != readings.stereoWidth { readings.stereoWidth = width }
        // Only surface a tempo we actually believe. Leaving takes a lower bar than
        // appearing, so the badge doesn't blink during a breakdown.
        let bar: Float = readings.bpm > 0 ? 0.35 : 0.7
        let candidate = frame.tempoConfidence > bar ? frame.bpm : 0
        if candidate == 0 ? readings.bpm != 0 : abs(candidate - readings.bpm) > 0.6 { readings.bpm = candidate }
    }

    func dismissPermissionHint() {
        permissionHintDismissed = true
        suspectsMissingPermission = false
    }

    private func refreshApps() {
        let apps = AudioProcessLister.appsPlayingAudio()
        if apps != availableApps { availableApps = apps }

        guard case .app(let id) = source else { return }
        if let app = apps.first(where: { $0.id == id }) {
            // Browsers start a new helper per tab; follow it, or the picture goes still.
            if !Set(app.objects).isSubset(of: followedObjects) { start() }
        } else if Set(AudioObjectID.allAudioProcesses()).isDisjoint(with: followedObjects) {
            // Merely paused apps stay selected. This one has quit.
            source = .entireSystem
        }
    }

    var sourceLabel: String {
        guard case .app(let id) = source else { return "All system audio" }
        return availableApps.first { $0.id == id }?.name ?? followedAppName
    }

    /// In full screen with music on, nobody is touching the mouse, so macOS would dim
    /// the display mid-song.
    private func keepDisplayAwake(_ awake: Bool) {
        if awake, displayAwakeToken == nil {
            displayAwakeToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Visualizing music in full screen")
        } else if !awake, let token = displayAwakeToken {
            ProcessInfo.processInfo.endActivity(token)
            displayAwakeToken = nil
        }
    }

    // MARK: - Songs

    private func trackChanged(to track: Track) {
        if autoCycleInterval == Self.cycleOnTrackChange { switchDueSince = Date() }
        guard showsTrackTitles else { return }
        announcedTrack = track
        announcementTimer?.invalidate()
        announcementTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.announcedTrack = nil }
        }
    }

    // MARK: - Colors

    var palette: Palette {
        if usesAlbumColors, let albumPalette { return albumPalette }
        return Palette.all[min(max(0, paletteIndex), Palette.all.count - 1)]
    }

    private func applyPalette() { renderer?.palette = palette }

    func choosePalette(_ index: Int) {
        if usesAlbumColors { usesAlbumColors = false }
        paletteIndex = index
    }

    func cyclePalette(by delta: Int = 1) {
        choosePalette((paletteIndex + delta + Palette.all.count) % Palette.all.count)
    }

    // MARK: - Navigation helpers

    func cycleMode(by delta: Int) {
        let all = VisualMode.allCases
        let index = ((all.firstIndex(of: mode) ?? 0) + delta + all.count) % all.count
        mode = all[index]
    }

    func randomize() {
        mode = VisualMode.allCases.filter { $0 != mode }.randomElement() ?? .aurora
        if !usesAlbumColors { paletteIndex = Int.random(in: 0..<Palette.all.count) }
    }

    /// Flips auto-cycle between off and a sensible default interval.
    func toggleAutoCycle() {
        autoCycleInterval = autoCycleInterval != 0 ? 0 : 30
    }

    private func restartAutoCycle() {
        autoCycleTimer?.invalidate()
        autoCycleTimer = nil
        switchDueSince = nil
        guard autoCycleInterval > 0 else { return }
        autoCycleTimer = Timer.scheduledTimer(withTimeInterval: autoCycleInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.switchDueSince = Date() }
        }
    }

    /// Random rather than sequential, so it doesn't feel like stepping through a list.
    private func performAutoSwitch() {
        mode = VisualMode.allCases.filter { $0 != mode }.randomElement() ?? mode
        autoCycleCount += 1
        if autoCycleCount % 3 == 0, !usesAlbumColors { cyclePalette() }
    }

    // MARK: - Persistence

    private func save() {
        // Loading assigns these same properties one by one. Saving then would write the
        // not-yet-loaded ones back as defaults and wipe them.
        guard !isLoading, let defaults else { return }
        defaults.set(mode.rawValue, forKey: "mode")
        defaults.set(paletteIndex, forKey: "palette")
        defaults.set(usesAlbumColors, forKey: "albumColors")
        defaults.set(sensitivity, forKey: "sensitivity")
        defaults.set(smoothing, forKey: "smoothing")
        defaults.set(Dictionary(uniqueKeysWithValues: trailByMode.map { ("\($0.key.rawValue)", Double($0.value)) }),
                     forKey: "trails")
        defaults.set(glow, forKey: "glow")
        defaults.set(colorDrift, forKey: "colorDrift")
        defaults.set(edrEnabled, forKey: "edr")
        defaults.set(quality.rawValue, forKey: "quality")
        defaults.set(idleAnimation, forKey: "idleAnimation")
        defaults.set(showsTrackTitles, forKey: "trackTitles")
        defaults.set(autoCycleInterval, forKey: "autoCycle")
        defaults.set(showsTuning, forKey: "showsTuning")
    }

    private func load() {
        guard let defaults, defaults.object(forKey: "mode") != nil else { return }
        isLoading = true
        defer { isLoading = false }

        func float(_ key: String, _ fallback: Float, _ range: ClosedRange<Float>) -> Float {
            guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
            return min(range.upperBound, max(range.lowerBound, number.floatValue))
        }
        func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }

        for (key, value) in defaults.dictionary(forKey: "trails") ?? [:] {
            guard let raw = Int(key), let mode = VisualMode(rawValue: raw),
                  let trail = (value as? NSNumber)?.floatValue else { continue }
            trailByMode[mode] = min(1, max(0, trail))
        }
        mode = VisualMode(rawValue: defaults.integer(forKey: "mode")) ?? .aurora
        isApplyingModeDefaults = true
        trail = trailByMode[mode] ?? mode.defaultTrail
        isApplyingModeDefaults = false
        paletteIndex = min(max(0, defaults.integer(forKey: "palette")), Palette.all.count - 1)
        usesAlbumColors = bool("albumColors", false)
        sensitivity = float("sensitivity", 1, 0.4...2.2)
        smoothing = float("smoothing", 0.5, 0...1)
        glow = float("glow", 0.5, 0...1)
        colorDrift = float("colorDrift", 0.35, 0...1)
        edrEnabled = bool("edr", true)
        quality = RenderQuality(rawValue: defaults.integer(forKey: "quality")) ?? .automatic
        idleAnimation = bool("idleAnimation", true)
        showsTrackTitles = bool("trackTitles", true)
        autoCycleInterval = defaults.double(forKey: "autoCycle")
        showsTuning = bool("showsTuning", false)
    }
}
