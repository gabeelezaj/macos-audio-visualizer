import AppKit
import Combine
import CoreAudio
import Foundation
import QuartzCore

/// The numbers that change many times a second.
///
/// Kept apart from the engine so that a moving level meter only redraws the meter,
/// not every control in the window.
@MainActor
final class LiveReadings: ObservableObject {
    @Published fileprivate(set) var level: Float = 0
    @Published fileprivate(set) var stereoWidth: Float = 0
    @Published fileprivate(set) var bpm: Float = 0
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
    /// What a key press just did, for when the controls that would show it are hidden.
    @Published private(set) var notice: String?
    let readings = LiveReadings()

    @Published var source: Source = .entireSystem {
        didSet { if source != oldValue { start() } }
    }
    @Published var mode: VisualMode = .aurora {
        didSet {
            guard mode != oldValue else { return }
            renderer?.mode = mode
            applyLook()
            restartAutoCycle()          // a visualization just picked gets its full turn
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
    /// 0 is calm, 1 is punchy.
    @Published var motion: Float = 0.5 { didSet { applyMotion(); save() } }
    /// 0 is crisp, 1 is dreamy.
    @Published var softness: Float = 0.5 { didSet { applyLook(); save() } }
    @Published var shiftsColors = true { didSet { renderer?.colorDrift = shiftsColors ? 1 : 0; save() } }
    @Published var edrEnabled = true { didSet { renderer?.edrEnabled = edrEnabled; save() } }
    @Published var quality: RenderQuality = .automatic { didSet { renderer?.quality = quality; save() } }
    @Published var idleAnimation = true { didSet { analyzer.idleAnimation = idleAnimation; save() } }
    @Published var showsTrackTitles = true { didSet { save() } }
    /// Whether the settings row is open. Remembered between launches.
    @Published var showsSettings = false { didSet { save() } }
    /// Seconds between automatic mode changes; 0 is off, see also `cycleOnTrackChange`.
    @Published var autoCycleInterval: Double = 0 {
        didSet {
            if autoCycleInterval != 0 { preferredAutoCycle = autoCycleInterval }
            restartAutoCycle()
            save()
        }
    }
    /// What the `A` key turns back on.
    private var preferredAutoCycle = 30.0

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
    private var isRefreshingApps = false
    private var meterTimer: Timer?
    private var autoCycleTimer: Timer?
    private var announcementTimer: Timer?
    private var noticeTimer: Timer?
    private var autoCycleCount = 0
    /// When an automatic switch came due; it then waits briefly for a beat to land on.
    private var switchDueSince: Date?
    private var permissionHintDismissed = false
    /// The single app being captured, as last seen; nil while following everything.
    private var followed: AudioApp?
    private var displayAwakeToken: NSObjectProtocol?
    var keepsDisplayAwake: Bool { displayAwakeToken != nil }
    private var lastFrameTime = 0.0
    private var lastFrame = AudioFrame.empty(bands: SpectrumAnalyzer.bandCount,
                                             waveform: SpectrumAnalyzer.waveformCount)

    private var isLoading = false
    /// Nil for tools and tests, which must not touch the user's settings.
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        load()
        applyMotion()
        analyzer.idleAnimation = idleAnimation

        tap.onDeviceChange = { [weak self] in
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
        nowPlaying.onAccessDenied = { [weak self] in
            // The answer can arrive after album colors were switched off again.
            if let self, self.usesAlbumColors { self.artworkDenied = true }
        }
    }

    func attach(renderer: Renderer) {
        self.renderer = renderer
        renderer.mode = mode
        renderer.finishTransition()        // open on the saved mode, not a dissolve into it
        renderer.palette = palette
        applyLook()
        renderer.colorDrift = shiftsColors ? 1 : 0
        renderer.edrEnabled = edrEnabled
        renderer.quality = quality
        renderer.frameProvider = { [weak self] deltaTime in
            self?.nextFrame(deltaTime: deltaTime)
                ?? .empty(bands: SpectrumAnalyzer.bandCount, waveform: SpectrumAnalyzer.waveformCount)
        }
        renderer.warmUp()
    }

    /// Called from the render loop on the main thread, once per displayed frame.
    nonisolated func nextFrame(deltaTime: Float) -> AudioFrame {
        MainActor.assumeIsolated {
            show(analyzer.analyze(ring: tap.ring, deltaTime: deltaTime), at: CACurrentMediaTime())
            if let due = switchDueSince, lastFrame.beat == 1 || Date().timeIntervalSince(due) > 2 {
                switchDueSince = nil
                performAutoSwitch()
            }
            return lastFrame
        }
    }

    /// Records the frame on screen, which is what the readouts describe.
    func show(_ frame: AudioFrame, at time: Double) {
        lastFrame = frame
        lastFrameTime = time
    }

    // MARK: - Capture control

    /// Starts capturing, or restarts with the current source. Returns immediately.
    func start() {
        pendingRestart?.cancel()
        captureRequest += 1
        let request = captureRequest
        followed = Self.appToFollow(source: source, available: availableApps, previous: followed)
        let target: SystemAudioTap.Target = followed.map { .processes($0.objects) } ?? .entireSystem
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

    /// The app to capture for a source, or nil for the whole system.
    ///
    /// Only apps making sound are listed as available, so a paused one is followed from
    /// memory. Otherwise plugging in headphones while paused would quietly switch to
    /// capturing everything.
    static func appToFollow(source: Source, available: [AudioApp], previous: AudioApp?) -> AudioApp? {
        guard case .app(let id) = source else { return nil }
        let known = previous?.id == id ? previous : nil
        guard var app = available.first(where: { $0.id == id }) else { return known }
        // Keep helpers that have gone quiet: a browser tab that resumes is then already
        // covered, instead of interrupting the picture with a restart.
        app.objects = Set(app.objects).union(known?.objects ?? []).sorted()
        return app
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
        for timer in [appRefreshTimer, meterTimer, autoCycleTimer, announcementTimer, noticeTimer] { timer?.invalidate() }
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

    func updateReadings(now: Double = CACurrentMediaTime()) {
        // Nothing is drawn while the window is covered, minimised or on another desktop, so
        // the last frame says nothing about now. Trusting it kept the display awake for good
        // after switching away from full screen mid-song.
        guard now - lastFrameTime < 1 else { keepDisplayAwake(false); return }
        let frame = lastFrame
        if frame.isSilent != isSilent { isSilent = frame.isSilent }

        // macOS does not fail tap creation when the grant is missing — it silently
        // feeds zeros. The only way to tell that apart from "nothing is playing" is
        // to notice that some other process *is* pushing audio to the speakers. Having heard
        // anything at all settles it: a paused browser also counts as "pushing audio".
        let suspicious = status == .running && frame.isDigitalSilence && !analyzer.hasHeardAudio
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

    /// Asking Core Audio about every process takes longer than a frame lasts, so it
    /// happens in the background.
    private func refreshApps() {
        guard !isRefreshingApps else { return }
        isRefreshingApps = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let apps = AudioProcessLister.appsPlayingAudio()
            let processes = Set(AudioObjectID.allAudioProcesses())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.isRefreshingApps = false
                    self?.appsChanged(to: apps, allProcesses: processes)
                }
            }
        }
    }

    private func appsChanged(to apps: [AudioApp], allProcesses: Set<AudioObjectID>) {
        guard status != .idle else { return }       // stopped while the answer was on its way
        if apps != availableApps { availableApps = apps }

        guard case .app(let id) = source else { return }
        if let app = apps.first(where: { $0.id == id }) {
            // Browsers start a new helper per tab; follow it, or the picture goes still.
            if !Set(app.objects).isSubset(of: followed?.objects ?? []) { start() }
        } else if allProcesses.isDisjoint(with: followed?.objects ?? []) {
            // Merely paused apps stay selected. This one has quit.
            source = .entireSystem
        }
    }

    var sourceLabel: String {
        guard case .app(let id) = source else { return "All system audio" }
        return availableApps.first { $0.id == id }?.name ?? followed?.name ?? "One app"
    }

    /// Set while one app is picked, for wording that shouldn't promise the whole system.
    var followedAppName: String? {
        if case .app = source { sourceLabel } else { nil }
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

    // MARK: - Announcements

    /// Confirms a key press for a moment. Shown only while the controls are hidden.
    func announce(_ text: String) {
        notice = text
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.notice = nil }
        }
    }

    var autoCycleDescription: String {
        switch autoCycleInterval {
        case 0: "Auto-switch off"
        case Self.cycleOnTrackChange: "Auto-switch with each new song"
        case 60: "Auto-switch every minute"
        case let seconds where seconds > 60: "Auto-switch every \(Int(seconds / 60)) minutes"
        default: "Auto-switch every \(Int(autoCycleInterval)) seconds"
        }
    }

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

    // MARK: - Look and feel

    /// One slider moves two things that only make sense together: how far the picture
    /// jumps, and how quickly it settles.
    private func applyMotion() {
        analyzer.sensitivity = exp2((motion - 0.5) * 1.5)          // 0.6x ... 1.7x
        analyzer.smoothing = 0.5 - (motion - 0.5) * 0.9            // 0.95 ... 0.05
    }

    /// Likewise glow and trails, the two ways light lingers.
    private func applyLook() {
        renderer?.glow = softness
        renderer?.trail = mode.trail(softness: softness)
    }

    func resetSettings() {
        motion = 0.5
        softness = 0.5
        shiftsColors = true
        showsTrackTitles = true
        edrEnabled = true
        idleAnimation = true
        quality = .automatic
    }

    // MARK: - Navigation helpers

    func cycleMode(by delta: Int) {
        let all = VisualMode.allCases
        let index = ((all.firstIndex(of: mode) ?? 0) + delta + all.count) % all.count
        mode = all[index]
    }

    func randomize() {
        mode = VisualMode.allCases.filter { $0 != mode }.randomElement() ?? .aurora
        if !usesAlbumColors { paletteIndex = Palette.all.indices.filter { $0 != paletteIndex }.randomElement() ?? 0 }
    }

    /// Flips auto-cycle between off and the interval last used.
    func toggleAutoCycle() {
        autoCycleInterval = autoCycleInterval != 0 ? 0 : preferredAutoCycle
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
        defaults.set(motion, forKey: "motion")
        defaults.set(softness, forKey: "softness")
        defaults.set(shiftsColors, forKey: "shiftColors")
        defaults.set(edrEnabled, forKey: "edr")
        defaults.set(quality.rawValue, forKey: "quality")
        defaults.set(idleAnimation, forKey: "idleAnimation")
        defaults.set(showsTrackTitles, forKey: "trackTitles")
        defaults.set(autoCycleInterval, forKey: "autoCycle")
        defaults.set(showsSettings, forKey: "showsTuning")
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

        mode = VisualMode(saved: defaults.integer(forKey: "mode"))
        paletteIndex = min(max(0, defaults.integer(forKey: "palette")), Palette.all.count - 1)
        usesAlbumColors = bool("albumColors", false)
        // Up to version 2.0 these were five separate sliders. Carry their positions over.
        let reach = 0.5 + log2(float("sensitivity", 1, 0.4...2.2)) / 1.5
        let speed = 0.5 + (0.5 - float("smoothing", 0.5, 0...1)) / 0.9
        motion = float("motion", min(1, max(0, (reach + speed) / 2)), 0...1)
        softness = float("softness", float("glow", 0.5, 0...1), 0...1)
        shiftsColors = bool("shiftColors", float("colorDrift", 0.35, 0...1) > 0.02)
        edrEnabled = bool("edr", true)
        quality = RenderQuality(rawValue: defaults.integer(forKey: "quality")) ?? .automatic
        idleAnimation = bool("idleAnimation", true)
        showsTrackTitles = bool("trackTitles", true)
        autoCycleInterval = defaults.double(forKey: "autoCycle")
        showsSettings = bool("showsTuning", false)
    }
}
