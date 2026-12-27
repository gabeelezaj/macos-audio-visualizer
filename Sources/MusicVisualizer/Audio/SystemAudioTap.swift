import AudioToolbox
import CoreAudio
import Foundation

/// Captures whatever the computer is playing through its speakers.
///
/// Uses a Core Audio *process tap* (macOS 14.2+): the tap is bound to a private
/// aggregate device whose input stream carries the mixed output of either every
/// process or a chosen subset. No virtual audio driver (BlackHole/Loopback) and no
/// screen-recording permission — just the "System Audio Recording" TCC prompt.
/// Marked `@unchecked Sendable` so the engine can start it off the main thread; all
/// control calls are funnelled through one serial queue there, and the audio path
/// itself lives in `TapSink`.
final class SystemAudioTap: @unchecked Sendable {
    enum Target: Sendable {
        case entireSystem
        /// Core Audio process object IDs (see `AudioProcessLister`).
        case processes([AudioObjectID])
    }

    private let sink = TapSink(ring: AudioRingBuffer())
    var ring: AudioRingBuffer { sink.ring }
    private(set) var sampleRate: Double = 48_000
    private(set) var isRunning = false
    /// Human-readable description of the device chain, for diagnostics.
    private(set) var routeDescription = "not started"
    /// IO callbacks received since the tap started. Zero after a second or two of
    /// running means macOS is refusing to deliver audio at all.
    var callbackCount: Int { sink.callbackCount }

    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "com.visualizer.audio.io", qos: .userInteractive)

    /// Called on a background queue when the default output device, or its sample rate, changes.
    var onDeviceChange: (() -> Void)?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var rateListener: (device: AudioObjectID, block: AudioObjectPropertyListenerBlock)?

    // MARK: - Lifecycle

    func start(target: Target) throws {
        stop()
        // Before anything that can fail: with no speakers connected, the device that turns
        // up later is what gets us going again.
        installDefaultDeviceListener()

        let outputDevice = try AudioObjectID.defaultOutputDevice()
        guard outputDevice.isValid else { throw AudioError.noOutputDevice }
        let outputUID = outputDevice.deviceUID
        guard !outputUID.isEmpty else { throw AudioError.noOutputDevice }

        // 1. Describe the tap. A "global tap excluding nothing" is the whole system mix.
        let description: CATapDescription
        switch target {
        case .entireSystem:
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        case .processes(let objects):
            // Helpers come and go; naming one that has quit would fail the whole tap.
            let alive = Set(AudioObjectID.allAudioProcesses())
            description = CATapDescription(stereoMixdownOfProcesses: objects.filter(alive.contains))
        }
        description.name = "Music Visualizer Tap"
        description.uuid = UUID()
        description.isPrivate = true          // invisible in other apps' device lists
        description.muteBehavior = .unmuted    // keep the user's speakers playing

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID.isValid else {
            throw AudioError.tapCreationFailed(status)
        }

        // 2. The tap's own format tells us the sample rate to analyse at.
        if let asbd = try? tapID.read(kAudioTapPropertyFormat,
                                      default: AudioStreamBasicDescription()),
           asbd.mSampleRate > 0 {
            sampleRate = asbd.mSampleRate
        } else {
            sampleRate = (try? outputDevice.read(kAudioDevicePropertyNominalSampleRate, default: 48_000.0)) ?? 48_000
        }

        // 3. A private aggregate device is the only way to run an IO proc on a tap.
        let aggregateUID = UUID().uuidString
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Music Visualizer Aggregate",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString
            ]]
        ]
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID.isValid else {
            cleanUpTap()
            throw AudioError.coreAudio(status, "aggregate device creation")
        }

        // 4. Pull the tap's audio. This block runs on a real-time thread: no allocation,
        //    no Swift runtime calls beyond the ring buffer's memcpy. It captures the
        //    sink strongly so the audio path can't be torn out from under it.
        sink.resetStatistics()
        let sink = self.sink
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) {
            _, inputData, _, _, _ in
            sink.receive(inputData)
        }
        guard status == noErr, let ioProcID else {
            cleanUpAggregate()
            cleanUpTap()
            throw AudioError.coreAudio(status, "IO proc creation")
        }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            cleanUpAggregate()
            cleanUpTap()
            throw AudioError.coreAudio(status, "device start")
        }

        routeDescription = "tap \(tapID) → aggregate \(aggregateID) on \(outputDevice.deviceName) [\(outputUID)]"
        installRateListener(on: outputDevice)
        isRunning = true
    }

    func stop() {
        removeListeners()
        if aggregateID.isValid, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        cleanUpAggregate()
        cleanUpTap()
        isRunning = false
        ring.clear()
    }

    deinit { stop() }

    private func cleanUpAggregate() {
        if aggregateID.isValid { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = .unknown
    }

    private func cleanUpTap() {
        if tapID.isValid { AudioHardwareDestroyProcessTap(tapID) }
        tapID = .unknown
    }

    // MARK: - Output device changes

    private func installDefaultDeviceListener() {
        var address = AudioObjectID.address(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onDeviceChange?()
        }
        deviceListenerBlock = block
        AudioObjectAddPropertyListenerBlock(.system, &address, ioQueue, block)
    }

    /// The same device can change rate: Bluetooth headphones drop to a call-quality one as
    /// soon as something uses their microphone, which would shift every frequency band.
    private func installRateListener(on device: AudioObjectID) {
        func currentRate() -> Double? { try? device.read(kAudioDevicePropertyNominalSampleRate, default: 0.0) }
        let initialRate = currentRate()
        var address = AudioObjectID.address(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Starting the tap can itself re-announce the rate; only react to a new one.
            if let rate = currentRate(), rate != initialRate { self?.onDeviceChange?() }
        }
        rateListener = (device, block)
        AudioObjectAddPropertyListenerBlock(device, &address, ioQueue, block)
    }

    private func removeListeners() {
        if let deviceListenerBlock {
            var address = AudioObjectID.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(.system, &address, ioQueue, deviceListenerBlock)
            self.deviceListenerBlock = nil
        }
        if let rateListener {
            var address = AudioObjectID.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(rateListener.device, &address, ioQueue, rateListener.block)
            self.rateListener = nil
        }
    }
}

extension AudioError {
    static func tapCreationFailed(_ status: OSStatus) -> AudioError {
        // Core Audio reports a missing TCC grant as a generic "not permitted".
        status == OSStatus(kAudioHardwareIllegalOperationError) ? .permissionDenied
                                                                 : .coreAudio(status, "process tap creation")
    }
}
