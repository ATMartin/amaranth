import Foundation
import Domain
import ProcessingCore
import Storage

/// `--self-test memory-pressure` (T118): builds the real ProcessingModel on a temporary library and fires its
/// memory-pressure monitor on a background queue, as the system does. Before T118 the first event trapped the app
/// (main-actor isolation check, crash report 2026-11-05). Passes when the app survives warning → normal → critical →
/// normal and the pause flag follows each event. The real system path is covered by the hands-on check
/// `sudo memory_pressure -S -l warn` / `-l critical` against a running app.
/// T133: then the low-memory banner through the same wiring: two meetings with queued heavy work while memory is low
/// are suspended by the scheduler and the recorder's banner says "2 meetings waiting"; back to normal, it clears.
enum MemoryPressureSelfTest {
    @MainActor static func run() async -> Bool {
        let root = FileManager.default.temporaryDirectory.appending(path: "amaranth-selftest-mp-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        guard let store = try? MeetingStore(root: root) else { SelfTest.log(["step": "store", "error": "failed"]); return false }
        let model = ProcessingModel(store: store, worker: WorkerClient())
        guard let monitor = model.memoryMonitor else { SelfTest.log(["step": "monitor", "error": "missing"]); return false }
        var ok = true
        for (event, expected) in [(DispatchSource.MemoryPressureEvent.warning, true), (.normal, false), (.critical, true), (.normal, false)] {
            monitor.simulate(event)
            var observed = !expected
            for _ in 0..<50 {
                observed = model.memoryPressure
                if observed == expected { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            SelfTest.log(["step": "event", "event": "\(event.rawValue)", "expected": "\(expected)", "observed": "\(observed)",
                          "pauseReason": model.incrementalPauseReason() ?? "none"])
            ok = ok && observed == expected
        }
        ok = await banner(model: model, monitor: monitor, store: store) && ok
        model.scheduler?.stop()
        return ok
    }

    @MainActor static func banner(model: ProcessingModel, monitor: MemoryPressureMonitor, store: MeetingStore) async -> Bool {
        let recorder = RecorderModel(store: store, recover: false)
        recorder.processing = model
        func memoryText() -> String? { recorder.bannerItems.first { $0.kind == .memory }?.text }
        func wait(_ done: () -> Bool) async -> Bool {
            for _ in 0..<150 { if done() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
            return done()
        }
        let before = memoryText()
        monitor.simulate(.warning)
        _ = await wait { model.lowMemory }
        let idle = memoryText()   // low memory but nothing waiting, not recording: no banner
        let now = Date()
        do {
            for i in 0..<2 {
                let m = Meeting(id: MeetingID("mp-\(i)"), title: "Waiting \(i)", createdAt: now, captureState: .captured, duration: .seconds(60))
                try store.upsertMeeting(m)
                try store.upsertJob(ProcessingJob(key: JobKey(meetingID: m.id, stage: .transcribe, inputHash: "in-\(i)", configHash: "cfg"),
                                                  createdAt: now, updatedAt: now))
            }
        } catch { SelfTest.log(["step": "banner", "error": "\(error)"]); return false }
        model.scheduler?.poke()
        let shown = await wait { memoryText()?.contains("(2 meetings waiting)") == true }
        SelfTest.log(["step": "banner-shown", "before": before ?? "none", "nothingWaiting": idle ?? "none", "text": memoryText() ?? "none",
                      "dismissable": "\(recorder.bannerItems.first { $0.kind == .memory }?.dismissable ?? true)", "ok": "\(shown && before == nil && idle == nil)"])
        // Stop first so the queued work doesn't start (and fail without audio) once memory frees up.
        model.scheduler?.stop()
        monitor.simulate(.normal)
        let cleared = await wait { memoryText() == nil }
        SelfTest.log(["step": "banner-cleared", "text": memoryText() ?? "none", "ok": "\(cleared)"])
        return shown && before == nil && idle == nil && cleared
    }
}
