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
    static let motion = """
        How the picture moves with the music. Calm drifts and settles slowly; Punchy \
        jumps higher and snaps back on every hit.
        """
    static let look = """
        How light behaves. Crisp has clean edges on black; Dreamy adds glow and lets \
        light trail behind anything that moves.
        """
    static let shiftColors = """
        Lets the colors slide slowly back and forth within the palette you picked. \
        Off keeps them where they are.
        """
    static let more = """
        Rarely needed. Picture quality: Auto stays sharp and only softens if your Mac \
        can't keep up. HDR makes the brightest spots brighter on screens that support \
        it. Keep moving lets the picture drift gently in silence.
        """
    static let source = """
        Which audio to draw. "All system audio" follows everything your Mac plays; \
        picking a single app follows only that one, so you can visualize music while \
        a call runs on the same machine.
        """
    static let autoSwitch = """
        Changes the visualization on its own, right on a beat, and the colors every \
        third time. "With each new song" follows Music and Spotify.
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
