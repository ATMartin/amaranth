import Foundation
import Observation
import Domain
import Presentation
import ProcessingCore
import Storage

/// Owns the job scheduler in the app. Heavy stages pause under thermal/memory pressure and after a capture fault; while
/// recording, notes pause and (with "Process while recording" off) everything heavy does. Every job state change
/// triggers a (throttled) library refresh, so the UI shows queued/paused/running/failed, never "stuck".
@MainActor @Observable
final class ProcessingModel {
    private(set) var error: String?
    let store: MeetingStore?
    private(set) var scheduler: JobScheduler?
    private let flags = PressureFlags()
    /// Memory-pressure watcher; exposed so `--self-test memory-pressure` can fire it through the real wiring.
    private(set) var memoryMonitor: MemoryPressureMonitor?
    private var refreshPending = false
    /// Called (throttled, on the main actor) after job changes.
    var onChange: (() -> Void)?

    static var microphoneMode: MicrophoneMode {
        MicrophoneMode(rawValue: UserDefaults.standard.string(forKey: "microphoneMode") ?? "") ?? .personal
    }

    /// T17 rollback switch: off runs transcription and speaker separation one after the other, as before.
    static var concurrentAnalysis: Bool {
        UserDefaults.standard.object(forKey: "concurrentAnalysis") as? Bool ?? true
    }

    /// T19 rollback switch: off restores the v0 policy (heavy work waits while recording, nothing is processed during a
    /// meeting).
    static var processWhileRecording: Bool {
        UserDefaults.standard.object(forKey: "processWhileRecording") as? Bool ?? true
    }

    /// T117: "Keep audio after processing" (Settings → Recording → Storage). Off: a meeting stopped from now on loses its
    /// audio once its processing finishes. Read at Stop and recorded on the meeting.
    static let keepAudioKey = "keepAudioAfterProcessing"
    static var keepAudioAfterProcessing: Bool {
        UserDefaults.standard.object(forKey: keepAudioKey) as? Bool ?? true
    }

    /// How long processing stays paused after the capture last reported a fault (missing audio, overruns).
    static let captureFaultCooldown: TimeInterval = 30
    private var lastOverruns: [SourceKind: Int] = [:]
    private var captureFaultUntil = Date.distantPast
    /// Capture faults seen while recording (diagnostics; T19 back-off).
    private(set) var captureFaults = 0

    var memoryPressure: Bool { flags.memoryPressure }

    /// T133: observable copy of the memory flag and the meetings held by it, for the low-memory banner. Refreshed when
    /// the monitor fires and after job changes (the scheduler suspends waiting jobs right after the flag goes up).
    private(set) var lowMemory = false
    private(set) var meetingsWaitingForMemory = 0

    func refreshMemoryHold() {
        let low = flags.memoryPressure
        let waiting = low ? MemoryHoldPresentation.waitingMeetings((try? store?.jobs()) ?? []) : 0
        if lowMemory != low { lowMemory = low }
        if meetingsWaitingForMemory != waiting { meetingsWaitingForMemory = waiting }
    }

    /// Transcript work (any stage but notes) is queued or running: the notes model must not load now (T54 answers wait,
    /// as notes do).
    var transcriptWorkActive: Bool { (try? store?.jobs().contains(where: JobScheduler.blocksNotes)) == true }

    /// Any job is queued or running (T72: the update dialog says it picks up again after the relaunch).
    var workPending: Bool { (try? store?.jobs(states: [.queued, .running]).isEmpty == false) == true }

    init(store: MeetingStore?, worker: WorkerClient) {
        self.store = store
        guard let store else { return }
        let flags = self.flags
        let config = JobScheduler.Configuration(asrConfigHash: PipelineVersions.asr, diarizationConfigHash: PipelineVersions.diarization,
                                                notesConfigHash: PipelineVersions.notes, microphoneMode: Self.microphoneMode,
                                                concurrentAnalysis: Self.concurrentAnalysis, processWhileRecording: Self.processWhileRecording)
        let s = JobScheduler(store: store, executor: WorkerExecutor(client: worker), configuration: config) {
            .current(recording: flags.recording, captureFault: flags.captureFault, thermal: ProcessInfo.processInfo.thermalState,
                     memoryPressure: flags.memoryPressure)
        }
        s.onChange = { [weak self] _ in Task { @MainActor in self?.scheduleRefresh() } }
        do { try s.start() } catch { self.error = "Processing unavailable: \(error)" }
        scheduler = s
        // Memory pressure suspends heavy work until it clears (re-checked by the scheduler loop).
        // The callback runs on a background queue; it must stay @Sendable (nonisolated), never main-actor (T118).
        let monitor = MemoryPressureMonitor { [weak self] underPressure in
            flags.memoryPressure = underPressure
            s.poke()
            Task { @MainActor in self?.refreshMemoryHold() }
        }
        monitor.start()
        memoryMonitor = monitor
        // Thermal changes are re-evaluated by the scheduler; poke it so a cooled-down Mac resumes promptly.
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in s.poke() }
    }

    /// Recording state from the recorder: heavy processing yields to capture.
    func setRecording(_ active: Bool) {
        flags.recording = active
        if !active { lastOverruns = [:]; captureFaultUntil = .distantPast; flags.captureFault = false }
        scheduler?.poke()
        scheduleRefresh()
    }

    /// Capture health from the recorder (10 Hz). A degraded or failed source, or a new ring overrun, pauses processing
    /// (scheduled stages and incremental work) until the capture has been clean for `captureFaultCooldown` seconds.
    func observeCapture(_ health: [SourceHealth]) {
        var fault = health.contains { [.degraded, .failed].contains($0.status) }
        for h in health {
            if h.overrunCount > lastOverruns[h.source] ?? 0 { fault = true }
            lastOverruns[h.source] = h.overrunCount
        }
        if fault {
            if Date() >= captureFaultUntil { captureFaults += 1 }
            captureFaultUntil = Date().addingTimeInterval(Self.captureFaultCooldown)
        }
        let active = Date() < captureFaultUntil
        if active != flags.captureFault { flags.captureFault = active; scheduler?.poke() }
    }

    /// Why incremental processing should not run now, or nil (T19).
    func incrementalPauseReason() -> String? {
        if !Self.processWhileRecording { return "Processing while recording is off" }
        let t = ProcessInfo.processInfo.thermalState
        if t == .serious || t == .critical { return "Paused while the Mac is hot" }
        if flags.memoryPressure { return "Paused while memory is low" }
        if flags.captureFault { return "Paused to protect the recording" }
        return nil
    }

    func enqueue(_ meeting: MeetingID) {
        do { try scheduler?.enqueuePipeline(meeting) } catch { self.error = "Could not queue processing: \(error)" }
        scheduleRefresh()
    }

    /// At Stop (T117): records the current "Keep audio after processing" choice on the meeting, then queues processing.
    func enqueueStopped(_ meeting: MeetingID) {
        if !Self.keepAudioAfterProcessing {
            do { try store?.setDeletesAudioAfterProcessing(true, for: meeting) } catch { self.error = "Could not save the audio setting: \(error)" }
        }
        enqueue(meeting)
    }

    func retry(_ meeting: MeetingID) {
        guard let store else { return }
        for var j in (try? store.jobs(meeting: meeting, states: [.failed, .cancelled])) ?? [] where j.errorCode != "audio.deleted" {
            try? j.transition(to: .queued, at: Date())
            j.notBefore = nil
            try? store.upsertJob(j)
        }
        scheduler?.poke()
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            refreshPending = false
            refreshMemoryHold()
            onChange?()
        }
    }
}

final class PressureFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var _recording = false, _memory = false, _captureFault = false
    var recording: Bool { get { lock.withLock { _recording } } set { lock.withLock { _recording = newValue } } }
    var memoryPressure: Bool { get { lock.withLock { _memory } } set { lock.withLock { _memory = newValue } } }
    var captureFault: Bool { get { lock.withLock { _captureFault } } set { lock.withLock { _captureFault = newValue } } }
}
