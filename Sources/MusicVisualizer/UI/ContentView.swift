import SwiftUI

struct ContentView: View {
    @ObservedObject var engine: VisualizerEngine
    @StateObject private var host = RenderHost()
    @State private var controlsVisible: Bool
    private let startsHidden: Bool
    @State private var hideWorkItem: DispatchWorkItem?
    /// The help marker being hovered. Reading one means holding the pointer still,
    /// which is exactly what the auto-hide timer waits for.
    @State private var activeHelp: ActiveHelp?

    /// Starts with the controls hidden only for `--snapshot`.
    init(engine: VisualizerEngine, activeHelp: ActiveHelp? = nil, controlsVisible: Bool = true) {
        self.engine = engine
        startsHidden = !controlsVisible
        _controlsVisible = State(initialValue: controlsVisible)
        _activeHelp = State(initialValue: activeHelp)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let renderer = host.renderer {
                MetalView(renderer: renderer)
                    .ignoresSafeArea()
                    .onAppear { engine.attach(renderer: renderer) }
            } else if let error = host.error {
                FailureView(title: "Can't start the renderer", message: error)
            }

            SongTitle(track: engine.announcedTrack, raised: controlsVisible)
            KeyNotice(text: controlsVisible ? nil : engine.notice)
            overlay
        }
        .background(WindowAccessor())
        .helpBubbles(active: $activeHelp)
        .onContinuousHover { phase in
            if case .active = phase { revealControls() }
        }
        .onAppear { if !startsHidden { revealControls() } }
        .onChange(of: activeHelp?.id) { revealControls() }
        .onChange(of: engine.showsSettings) { revealControls() }
        .onChange(of: controlsVisible) { engine.controlsVisible = controlsVisible }
        .preferredColorScheme(.dark)
    }

    // MARK: - Overlay

    @ViewBuilder
    private var overlay: some View {
        VStack(spacing: 0) {
            TopBar(engine: engine)
                .padding(.horizontal, 18)
                .padding(.top, 30)          // clear of the traffic lights
            Spacer(minLength: 0)

            if engine.status == .starting {
                DelayedConnectingHint()
                Spacer(minLength: 0)
            } else if engine.status == .needsPermission {
                PermissionCard(engine: engine)
                Spacer(minLength: 0)
            } else if case .failed(let message) = engine.status {
                FailureView(title: "Audio capture failed", message: message) { engine.start() }
                Spacer(minLength: 0)
            } else if engine.suspectsMissingPermission {
                SilentTapHint(engine: engine)
                Spacer(minLength: 0)
            } else if engine.isSilent {
                SilenceHint(appName: engine.followedAppName)
                Spacer(minLength: 0)
            }

            ControlDock(engine: engine)
                .padding(.horizontal, 18)
                .padding(.bottom, 18)
        }
        .opacity(controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.35), value: controlsVisible)
        .allowsHitTesting(controlsVisible)
    }

    private func revealControls() {
        if !controlsVisible { controlsVisible = true }
        hideWorkItem?.cancel()
        guard activeHelp == nil else { return }
        let item = DispatchWorkItem {
            // A slider being dragged or an open menu sends no hover events, so stillness
            // here doesn't mean the controls are finished with.
            if NSEvent.pressedMouseButtons != 0 || RunLoop.main.currentMode == .eventTracking {
                revealControls()
                return
            }
            controlsVisible = false
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }
}

private extension View {
    /// Nearly solid rather than frosted glass: the text stays readable over a bright
    /// picture, and macOS doesn't have to re-blur that picture on every refresh.
    func panelBackground(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(Color(white: 0.09).opacity(0.88), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.10)))
    }
}

// MARK: - Top bar

private struct TopBar: View {
    @ObservedObject var engine: VisualizerEngine

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.mode.title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                Text(engine.mode.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            LiveBadges(readings: engine.readings)
            HStack(spacing: 3) {
                sourceMenu
                HelpTip(text: HelpText.source)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .panelBackground(cornerRadius: 14)
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
    }

    private var sourceMenu: some View {
        Menu {
            Button {
                engine.source = .entireSystem
            } label: {
                Label("All system audio", systemImage: "speaker.wave.3.fill")
            }
            if !engine.availableApps.isEmpty {
                Divider()
                Section("Only this app") {
                    ForEach(engine.availableApps) { app in
                        Button(app.name) { engine.source = .app(app.id) }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: engine.status == .running ? "waveform.circle.fill" : "exclamationmark.circle")
                Text(engine.sourceLabel).lineLimit(1)
            }
            .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

/// Everything in the top bar that moves with the music.
private struct LiveBadges: View {
    @ObservedObject var readings: LiveReadings

    var body: some View {
        HStack(spacing: 12) {
            if readings.bpm > 0 {
                HStack(spacing: 3) {
                    TempoBadge(bpm: readings.bpm)
                    HelpTip(text: HelpText.tempo)
                }
                .transition(.opacity)
            }
            HStack(spacing: 3) {
                StereoBadge(width: readings.stereoWidth)
                HelpTip(text: HelpText.stereoWidth)
            }
            LevelMeter(level: readings.level)
        }
        .animation(.easeInOut(duration: 0.25), value: readings.bpm > 0)
    }
}

private struct TempoBadge: View {
    let bpm: Float

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "metronome.fill").font(.system(size: 9))
            Text("\(Int(bpm.rounded()))")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text("BPM").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.08), in: Capsule())
        .help("Detected tempo")
    }
}

/// Compact stereo-width readout: the dot spreads apart as the image widens.
private struct StereoBadge: View {
    let width: Float

    var body: some View {
        let spread = CGFloat(min(1, width)) * 7
        HStack(spacing: 0) {
            Circle().fill(.white.opacity(0.75)).frame(width: 4, height: 4)
                .offset(x: -spread)
            Circle().fill(.white.opacity(0.75)).frame(width: 4, height: 4)
                .offset(x: spread)
        }
        .frame(width: 26, height: 14)
        .help("Stereo width")
    }
}

private struct LevelMeter: View {
    let level: Float

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<14, id: \.self) { index in
                let threshold = Float(index) / 14
                RoundedRectangle(cornerRadius: 1)
                    .fill(level > threshold ? Color.white.opacity(0.85) : Color.white.opacity(0.13))
                    .frame(width: 3, height: 4 + CGFloat(index) * 0.9)
            }
        }
        .frame(height: 18)
    }
}

// MARK: - Control dock

private struct ControlDock: View {
    @ObservedObject var engine: VisualizerEngine

    var body: some View {
        VStack(spacing: 12) {
            if engine.showsSettings {
                SettingsRow(engine: engine)
                Divider().opacity(0.25)
            }

            HStack(spacing: 6) {
                ForEach(VisualMode.allCases) { mode in
                    ModeChip(mode: mode, isSelected: engine.mode == mode) { engine.mode = mode }
                }
            }

            HStack(spacing: 7) {
                ForEach(Palette.all) { palette in
                    PaletteSwatch(palette: palette,
                                  isSelected: !engine.usesAlbumColors && engine.paletteIndex == palette.id) {
                        engine.choosePalette(palette.id)
                    }
                }
                HStack(spacing: 3) {
                    AlbumSwatch(palette: engine.albumPalette, isSelected: engine.usesAlbumColors) {
                        engine.usesAlbumColors.toggle()
                    }
                    HelpTip(text: HelpText.albumColors)
                }

                Spacer(minLength: 8)

                IconButton(symbol: "dice", title: "Surprise me", help: "Random visualization and colors (R)") {
                    engine.randomize()
                }
                HStack(spacing: 3) {
                    autoSwitchMenu
                    HelpTip(text: HelpText.autoSwitch)
                }
                IconButton(symbol: "slider.horizontal.3", title: "Settings", help: "Show or hide settings (S)",
                           isActive: engine.showsSettings) {
                    withAnimation(.easeInOut(duration: 0.2)) { engine.showsSettings.toggle() }
                }
                IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Full screen (F, or double-click the picture)") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
            }

            if engine.artworkDenied {
                Button("Album colors need permission: open Privacy & Security ▸ Automation") {
                    engine.openPrivacySettings("Privacy_Automation")
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .panelBackground(cornerRadius: 18)
        .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
        .frame(maxWidth: 780)
    }

    private var autoSwitchMenu: some View {
        Menu {
            Picker("Switch automatically", selection: $engine.autoCycleInterval) {
                Text("Off").tag(0.0)
                Text("With each new song").tag(VisualizerEngine.cycleOnTrackChange)
                Text("Every 15 seconds").tag(15.0)
                Text("Every 30 seconds").tag(30.0)
                Text("Every minute").tag(60.0)
                Text("Every 2 minutes").tag(120.0)
            }
            .pickerStyle(.inline)
        } label: {
            DockLabel(symbol: "shuffle", title: "Auto-switch", isActive: engine.autoCycleInterval != 0)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change visualization on its own (A)")
    }
}

// MARK: - Settings

/// Two sliders named for what you see, two switches, and a menu for the rest.
private struct SettingsRow: View {
    @ObservedObject var engine: VisualizerEngine

    var body: some View {
        HStack(alignment: .center, spacing: 22) {
            EndedSlider(title: "Motion", low: "Calm", high: "Punchy", value: $engine.motion, help: HelpText.motion)
            EndedSlider(title: "Look", low: "Crisp", high: "Dreamy", value: $engine.softness, help: HelpText.look)

            VStack(alignment: .leading, spacing: 7) {
                option("Shift colors", $engine.shiftsColors, HelpText.shiftColors)
                option("Show song titles", $engine.showsTrackTitles, HelpText.songTitles)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.system(size: 11, weight: .medium))
            .fixedSize()

            HStack(spacing: 3) {
                moreMenu
                HelpTip(text: HelpText.more)
            }
        }
    }

    private var moreMenu: some View {
        Menu {
            Picker("Picture quality", selection: $engine.quality) {
                ForEach(RenderQuality.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Toggle("Extra-bright highlights (HDR)", isOn: $engine.edrEnabled)
            Toggle("Keep moving when nothing plays", isOn: $engine.idleAnimation)
            Divider()
            Button("Reset settings") { engine.resetSettings() }
        } label: {
            DockLabel(symbol: "ellipsis", title: "More")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func option(_ title: String, _ value: Binding<Bool>, _ help: String) -> some View {
        HStack(spacing: 5) {
            Toggle(title, isOn: value)
            HelpTip(text: help)
        }
    }
}

/// A slider that says what each end does, so it can be used without knowing the terms.
private struct EndedSlider: View {
    let title: String
    let low: String
    let high: String
    @Binding var value: Float
    let help: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11, weight: .semibold))
                HelpTip(text: help)
            }
            Slider(value: $value, in: 0...1)
                .controlSize(.small)
                .accessibilityLabel("\(title), from \(low) to \(high)")
            HStack {
                Text(low)
                Spacer()
                Text(high)
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
        .frame(minWidth: 120, maxWidth: .infinity)
    }
}

/// Title and artist, shown briefly as a song starts — even with the controls hidden.
private struct SongTitle: View {
    let track: Track?
    let raised: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let track {
                Text(track.title)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text(track.artist)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .lineLimit(1)
        .shadow(color: .black.opacity(0.7), radius: 10, y: 2)
        .id(track?.title)
        .transition(.opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(.horizontal, 34)
        .padding(.bottom, raised ? 210 : 40)
        .animation(.easeInOut(duration: 0.6), value: track)
        .animation(.easeInOut(duration: 0.35), value: raised)
        .allowsHitTesting(false)
    }
}

/// Says what a key press did while the controls, which would otherwise show it, are hidden.
private struct KeyNotice: View {
    let text: String?

    var body: some View {
        VStack {
            if let text {
                Text(text)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .panelBackground(cornerRadius: 14)
                    .transition(.opacity)
            }
            Spacer()
        }
        .padding(.top, 44)
        .animation(.easeInOut(duration: 0.25), value: text)
        .allowsHitTesting(false)
    }
}

/// Takes its colors from the current album cover.
private struct AlbumSwatch: View {
    let palette: Palette?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: isSelected ? palette?.colors ?? [.gray.opacity(0.4)] : [.white.opacity(0.08)],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: 26, height: 26)
                .overlay(Image(systemName: "music.note").font(.system(size: 12, weight: .semibold))
                    .shadow(radius: 2))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.white.opacity(isSelected ? 0.9 : 0.12), lineWidth: isSelected ? 2 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Album colors")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private extension Palette {
    var colors: [Color] {
        stops.map { Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z)) }
    }
}

private struct ModeChip: View {
    let mode: VisualMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: mode.symbol).font(.system(size: 14, weight: .medium))
                Text(mode.title).font(.system(size: 10, weight: .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .contentShape(Rectangle())
            .background(isSelected ? Color.white.opacity(0.16) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.white.opacity(isSelected ? 0.35 : 0.06)))
        }
        .buttonStyle(.plain)
        .help("\(mode.subtitle) (press \(mode.shortcut))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PaletteSwatch: View {
    let palette: Palette
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: palette.colors, startPoint: .leading, endPoint: .trailing))
                .frame(width: 26, height: 26)
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.white.opacity(isSelected ? 0.9 : 0.12), lineWidth: isSelected ? 2 : 1))
        }
        .buttonStyle(.plain)
        .help(palette.name)
        .accessibilityLabel("\(palette.name) colors")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct IconButton: View {
    let symbol: String
    var title: String?
    let help: String
    var isActive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { DockLabel(symbol: symbol, title: title, isActive: isActive) }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(title ?? help)
    }
}

private struct DockLabel: View {
    let symbol: String
    var title: String?
    var isActive = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
            if let title { Text(title).font(.system(size: 11, weight: .medium)).fixedSize() }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(isActive ? Color.white.opacity(0.18) : Color.white.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
    }
}

// MARK: - Status views

/// Creating a process tap can stall for a moment, so say so rather than showing
/// an empty screen that looks broken.
private struct ConnectingHint: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Connecting to system audio…").font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(radius: 12)
    }
}

/// Most starts take a few milliseconds; a spinner that only blinks looks like a fault.
private struct DelayedConnectingHint: View {
    @State private var isShown = false

    var body: some View {
        ConnectingHint()
            .opacity(isShown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(500))
                isShown = true
            }
    }
}

private struct SilenceHint: View {
    /// The one app being followed, if it isn't the whole system.
    let appName: String?

    var body: some View {
        Label(appName.map { "Waiting for \($0) to play something" }
                ?? "Play something — the visualizer follows your speakers", systemImage: "music.note")
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .shadow(radius: 12)
    }
}

/// Shown when the tap is alive but only ever delivers zeros while other apps play.
private struct SilentTapHint: View {
    @ObservedObject var engine: VisualizerEngine

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "speaker.slash.circle").font(.system(size: 30, weight: .light))
            Text("Something is playing, but the tap is silent")
                .font(.system(size: 14, weight: .semibold))
            Text("macOS hands out silence instead of an error when audio recording\nhasn't been allowed. Enable Music Visualizer under Privacy & Security ▸ Audio Recording.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Open Privacy Settings") { engine.openPrivacySettings() }
                    .buttonStyle(.borderedProminent)
                Button("Restart Capture") { engine.start() }
                Button("Dismiss") { engine.dismissPermissionHint() }
            }
        }
        .padding(24)
        .frame(maxWidth: 460)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 26)
    }
}

private struct PermissionCard: View {
    @ObservedObject var engine: VisualizerEngine

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.system(size: 38, weight: .light))
            Text("Let the visualizer hear your Mac")
                .font(.system(size: 17, weight: .semibold))
            Text("macOS needs permission to read your system audio output.\nEnable Music Visualizer under Privacy & Security → Audio Recording, then try again.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Open Privacy Settings") { engine.openPrivacySettings() }
                    .buttonStyle(.borderedProminent)
                Button("Try Again") { engine.start() }
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 30)
    }
}

private struct FailureView: View {
    let title: String
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 30, weight: .light))
            Text(title).font(.system(size: 15, weight: .semibold))
            ScrollView {
                Text(message)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
            if let retry { Button("Try Again", action: retry).buttonStyle(.borderedProminent) }
        }
        .padding(24)
        .frame(maxWidth: 520)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(radius: 24)
    }
}

/// Strips the window chrome so the visualization runs edge to edge.
private struct WindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            // Must stay off: it lets the window claim a drag before the slider under the
            // pointer sees it. `PictureView` moves the window from the empty picture instead.
            window.isMovableByWindowBackground = false
            window.backgroundColor = .black
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
