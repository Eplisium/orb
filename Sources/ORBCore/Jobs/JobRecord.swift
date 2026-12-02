import Foundation

// MARK: - Durable media job records (W06)

/// How the submission itself resolved. Distinct from polling state because
/// "we don't know whether the remote job exists" must never be presented as
/// a definite outcome.
package enum JobSubmissionState: String, Sendable, Equatable, Codable {
    /// The remote submission completed and returned a job ID.
    case submitted
    /// The submission outcome is unknown (e.g. the request timed out after
    /// being sent): a remote job may or may not exist. Re-submitting is a
    /// user decision — never automatic — because it can duplicate a paid job.
    case outcomeUnknown
    /// The submission was rejected before any remote job existed.
    case failed
}

/// Local polling lifecycle. Terminal states are monotonic: once a job is
/// completed/failed/cancelled/expired it never regresses. `.stoppedLocally`
/// means only that ORB stopped its own polling loop — the remote job keeps
/// running and is never claimed cancelled by a local stop.
package enum JobPollingState: String, Sendable, Equatable, Codable {
    case idle
    case polling
    /// Local polling was stopped; the job stays resumable from its last
    /// known remote status.
    case stoppedLocally
    // Terminal states (mirror the documented remote video statuses).
    case completed
    case failed
    case cancelled
    case expired

    package var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .expired: return true
        case .idle, .polling, .stoppedLocally: return false
        }
    }

    /// Maps a raw remote status string. Unknown or still-running statuses
    /// map to `.polling`; terminal statuses map to their own state.
    package init(remoteStatus: String?) {
        switch remoteStatus?.lowercased() {
        case "completed": self = .completed
        case "failed": self = .failed
        case "cancelled": self = .cancelled
        case "expired": self = .expired
        default: self = .polling
        }
    }
}

/// One durable media job. Local `id` is ORB's own; `remoteID` is the
/// provider's job ID (the polling key). `usageCost` carries the per-request
/// usage/cost the API reported for this job. No secrets are stored.
package struct JobRecord: Equatable, Identifiable, Sendable, Codable {
    package var id: UUID
    package var remoteID: String?
    package var kind: String
    package var submissionState: JobSubmissionState
    package var pollingState: JobPollingState
    /// Last known raw remote status (e.g. "queued", "running", "completed").
    /// Preserved verbatim across a local stop.
    package var lastRemoteStatus: String?
    var conversationID: UUID?
    var messageID: UUID?
    package var modelID: String?
    package var usageCost: Double?
    /// A recoverable error explanation; never thrown, always shown.
    package var recoverableError: String?
    package var createdAt: Date
    package var updatedAt: Date
    /// The prompt that started the job, so a resumed job keeps its context.
    /// Persisted in the additive `jobs.prompt` column.
    package var prompt: String? = nil
    /// The saved creation produced from this finished job. Set exactly once;
    /// a completed job without one still needs its result downloaded.
    package var savedCreationID: UUID? = nil

    package init(
        id: UUID,
        remoteID: String? = nil,
        kind: String,
        submissionState: JobSubmissionState,
        pollingState: JobPollingState,
        lastRemoteStatus: String? = nil,
        conversationID: UUID? = nil,
        messageID: UUID? = nil,
        modelID: String? = nil,
        usageCost: Double? = nil,
        recoverableError: String? = nil,
        createdAt: Date,
        updatedAt: Date,
        prompt: String? = nil,
        savedCreationID: UUID? = nil
    ) {
        self.id = id
        self.remoteID = remoteID
        self.kind = kind
        self.submissionState = submissionState
        self.pollingState = pollingState
        self.lastRemoteStatus = lastRemoteStatus
        self.conversationID = conversationID
        self.messageID = messageID
        self.modelID = modelID
        self.usageCost = usageCost
        self.recoverableError = recoverableError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.prompt = prompt
        self.savedCreationID = savedCreationID
    }

    /// Resumable jobs have a remote ID to poll and are not terminal.
    package var isResumable: Bool {
        remoteID != nil && !pollingState.isTerminal
    }

    /// A finished job whose output has not been saved in ORB yet. The bytes
    /// only exist at the provider, so the tray must offer a Download action
    /// (this survives restarts, unlike any in-memory download).
    package var needsDownload: Bool {
        remoteID != nil && pollingState == .completed && savedCreationID == nil
    }
}
