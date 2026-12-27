import AppKit
import CoreAudio
import Foundation

/// One app currently pushing audio to the speakers.
///
/// Browsers and other multi-process apps play sound from helper processes, and may
/// use several at once, so one app can stand for many Core Audio process objects.
struct AudioApp: Identifiable, Equatable {
    /// The owning app's bundle ID, or a PID-based stand-in for bare executables.
    let id: String
    let name: String
    var objects: [AudioObjectID]
}

enum AudioProcessLister {
    static func appsPlayingAudio() -> [AudioApp] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var apps: [String: AudioApp] = [:]
        for object in AudioObjectID.allAudioProcesses() where object.isRunningOutput {
            let pid = object.processPID
            guard pid > 0, pid != ownPID else { continue }
            let owner = NSRunningApplication(processIdentifier: responsiblePID(for: pid))
                ?? NSRunningApplication(processIdentifier: pid)
            let bundleID = owner?.bundleIdentifier ?? object.processBundleID
            let id = bundleID ?? "pid.\(pid)"
            let name = owner?.localizedName
                ?? bundleID?.split(separator: ".").last.map(String.init)
                ?? "PID \(pid)"
            apps[id, default: AudioApp(id: id, name: name, objects: [])].objects.append(object)
        }
        return apps.values
            .map { AudioApp(id: $0.id, name: $0.name, objects: $0.objects.sorted()) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Maps a helper ("Safari Graphics and Media") back to the app the user knows.
    ///
    /// This is the lookup Activity Monitor and the privacy prompts rely on. It isn't in
    /// the public headers, so it is looked up by name and skipped if it ever goes away.
    private static func responsiblePID(for pid: pid_t) -> pid_t {
        let result = responsibilityLookup?(pid) ?? pid
        return result > 0 ? result : pid
    }

    private static let responsibilityLookup: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),   // RTLD_DEFAULT
                                 "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()
}
