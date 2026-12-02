public import Domain

/// The app-wide notice while low memory holds processing (T133), shown in the banner at the top of the detail pane.
/// The pause itself is deliberate (it protects the source audio); the notice says the audio is safe, and when not
/// recording that quitting is safe too: committed audio is durable and relaunch resumes the jobs from their checkpoints.
/// It cannot be dismissed: it clears on its own once memory frees up or nothing is waiting.
public enum MemoryHoldPresentation {
    /// Meetings with at least one job suspended for low memory.
    public static func waitingMeetings(_ jobs: [ProcessingJob]) -> Int {
        Set(jobs.filter { $0.state == .suspended && $0.suspension == .memoryPressure }.map(\.key.meetingID)).count
    }

    /// The banner text, or nil when nothing should show. Not recording: only while memory is low and at least one
    /// meeting is waiting. Recording: whenever memory is low, since live text pauses then even with nothing waiting
    /// (user decision 2026-12-02); it never says "safe to quit" (the quit alert covers a recording).
    public static func banner(lowMemory: Bool, recording: Bool, waitingMeetings n: Int) -> String? {
        guard lowMemory else { return nil }
        let count = n > 1 ? " (\(n) meetings waiting)" : ""
        if recording {
            let what = n > 0 ? "Live text and processing paused" : "Live text paused"
            return "\(what) while memory is low\(count). The recording continues and is being saved."
        }
        guard n > 0 else { return nil }
        return "Processing paused while memory is low\(count). Your audio is saved. You can quit Amaranth safely; "
            + "processing resumes when memory frees up or when you reopen it."
    }
}
