import AppKit
import Foundation

struct Track: Equatable {
    enum Player: String {
        case music = "com.apple.Music"
        case spotify = "com.spotify.client"

        var notification: Notification.Name {
            switch self {
            case .music: .init("com.apple.Music.playerInfo")
            case .spotify: .init("com.spotify.client.PlaybackStateChanged")
            }
        }
    }

    var title: String
    var artist: String
    var album: String
    var player: Player
}

/// Follows what Music and Spotify are playing.
///
/// Both broadcast every track change to anyone listening, so titles need no
/// permission at all. Artwork isn't in the broadcast: that means asking the player
/// directly, which macOS puts behind an Automation prompt — so it only happens once
/// someone chooses album colors.
@MainActor
final class NowPlaying {
    var onTrackChange: ((Track) -> Void)?
    /// Palette stops from the cover, or nil when there is nothing usable.
    var onArtwork: (([SIMD4<Float>]?) -> Void)?
    var onAccessDenied: (() -> Void)?

    private(set) var track: Track?
    var wantsArtwork = false {
        didSet { if wantsArtwork && !oldValue { requestArtwork() } }
    }

    private var observers: [NSObjectProtocol] = []
    private let scriptQueue = DispatchQueue(label: "com.visualizer.artwork")
    private var generation = 0

    func start() {
        guard observers.isEmpty else { return }
        for player in [Track.Player.music, .spotify] {
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: player.notification, object: nil, queue: .main) { [weak self] note in
                    let info = note.userInfo ?? [:]
                    let playing = info["Player State"] as? String == "Playing"
                    let track = Track(title: info["Name"] as? String ?? "",
                                      artist: info["Artist"] as? String ?? "",
                                      album: info["Album"] as? String ?? "", player: player)
                    MainActor.assumeIsolated {
                        if playing { self?.receive(track) }
                    }
                })
        }
    }

    /// Players re-announce the same track on every pause and seek.
    func receive(_ new: Track) {
        guard !new.title.isEmpty, new != track else { return }
        track = new
        onTrackChange?(new)
        if wantsArtwork { requestArtwork() }
    }

    private func requestArtwork() {
        generation += 1
        // Until a song is announced, ask whichever player is open. Never address one that
        // isn't: the question itself would launch it.
        let candidates = track.map { [$0.player] } ?? [.music, .spotify]
        guard let player = candidates.first(where: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0.rawValue).isEmpty
        }) else {
            onArtwork?(nil)
            return
        }
        let current = generation
        scriptQueue.async { [weak self] in
            var result = Self.fetchArtwork(from: player)
            if case .missing = result {
                // Streamed covers can arrive a moment after the track does.
                Thread.sleep(forTimeInterval: 1.5)
                result = Self.fetchArtwork(from: player)
            }
            let stops: [SIMD4<Float>]?
            var denied = false
            switch result {
            case .image(let data): stops = ArtworkPalette.stops(from: data)
            case .missing: stops = nil
            case .denied: stops = nil; denied = true
            }
            DispatchQueue.main.async {
                guard let self, current == self.generation else { return }
                if denied { self.onAccessDenied?() } else { self.onArtwork?(stops) }
            }
        }
    }

    // MARK: - Artwork

    private enum ArtworkResult { case image(Data), missing, denied }

    private nonisolated static func fetchArtwork(from player: Track.Player) -> ArtworkResult {
        switch player {
        case .music:
            let output = run("""
                tell application "Music"
                    if (count of artworks of current track) > 0 then return raw data of artwork 1 of current track
                end tell
                """)
            guard !output.denied else { return .denied }
            return data(fromLiteral: output.text).map { .image($0) } ?? .missing
        case .spotify:
            let output = run("tell application \"Spotify\" to return artwork url of current track")
            guard !output.denied else { return .denied }
            // Spotify hands over a link rather than an image; only follow its own CDN.
            guard let url = URL(string: output.text), url.scheme == "https",
                  let host = url.host, host.hasSuffix(".scdn.co") || host.hasSuffix(".spotifycdn.com"),
                  let data = try? Data(contentsOf: url) else { return .missing }
            return .image(data)
        }
    }

    /// AppleScript prints binary as `«data tdtaFFD8FF…»`: a four-letter type, then hex.
    nonisolated static func data(fromLiteral text: String) -> Data? {
        guard let start = text.range(of: "«data "), let end = text.range(of: "»") else { return nil }
        let hex = Array(text[start.upperBound..<end.lowerBound].dropFirst(4).utf8)
        guard hex.count >= 2, hex.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 65...70: c - 55
            case 97...102: c - 87
            default: nil
            }
        }
        var bytes = Data(capacity: hex.count / 2)
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let high = nibble(hex[index]), let low = nibble(hex[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private nonisolated static func run(_ script: String) -> (text: String, denied: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        guard (try? process.run()) != nil else { return ("", false) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                message.contains("-1743"))
    }
}
