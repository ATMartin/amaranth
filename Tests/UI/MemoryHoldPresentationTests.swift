import Foundation
import Testing
import Domain
@testable import Presentation

@Suite("Low-memory processing notice")
struct MemoryHoldPresentationTests {
    static func job(_ meeting: String, _ stage: ProcessingStage, _ state: ProcessingState, _ r: SuspensionReason?) -> ProcessingJob {
        ProcessingJob(key: JobKey(meetingID: MeetingID(meeting), stage: stage, inputHash: "in", configHash: "cfg"), state: state,
                      suspension: r, createdAt: Date(), updatedAt: Date())
    }

    @Test func countsMeetingsHeldForMemoryOnly() {
        let jobs = [
            Self.job("a", .transcribe, .suspended, .memoryPressure), Self.job("a", .diarize, .suspended, .memoryPressure),
            Self.job("b", .notes, .suspended, .memoryPressure),
            Self.job("c", .transcribe, .suspended, .thermalPressure), Self.job("d", .transcribe, .queued, nil),
            Self.job("e", .transcribe, .running, nil), Self.job("f", .transcribe, .succeeded, .memoryPressure),
        ]
        #expect(MemoryHoldPresentation.waitingMeetings(jobs) == 2)
        #expect(MemoryHoldPresentation.waitingMeetings([]) == 0)
    }

    @Test func hiddenWhenMemoryIsFineOrNothingWaits() {
        for recording in [false, true] {
            for n in [0, 1, 3] { #expect(MemoryHoldPresentation.banner(lowMemory: false, recording: recording, waitingMeetings: n) == nil) }
        }
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: false, waitingMeetings: 0) == nil)
    }

    @Test func notRecordingSaysAudioIsSavedAndQuittingIsSafe() {
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: false, waitingMeetings: 1)
                == "Processing paused while memory is low. Your audio is saved. You can quit Amaranth safely; processing resumes when memory frees up or when you reopen it.")
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: false, waitingMeetings: 3)
                == "Processing paused while memory is low (3 meetings waiting). Your audio is saved. You can quit Amaranth safely; processing resumes when memory frees up or when you reopen it.")
    }

    /// Recording: shown on low memory alone (live text pauses then), never "safe to quit".
    @Test func recordingSaysLiveTextPausedAndRecordingContinues() {
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: true, waitingMeetings: 0)
                == "Live text paused while memory is low. The recording continues and is being saved.")
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: true, waitingMeetings: 1)
                == "Live text and processing paused while memory is low. The recording continues and is being saved.")
        #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: true, waitingMeetings: 2)
                == "Live text and processing paused while memory is low (2 meetings waiting). The recording continues and is being saved.")
        for n in [0, 1, 2] { #expect(MemoryHoldPresentation.banner(lowMemory: true, recording: true, waitingMeetings: n)?.contains("quit") == false) }
    }
}
