import CoreAudio
import Foundation
import os
import SyncCastCore

/// Keeps chosen processes' audio off this Mac's outputs: one private process tap with
/// `CATapMuted` over their Core Audio process objects. Nobody uses the tapped audio.
///
/// The process list follows the selection by itself (new / ending processes of a selected app,
/// a helper becoming a Core Audio client), and the tap survives anything the capture source does
/// — it is independent of every capture graph. Creating a tap needs the system-audio grant; without
/// it nothing is created (no permission prompt) and `status.problem` says so.
public final class AudioSuppressor: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public var selection = ProcessSelection.none
        /// Processes currently muted.
        public var mutedPIDs: [pid_t] = []
        public var tapID: UInt32 = 0
        /// Why the selection could not be (fully) muted.
        public var problem: String?
        public var isMuting: Bool { !mutedPIDs.isEmpty }

        public init(selection: ProcessSelection = .none, mutedPIDs: [pid_t] = [], tapID: UInt32 = 0, problem: String? = nil) {
            self.selection = selection
            self.mutedPIDs = mutedPIDs
            self.tapID = tapID
            self.problem = problem
        }
    }

    /// Also run IO on the tap (a private aggregate + a no-op IOProc). On by default: whether a
    /// `CATapMuted` tap that nobody reads keeps audio off the hardware cannot be observed on this
    /// Mac (every tap — process or device stream — sees audio before muting; see
    /// `capture-probe --test suppress`), while a tap that is read mutes under both readings of
    /// the documentation and is exactly what the capture's own "mute original" does.
    public var readsTap = true

    private let queue = DispatchQueue(label: "synccast.suppressor", qos: .userInitiated)
    private var selection = ProcessSelection.none
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var description: AnyObject?
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tappedObjects: [AudioObjectID] = []
    private var listener: PropertyListener?
    private var refreshScheduled = false
    private let statusLock = OSAllocatedUnfairLock(initialState: Status())

    private let queueKey = DispatchSpecificKey<Bool>()

    public init() {
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        // The last reference can be dropped by one of our own queue blocks (they hold `self`
        // while they run); `queue.sync` from there would trap.
        if DispatchQueue.getSpecific(key: queueKey) == true { teardown() } else { queue.sync { teardown() } }
        listener?.cancel()
    }

    public var status: Status { statusLock.withLock { $0 } }

    /// Mutes exactly `selection` from now on (empty: mutes nothing, releases the tap).
    /// `completion` runs on an internal queue once the tap reflects it.
    public func update(_ selection: ProcessSelection, completion: (@Sendable (Status) -> Void)? = nil) {
        queue.async {
            self.selection = selection
            self.apply()
            completion?(self.status)
        }
    }

    /// Releases everything (synchronous).
    public func stop() {
        queue.sync {
            selection = .none
            apply()
        }
    }

    // MARK: Queue

    private func apply() {
        if selection.isEmpty {
            listener?.cancel(); listener = nil
        } else if listener == nil {
            listener = PropertyListener(object: AudioObjectID(kAudioObjectSystemObject),
                                        selector: kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
                self?.scheduleRefresh()
            }
        }
        let me = getpid()
        let matched = selection.isEmpty ? [] : ProcessResolver.audioProcesses(withRunState: false).filter { $0.pid != me && selection.matches($0) }
        let objects = matched.map(\.objectID).sorted()
        var st = Status(selection: selection)
        defer { publish(st) }
        if objects == tappedObjects && (objects.isEmpty || tapID != kAudioObjectUnknown) {
            st.mutedPIDs = matched.map(\.pid).sorted()
            st.tapID = tapID
            return
        }
        guard !objects.isEmpty else {
            if tapID != kAudioObjectUnknown { Log.info("suppressor", "released (nothing selected is a Core Audio client)") }
            teardown()
            return
        }
        guard #available(macOS 14.2, *) else {
            st.problem = "muting another app needs macOS 14.2"
            return
        }
        guard CaptureAuthorization.systemAudioStatus() == .authorized else {
            teardown()
            st.problem = "no permission to capture system audio"
            return
        }
        do {
            if tapID != kAudioObjectUnknown, let desc = description as? CATapDescription {
                desc.processes = objects
                var addr = CA.address(kAudioTapPropertyDescription)
                var ref: CATapDescription = desc
                let status = withUnsafeMutablePointer(to: &ref) {
                    AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
                }
                if status != noErr {
                    teardown()
                    try create(objects)
                }
            } else {
                try create(objects)
            }
            tappedObjects = objects
            st.mutedPIDs = matched.map(\.pid).sorted()
            st.tapID = tapID
            Log.info("suppressor", "muting \(st.mutedPIDs) (tap \(tapID)\(readsTap ? ", read" : ""))")
        } catch {
            teardown()
            st.problem = "\(error)"
            Log.warn("suppressor", "could not mute \(matched.map(\.pid)): \(error)")
        }
    }

    @available(macOS 14.2, *)
    private func create(_ objects: [AudioObjectID]) throws {
        let desc = CATapDescription(stereoMixdownOfProcesses: objects)
        desc.name = "SyncCast Suppressor"
        desc.isPrivate = true
        desc.muteBehavior = .muted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "AudioHardwareCreateProcessTap(muted)")
        tapID = tap
        description = desc
        guard readsTap else { return }
        let tapUID = CA.string(tap, kAudioTapPropertyUID) ?? desc.uuid.uuidString
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SyncCast Suppressor",
            kAudioAggregateDeviceUIDKey: aggregateUIDPrefix + "suppressor." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapAutoStartKey: 0,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice(suppressor)")
        aggregateID = agg
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(agg, discardIOProc, nil, &proc), "AudioDeviceCreateIOProcID(suppressor)")
        procID = proc
        try check(AudioDeviceStart(agg, proc), "AudioDeviceStart(suppressor)")
    }

    private func teardown() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        description = nil
        tappedObjects = []
    }

    private func publish(_ st: Status) {
        statusLock.withLock { $0 = st }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.apply()
        }
    }
}

private let discardIOProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
