import SwiftUI

/// The marker being hovered, reported up to the window so that one shared bubble can
/// be drawn above everything and kept inside the window's edges.
struct ActiveHelp: Equatable {
    var id: UUID
    var text: String
    /// The marker's frame in the window's coordinate space.
    var frame: CGRect
}

private struct ActiveHelpKey: PreferenceKey {
    static let defaultValue: ActiveHelp? = nil
    static func reduce(value: inout ActiveHelp?, nextValue: () -> ActiveHelp?) {
        value = value ?? nextValue()
    }
}

/// A dimmed question mark that reveals an explanation on hover.
struct HelpTip: View {
    static let space = "help-root"
    /// Lets `--snapshot` show a marker as hovered, since nothing offscreen has a pointer.
    static var simulatedHover: String?
    let text: String

    @State private var isHovering = false
    @State private var id = UUID()

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isHovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(3)                     // an easier target than the glyph alone
            .contentShape(Rectangle())
            .padding(-3)
            .onHover { isHovering = $0 }
            .onAppear { if text == Self.simulatedHover { isHovering = true } }
            .background {
                // A preference rather than a callback: when the marker disappears while
                // hovered, its value goes with it, and nothing is left stuck on screen.
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ActiveHelpKey.self,
                        value: isHovering ? ActiveHelp(id: id, text: text, frame: proxy.frame(in: .named(Self.space))) : nil)
                }
            }
            .accessibilityLabel("Help")
            .accessibilityValue(text)
    }
}

extension View {
    /// Hosts the shared help bubble. Apply once, at the root of the window.
    func helpBubbles(active: Binding<ActiveHelp?>) -> some View {
        self
            .onPreferenceChange(ActiveHelpKey.self) { value in
                MainActor.assumeIsolated { active.wrappedValue = value }
            }
            .overlay {
                GeometryReader { proxy in
                    if let help = active.wrappedValue {
                        PlacedBubble(help: help, bounds: proxy.size).id(help.id)
                    }
                }
                // The bubble must never take the pointer, or hovering it would end the
                // hover that produced it and the whole thing would flicker.
                .allowsHitTesting(false)
            }
            .coordinateSpace(.named(HelpTip.space))
    }
}

/// Opens toward the middle of the window and slides sideways rather than off the edge.
struct PlacedBubble: View {
    let help: ActiveHelp
    let bounds: CGSize
    @State private var size: CGSize = .zero

    var body: some View {
        let margin: CGFloat = 12
        let gap: CGFloat = 8
        let x = min(max(help.frame.midX, margin + size.width / 2), bounds.width - margin - size.width / 2)
        let above = help.frame.midY > bounds.height / 2
        let y = above ? help.frame.minY - gap - size.height / 2 : help.frame.maxY + gap + size.height / 2
        HelpBubble(text: help.text)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .shadow(color: .black.opacity(0.45), radius: 16, y: 4)
            .opacity(size == .zero ? 0 : 1)
            .position(x: x, y: y)
    }
}

/// The explanation panel itself, separate from the plumbing that places it.
struct HelpBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary.opacity(0.85))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 250, alignment: .leading)
            .padding(11)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.white.opacity(0.12)))
    }
}

/// The wording shown by every help marker, kept together so the explanations can be
/// read as a set and stay consistent with each other.
enum HelpText {
    static let sensitivity = """
        How hard the visuals react. Loudness is already normalized automatically, so \
        reach for this only if a quiet track still looks flat — or pull it down if \
        everything sits pinned at maximum.
        """
    static let smoothing = """
        How quickly shapes settle after the music moves them. Low is twitchy and \
        precise; high is slow and glassy. This changes response time, not how much \
        detail is shown.
        """
    static let trails = """
        How long each frame lingers before fading. 0 is crisp, high leaves \
        comet-like streaks. Every visualization has its own setting: yours is \
        remembered, and ones you haven't touched use what suits them.
        """
    static let colorDrift = """
        How fast the palette rotates through its colors over time, with a small \
        extra nudge on each beat. 0 holds the colors fixed.
        """
    static let quality = """
        Draws below the display's real resolution and scales up, trading sharpness \
        for frame rate. Auto measures how hard the graphics chip is working and only \
        softens the picture when it can't keep up. The number beside the frame rate \
        is the resolution in use.
        """
    static let hdr = """
        Lets the brightest highlights go past normal white on displays with room to \
        spare, so lights look lit. The rest of the picture keeps its brightness. No \
        effect on standard displays.
        """
    static let idleDrift = """
        With nothing playing, keeps the scene slowly moving instead of freezing on \
        black — a still visualizer reads as a crash. It never mimics real audio: the \
        motion stays far below what actual sound produces.
        """
    static let source = """
        Which audio to draw. "All system audio" follows everything your Mac plays; \
        picking a single app follows only that one, so you can visualize music while \
        a call runs on the same machine.
        """
    static let autoCycle = """
        Drifts to a different visualization on a timer, landing on a beat, and changes \
        the palette every third switch. "Each new song" follows Music and Spotify.
        """
    static let tempo = """
        Detected tempo, in beats per minute. It appears once the music has repeated \
        itself clearly for a few seconds. Very fast songs may show at half speed, the \
        way you'd tap along.
        """
    static let stereoWidth = """
        How wide the stereo image is. The dots sit together for mono and spread \
        apart as the left and right channels diverge.
        """
    static let glow = """
        How much light spills from bright areas into the dark around them. 0 turns \
        it off for hard edges; high is hazy and neon.
        """
    static let songTitles = """
        Shows the title and artist for a few seconds when a song starts in Music or \
        Spotify. Other players don't announce their songs.
        """
    static let albumColors = """
        The music-note swatch takes its colors from the current album cover, in Music \
        or Spotify. macOS will ask once whether the visualizer may talk to your \
        player. Spotify covers are downloaded from Spotify.
        """
}
