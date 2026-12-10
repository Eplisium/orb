import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// A disposable recovery-journal directory plus a count of journal writes
/// (each one is a file write and an fsync in production).
private final class MediaFixJobJournal {
    let directory: URL
    let writes = MockCallCounter()

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-mediafix-jobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @MainActor
    func controller(_ database: DatabaseManager) -> JobController {
        let counter = writes
        return JobController(
            database: database, recoveryDirectory: directory,
            recoveryFault: { operation in
                if case .write = operation { counter.increment() }
            })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("MediaFix: unchanged video polls write nothing")
@MainActor
struct MediaFixJobPollWriteTests {
    @Test("repeated identical polls cause no further journal write, upsert or revision bump")
    func unchangedPollsWriteOnce() throws {
        let journal = try MediaFixJobJournal()
        defer { journal.cleanUp() }
        let database = DatabaseManager(path: ":memory:")
        let controller = journal.controller(database)
        let remoteID = "mediafix-poll-\(UUID().uuidString)"

        let submitted = try #require(
            controller.recordVideoSubmission(remoteID: remoteID, modelID: "test/video", remoteStatus: "pending", prompt: "p"))
        controller.recordPollingStarted(remoteID: remoteID)
        #expect(controller.unsavedRecordCount == 0)

        // The first poll reports a new status: one write.
        let beforeFirstPoll = journal.writes.current
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "in_progress", error: nil, cost: nil)
        #expect(journal.writes.current == beforeFirstPoll + 1)
        let saved = try #require(controller.record(remoteID: remoteID))
        #expect(saved.lastRemoteStatus == "in_progress")
        #expect(saved.pollingState == .polling)

        // Twenty-five more polls with the same answer: nothing is written.
        let writes = journal.writes.current
        let revision = controller.revision
        for _ in 0..<25 {
            controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "in_progress", error: nil, cost: nil)
        }
        #expect(journal.writes.current == writes)
        #expect(controller.revision == revision)
        #expect(controller.record(remoteID: remoteID) == saved)
        #expect(try database.findJobRecordChecked(id: submitted.id) == saved)
        #expect(controller.unsavedRecordCount == 0)
        #expect(controller.lastPersistenceError == nil)

        // Every real change is still written, once each.
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "in_progress", error: nil, cost: 0.5)
        #expect(journal.writes.current == writes + 1)
        #expect(try database.findJobRecordChecked(id: submitted.id)?.usageCost == 0.5)
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "in_progress", error: "provider note", cost: 0.5)
        #expect(journal.writes.current == writes + 2)
        #expect(try database.findJobRecordChecked(id: submitted.id)?.recoverableError == "provider note")
        // A sparse poll that omits the cost keeps the last known price.
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "in_progress", error: "provider note", cost: nil)
        #expect(journal.writes.current == writes + 2)
        #expect(controller.revision > revision)

        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "completed", error: nil, cost: 0.5)
        #expect(journal.writes.current == writes + 3)
        let finished = try #require(try database.findJobRecordChecked(id: submitted.id))
        #expect(finished.pollingState == .completed)
        #expect(finished.usageCost == 0.5)
        #expect(finished.recoverableError == nil)
        #expect(finished.updatedAt >= saved.updatedAt)
        #expect(controller.unsavedRecordCount == 0)
    }

    @Test("an identical poll still retries a snapshot that failed to save")
    func unchangedPollHealsUnsavedSnapshot() throws {
        let database = DatabaseManager(path: ":memory:")
        let controller = JobController(database: database)
        let remoteID = "mediafix-heal-\(UUID().uuidString)"
        let submitted = try #require(
            controller.recordVideoSubmission(remoteID: remoteID, modelID: "test/video", remoteStatus: "queued", cost: 0.25))
        try database.execChecked(
            """
            CREATE TRIGGER mediafix_reject_job_update BEFORE UPDATE ON jobs
            BEGIN SELECT RAISE(ABORT, 'injected update failure'); END;
            """)

        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "running", error: nil, cost: 0.75)
        #expect(controller.unsavedRecordCount == 1)
        #expect(try database.findJobRecordChecked(id: submitted.id)?.usageCost == 0.25)

        // Same answer while storage is still failing: the snapshot stays owned.
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "running", error: nil, cost: 0.75)
        #expect(controller.unsavedRecordCount == 1)
        #expect(controller.lastPersistenceError != nil)
        #expect(controller.record(id: submitted.id)?.usageCost == 0.75)

        // Storage recovers: the next identical poll saves it.
        try database.execChecked("DROP TRIGGER mediafix_reject_job_update;")
        controller.recordPollUpdate(remoteID: remoteID, remoteStatus: "running", error: nil, cost: 0.75)
        #expect(controller.unsavedRecordCount == 0)
        #expect(controller.lastPersistenceError == nil)
        let stored = try #require(try database.findJobRecordChecked(id: submitted.id))
        #expect(stored.usageCost == 0.75)
        #expect(stored.lastRemoteStatus == "running")
    }

    @Test("a polled render writes for its changes, not for every tick")
    func servicePollLoopWritesOnlyChanges() async throws {
        let journal = try MediaFixJobJournal()
        defer { journal.cleanUp() }
        let database = DatabaseManager(path: ":memory:")
        let controller = journal.controller(database)
        let remoteID = "mediafix-render-\(UUID().uuidString)"
        let unchangedPolls = 12
        var responses: [MockMediaTransport.MockResponse] = [.json(#"{"id":"\#(remoteID)","status":"pending"}"#)]
        for _ in 0..<unchangedPolls { responses.append(.json(#"{"id":"\#(remoteID)","status":"in_progress"}"#)) }
        responses.append(.json(#"{"id":"\#(remoteID)","status":"completed","usage":{"cost":0.5}}"#))
        let transport = MockMediaTransport(responses: responses)
        let service = VideoGenService(transport: transport, jobController: controller)
        let updates = JobUpdateCollector()

        let job = try await service.submitAndPoll(
            VideoGenRequest(model: "test/mediafix-\(UUID().uuidString)", prompt: "pan"),
            pollInterval: .milliseconds(1)
        ) { updates.append($0) }

        #expect(job.isSuccess)
        #expect(transport.sentCount() == unchangedPolls + 2)
        // The caller still hears about every poll.
        #expect(updates.all.count == unchangedPolls + 2)
        // Submission, loop start, first in_progress, completion. Before the
        // fix every one of the twelve in_progress polls wrote as well.
        #expect(journal.writes.current <= 4)
        #expect(journal.writes.current >= 3)
        let record = try #require(controller.record(remoteID: remoteID))
        #expect(record.pollingState == .completed)
        #expect(record.usageCost == 0.5)
        #expect(controller.unsavedRecordCount == 0)
        #expect(service.activeJob?.status == "completed")
    }
}
