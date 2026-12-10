import Foundation
import ORBCore
import Observation

// MARK: - Video generation (`POST /videos` + polling)

/// One model from `GET /videos/models`.
struct VideoGenModel: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let description: String?
    let created: Double?
    let generateAudio: Bool?
    let seed: Bool?
    let supportedAspectRatios: [String]?
    let supportedResolutions: [String]?
    let supportedDurations: [Int]?
    let supportedFrameImages: [String]?
    let supportedSizes: [String]?
    let canonicalSlug: String?
    let allowedPassthroughParameters: [String]?
    let creativity: [Int]?
    let upscaleFactor: UpscaleFactor?
    let pricingSkus: [String: String]?

    struct UpscaleFactor: Codable, Sendable, Hashable {
        let min: Double?
        let max: Double?
    }

    enum CodingKeys: String, CodingKey {
        case id, name, description, created, seed, creativity
        case generateAudio = "generate_audio"
        case supportedAspectRatios = "supported_aspect_ratios"
        case supportedResolutions = "supported_resolutions"
        case supportedDurations = "supported_durations"
        case supportedFrameImages = "supported_frame_images"
        case supportedSizes = "supported_sizes"
        case canonicalSlug = "canonical_slug"
        case allowedPassthroughParameters = "allowed_passthrough_parameters"
        case upscaleFactor = "upscale_factor"
        case pricingSkus = "pricing_skus"
    }
}

struct VideoGenModelList: Decodable {
    let data: [VideoGenModel]
}

/// OpenAPI `InputReference`: a tagged image/audio/video URL content part.
enum VideoInputReference: Encodable {
    case image(url: String)
    case audio(url: String)
    case video(url: String)

    private enum Keys: String, CodingKey {
        case type
        case imageURL = "image_url"
        case audioURL = "audio_url"
        case videoURL = "video_url"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .image(let url):
            try container.encode("image_url", forKey: .type)
            try container.encode(ImageReference.URLValue(url: url), forKey: .imageURL)
        case .audio(let url):
            try container.encode("audio_url", forKey: .type)
            try container.encode(ImageReference.URLValue(url: url), forKey: .audioURL)
        case .video(let url):
            try container.encode("video_url", forKey: .type)
            try container.encode(ImageReference.URLValue(url: url), forKey: .videoURL)
        }
    }
}

struct VideoGenRequest: Encodable {
    var model: String
    var prompt: String?
    var aspectRatio: String? = nil
    var resolution: String? = nil
    var size: String? = nil
    var duration: Int? = nil
    var seed: Int? = nil
    var generateAudio: Bool? = nil
    var inputReferences: [VideoInputReference]? = nil
    /// Frame images as base64 data URLs or HTTPS URLs.
    var firstFrameImage: String? = nil
    var lastFrameImage: String? = nil

    enum CodingKeys: String, CodingKey {
        case model, prompt, resolution, size, duration, seed
        case aspectRatio = "aspect_ratio"
        case generateAudio = "generate_audio"
        case frameImages = "frame_images"
        case inputReferences = "input_references"
    }

    private struct FrameImage: Encodable {
        let frameType: String
        let type = "image_url"
        let imageURL: ImageReference.URLValue
        enum CodingKeys: String, CodingKey {
            case type
            case imageURL = "image_url"
            case frameType = "frame_type"
        }
        init(frameType: String, url: String) {
            self.frameType = frameType
            imageURL = .init(url: url)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encodeIfPresent(prompt, forKey: .prompt)
        try container.encodeIfPresent(aspectRatio, forKey: .aspectRatio)
        try container.encodeIfPresent(resolution, forKey: .resolution)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(seed, forKey: .seed)
        try container.encodeIfPresent(generateAudio, forKey: .generateAudio)
        try container.encodeIfPresent(inputReferences, forKey: .inputReferences)
        var frames: [FrameImage] = []
        if let firstFrameImage { frames.append(.init(frameType: "first_frame", url: firstFrameImage)) }
        if let lastFrameImage { frames.append(.init(frameType: "last_frame", url: lastFrameImage)) }
        if !frames.isEmpty { try container.encode(frames, forKey: .frameImages) }
    }
}

/// A video job: the submit response and every poll share this shape.
struct VideoJob: Decodable, Sendable, Equatable {
    let id: String
    let status: String
    let pollingURL: String?
    let generationId: String?
    let unsignedURLs: [String]?
    let error: String?
    let cost: Double?

    enum CodingKeys: String, CodingKey {
        case id, status, error
        case pollingURL = "polling_url"
        case generationId = "generation_id"
        case unsignedURLs = "unsigned_urls"
        case usage
    }

    private struct Usage: Decodable { let cost: Double? }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        status = try container.decode(String.self, forKey: .status)
        pollingURL = try container.decodeIfPresent(String.self, forKey: .pollingURL)
        generationId = try container.decodeIfPresent(String.self, forKey: .generationId)
        unsignedURLs = try container.decodeIfPresent([String].self, forKey: .unsignedURLs)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        cost = try container.decodeIfPresent(Usage.self, forKey: .usage)?.cost
    }

    var isTerminal: Bool {
        ["completed", "failed", "cancelled", "expired"].contains(status)
    }

    var isSuccess: Bool { status == "completed" }

    /// Direct construction for locally-tracked jobs (submit placeholders,
    /// failure records). Wire decoding uses `init(from:)`.
    init(
        id: String, status: String, pollingURL: String? = nil, generationId: String? = nil,
        unsignedURLs: [String]? = nil, error: String? = nil, cost: Double? = nil
    ) {
        self.id = id
        self.status = status
        self.pollingURL = pollingURL
        self.generationId = generationId
        self.unsignedURLs = unsignedURLs
        self.error = error
        self.cost = cost
    }
}

/// A video job that ended at the provider without a result (`failed`,
/// `cancelled` or `expired`). Deliberately not a `MediaServiceError`
/// transport failure: the request reached OpenRouter and the provider said
/// no (a moderation refusal, for example), so it is never retried as a
/// network problem and never worded like one.
struct VideoJobFailure: Error, LocalizedError, Equatable {
    /// Terminal remote status as reported by the provider.
    let status: String
    /// The provider's own explanation, when it sent one.
    let reason: String?

    var errorDescription: String? {
        let lead: String
        switch status {
        case "cancelled": lead = "The provider cancelled this video job"
        case "expired": lead = "This video job expired at the provider"
        default: lead = "The provider could not generate this video"
        }
        let detail = reason.map(ErrorCopy.fragment) ?? ""
        return (detail.isEmpty ? "\(lead)." : "\(lead): \(detail).")
            + " Submitting again starts a new job, which is billed separately."
    }
}

/// Retry policy for transient poll failures (network errors, 5xx, 429).
/// One failed poll must not end polling while the tray still says Running.
struct PollRetryPolicy: Sendable, Equatable {
    /// Consecutive transient failures tolerated before polling gives up.
    var maxConsecutiveFailures: Int = 5
    /// First backoff delay; doubles per consecutive failure up to `maxDelay`.
    var baseDelay: Duration = .seconds(2)
    var maxDelay: Duration = .seconds(30)

    static let standard = PollRetryPolicy()

    /// Backoff before retry number `attempt` (1-based), capped.
    func delay(forAttempt attempt: Int) -> Duration {
        let factor = 1 << min(max(attempt - 1, 0), 16)
        let raw = baseDelay * factor
        return raw < maxDelay ? raw : maxDelay
    }
}

@MainActor
@Observable
final class VideoGenService {
    var models: [VideoGenModel] = []
    var isLoadingModels = false
    var modelsError: String?
    /// Last job any poll loop reported (most recently updated). With several
    /// concurrent polls this is only a "something changed" signal for views.
    var activeJob: VideoJob?
    var jobError: String?

    private let transport: MediaTransport
    /// The service, not a transient view caller, owns the shared refresh.
    @ObservationIgnored private var modelsTask: Task<Void, Never>?
    /// Application-owned durable job state (W06). Injectable so tests can
    /// isolate storage; the default view path uses the shared controller so
    /// job records survive navigation and app restarts.
    private let jobController: JobController
    /// Storage changes can occur without an active job (unknown submissions,
    /// failed terminal writes, explicit retry, or another service sharing it).
    /// Reads the controller's observable revision directly, so a view reading
    /// this tracks every job-record write.
    var jobRecordsRevision: Int { jobController.revision }
    private let retryPolicy: PollRetryPolicy
    /// One owned poll task per remote job, so resuming job B never stops job
    /// A. Each entry carries a generation token so a replaced loop's cleanup
    /// cannot clear its successor.
    private var pollTasks: [String: (generation: Int, task: Task<VideoJob, Error>)] = [:]
    private var pollGeneration = 0
    /// Remote IDs whose owned poll loop is running. Distinct from
    /// `activeJob`, which deliberately keeps the last known state after a
    /// local stop — a stopped job is not an in-flight run.
    private(set) var inFlightRemoteIDs: Set<String> = [] {
        didSet { isPolling = !inFlightRemoteIDs.isEmpty }
    }
    /// True while any job is being polled (drives the sidebar activity badge).
    private(set) var isPolling = false
    /// Remote IDs whose result is being downloaded+saved right now.
    private(set) var downloadingRemoteIDs: Set<String> = []
    @ObservationIgnored private var downloadTasks: [String: Task<SavedCreation, Error>] = [:]
    /// Complete downloads whose local save failed. Keep the URL available for
    /// export, and reuse the bytes on retry instead of downloading again.
    private(set) var retainedDownloads: [String: (file: URL, mimeType: String)] = [:]

    init(
        transport: MediaTransport = MediaTransport(),
        jobController: JobController? = nil,
        retryPolicy: PollRetryPolicy = .standard
    ) {
        self.transport = transport
        // Resolved on the main actor (VideoGenService is @MainActor): the
        // default view path shares the application-owned controller.
        self.jobController = jobController ?? JobController.shared
        self.retryPolicy = retryPolicy
    }

    @ObservationIgnored private var modelsFreshness = CatalogFreshness()
    /// The clock `modelsFreshness` reads. Replaced in tests.
    @ObservationIgnored var modelListClock: () -> ContinuousClock.Instant = { .now }

    /// Loads the model list. A list loaded within `CatalogFreshness.lifetime`
    /// is kept as it is unless `force` (Retry) asks again.
    func fetchModels(force: Bool = false) async {
        if let modelsTask {
            await modelsTask.value
            return
        }
        if !force, !models.isEmpty, modelsFreshness.isFresh(at: modelListClock()) { return }
        isLoadingModels = true
        modelsError = nil
        let task = Task { @MainActor in
            defer {
                isLoadingModels = false
                modelsTask = nil
            }
            do {
                let request = try transport.publicRequest(path: "videos/models")
                let list: VideoGenModelList = try await transport.send(request)
                models = list.data.sorted { $0.name < $1.name }
                modelsFreshness.markLoaded(at: modelListClock())
            } catch is CancellationError {
                // Preserve prior models. View cancellation does not cancel this task.
            } catch {
                modelsError = error.localizedDescription
                modelsFreshness.invalidate()
            }
        }
        modelsTask = task
        await task.value
    }

    /// Submits the job, then polls until it reaches a terminal status.
    /// Calls `onUpdate` on every poll so the UI can show progress.
    ///
    /// The polling loop runs in a task this service owns (keyed by remote
    /// job ID), so `stopPolling(remoteID:)` cancels exactly that loop. Other
    /// jobs keep polling. Local cancellation surfaces as `CancellationError`
    /// and never claims the remote job was cancelled; a job the provider
    /// ended without a result throws `VideoJobFailure`, and request failures
    /// throw `MediaServiceError`.
    func submitAndPoll(
        _ request: VideoGenRequest,
        pollInterval: Duration = .seconds(5),
        onUpdate: @escaping @Sendable (VideoJob) -> Void = { _ in }
    ) async throws -> VideoJob {
        try await submitAndPoll(request, pollInterval: pollInterval, reportingSubmission: { _ in }, onUpdate: onUpdate)
    }

    /// `submitAndPoll` that also reports the moment the POST succeeded
    /// (STUDIO-6), so the caller can release its submit button while the
    /// job keeps polling in the tray. A separate, fully labelled entry
    /// point: adding a second defaulted closure to `submitAndPoll` would let
    /// existing trailing-closure callers bind to the wrong parameter.
    func submitAndPoll(
        _ request: VideoGenRequest,
        pollInterval: Duration = .seconds(5),
        reportingSubmission onSubmitted: (VideoJob) -> Void,
        onUpdate: @escaping @Sendable (VideoJob) -> Void
    ) async throws -> VideoJob {
        // Frame images are base64 data URLs: encode the body off the main actor.
        let body = try await transport.buildBody { try JSONEncoder().encode(request) }
        let submit = try transport.request(path: "videos", method: "POST", body: body)
        let job: VideoJob
        do {
            job = try await transport.send(submit)
        } catch {
            // W01/W06 honesty: the POST /videos was SENT. A definitive HTTP
            // rejection means no job exists and nothing was billed, so it is
            // recorded as a failed submission. Anything else leaves the
            // outcome genuinely unknown — a remote (possibly paid) job may or
            // may not exist. Record exactly that durably — never an automatic
            // resubmission candidate — and rethrow unchanged. Failures thrown
            // ABOVE this point (request building, JSON encoding) sent nothing
            // and must not record anything. The localized description
            // carries no key material: these errors are built from server
            // messages and URLError descriptions, never from request headers.
            if Self.isDefinitiveRejection(error) {
                jobController.recordRejectedSubmission(
                    modelID: request.model,
                    error: error.localizedDescription
                )
            } else {
                jobController.recordUnknownSubmission(
                    modelID: request.model,
                    error: error.localizedDescription
                )
            }
            throw error
        }
        activeJob = job
        // Durable record keyed by the remote job ID, persisted before any
        // poll result is relied upon. A failed write never aborts the flow
        // (JobController surfaces it as lastPersistenceError).
        jobController.recordVideoSubmission(
            remoteID: job.id,
            modelID: request.model,
            remoteStatus: job.status,
            error: job.error,
            cost: job.cost,
            prompt: request.prompt
        )
        // STUDIO-6: the POST is done and a remote job exists; the caller can
        // release its submit button while polling continues in the tray.
        onSubmitted(job)
        onUpdate(job)
        return try await runOwnedPollLoop(
            from: job, modelID: request.model, pollInterval: pollInterval, onUpdate: onUpdate
        )
    }

    /// True when a submit error proves the provider refused the request, so
    /// no remote job exists: an HTTP 4xx answer. Transport failures,
    /// cancellation, 5xx and undecodable bodies stay outcome-unknown, as
    /// does 408 (the server gave up waiting, which says nothing certain
    /// about what an intermediary already forwarded).
    static func isDefinitiveRejection(_ error: Error) -> Bool {
        guard case MediaServiceError.http(let status, _) = error else { return false }
        return (400...499).contains(status) && status != 408
    }

    /// Resumes polling for a durable job record (W09): restarts the owned
    /// poll loop for a job that already exists remotely, without any new
    /// submission — a resume never issues `POST /videos`. Use this after an
    /// app restart or a local stop (`JobRecord.stoppedLocally`) so the job
    /// survives the view that started it. Other jobs' polls are untouched.
    ///
    /// - Parameter record: a snapshot identifying the original local UUID.
    ///   The controller's latest pending-aware record is validated, never
    ///   the caller's potentially stale polling state or remote identity.
    /// - Throws: `MediaServiceError.resumeUnavailable` when the record has
    ///   disappeared, cannot be read, has no remote ID to poll, or already
    ///   reached a terminal state. Refusals leave existing loops untouched
    ///   and happen before callbacks, credentials, or network requests.
    func resume(
        _ record: JobRecord,
        pollInterval: Duration = .seconds(5),
        onUpdate: @escaping @Sendable (VideoJob) -> Void = { _ in }
    ) async throws -> VideoJob {
        // A tray can remain open while another service finishes this job.
        // Pending snapshots override SQLite; failed/missing reads must not
        // fall back to the caller's stale snapshot or a remote-ID match.
        guard let record = jobController.record(id: record.id) else {
            throw MediaServiceError.resumeUnavailable(
                "the current job record could not be loaded. Restore access to local job storage before trying again."
            )
        }
        guard jobController.persistenceConflicts[record.id] == nil else {
            throw MediaServiceError.resumeUnavailable("resolve the conflicting local job snapshots before polling.")
        }
        guard
            let remoteID = record.remoteID?
                .trimmingCharacters(in: .whitespacesAndNewlines), !remoteID.isEmpty
        else {
            throw MediaServiceError.resumeUnavailable(
                "the job never received a remote ID, so there is nothing to poll. Resubmitting is a user decision because it can duplicate a paid job."
            )
        }
        guard !record.pollingState.isTerminal else {
            throw MediaServiceError.resumeUnavailable(
                "the job already finished (\(record.pollingState.rawValue))."
            )
        }
        // Restarting the SAME job replaces its loop; other jobs keep polling.
        cancelLoop(remoteID: remoteID)
        // Seed the loop from the last known durable state; the first poll
        // goes to the canonical `videos/<remoteID>` route (or the record's
        // stored polling URL after origin validation) exactly like an
        // uninterrupted poll would.
        let initial = VideoJob(id: remoteID, status: record.lastRemoteStatus ?? "queued", cost: record.usageCost)
        onUpdate(initial)
        return try await runOwnedPollLoop(
            from: initial, modelID: record.modelID ?? "unknown",
            pollInterval: pollInterval, onUpdate: onUpdate
        )
    }

    /// Starts the owned polling task for `job` and awaits its terminal
    /// result. Shared by submit-then-poll and resume so both flows have the
    /// same cancellation and durability semantics.
    private func runOwnedPollLoop(
        from job: VideoJob,
        modelID: String,
        pollInterval: Duration,
        onUpdate: @escaping @Sendable (VideoJob) -> Void
    ) async throws -> VideoJob {
        activeJob = job
        pollGeneration += 1
        let generation = pollGeneration
        let remoteID = job.id
        let loop: Task<VideoJob, Error> = Task {
            try await pollUntilTerminal(job, modelID: modelID, pollInterval: pollInterval, onUpdate: onUpdate)
        }
        pollTasks[remoteID] = (generation, loop)
        inFlightRemoteIDs.insert(remoteID)
        // A resumed record (stopped locally, or left over from a previous
        // run) reads as running from the moment a loop owns it again.
        jobController.recordPollingStarted(remoteID: remoteID)
        defer {
            if pollTasks[remoteID]?.generation == generation {
                pollTasks[remoteID] = nil
                inFlightRemoteIDs.remove(remoteID)
            }
        }
        return try await withTaskCancellationHandler {
            try await loop.value
        } onCancel: {
            loop.cancel()
        }
    }

    /// Polls until a terminal status. Prefers the canonical `videos/<jobId>`
    /// route; a supplied `polling_url` is used only after it resolves and
    /// passes the exact origin policy, before any credential is attached to
    /// the request. Transient failures (network, 5xx, 429) are retried with
    /// capped exponential backoff; when retries run out — or a failure is
    /// not transient — the durable record becomes `.stoppedLocally` with a
    /// recoverable error so the tray offers Resume instead of "Running".
    private func pollUntilTerminal(
        _ initial: VideoJob,
        modelID: String,
        pollInterval: Duration,
        onUpdate: @escaping @Sendable (VideoJob) -> Void
    ) async throws -> VideoJob {
        var job = initial
        var consecutiveFailures = 0
        while !job.isTerminal {
            try Task.checkCancellation()
            let wait = consecutiveFailures == 0 ? pollInterval : retryPolicy.delay(forAttempt: consecutiveFailures)
            try await Task.sleep(for: wait)
            try Task.checkCancellation()
            do {
                let next: VideoJob = try await transport.send(pollRequest(for: job))
                // Identity must be checked before replacing state, following a
                // polling URL, publishing progress, persisting, or accounting.
                guard next.id == initial.id else {
                    throw MediaServiceError.decoding("The poll response belongs to a different video job.")
                }
                // Polls are sparse snapshots. Omitted cost keeps the last known
                // price; a reported zero is a real update, never an omission.
                job = VideoJob(
                    id: next.id, status: next.status, pollingURL: next.pollingURL,
                    generationId: next.generationId, unsignedURLs: next.unsignedURLs,
                    error: next.error, cost: next.cost ?? job.cost)
                consecutiveFailures = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let mapped = Self.mediaError(error)
                consecutiveFailures += 1
                if mapped.isTransient && consecutiveFailures <= retryPolicy.maxConsecutiveFailures {
                    continue
                }
                let note =
                    mapped.isTransient
                    ? "Stopped checking after \(consecutiveFailures) failed attempts: \(mapped.localizedDescription) The job may still be running — Resume to check again."
                    : "Stopped checking: \(mapped.localizedDescription) The job may still be running — Resume to check again."
                jobController.recordPollFailure(remoteID: job.id, error: note)
                throw mapped
            }
            // A response that lands just after Stop belongs to a cancelled
            // loop: do not report it as progress. A terminal answer is still
            // recorded below, because the job really did finish.
            if Task.isCancelled && !job.isTerminal { throw CancellationError() }
            // An identical snapshot is not a change: reassigning it would make
            // every observing view reload the job table on each poll.
            if activeJob != job { activeJob = job }
            jobController.recordPollUpdate(
                remoteID: job.id, remoteStatus: job.status, error: job.error, cost: job.cost
            )
            onUpdate(job)
        }
        // Terminal: persist the final state and cost regardless of outcome so
        // a completed job keeps its usage and a failure keeps its error.
        if job.isSuccess || job.cost != nil {
            UsageLedger.shared.record(.video, model: modelID, cost: job.cost, eventID: job.id)
        }
        jobController.recordTerminal(
            remoteID: job.id, remoteStatus: job.status, error: job.error, cost: job.cost
        )
        AppToasts.jobFinished(JobPollingState(remoteStatus: job.status), kind: "video")
        guard job.isSuccess else {
            throw VideoJobFailure(status: job.status, reason: job.error)
        }
        return job
    }

    private static func mediaError(_ error: Error) -> MediaServiceError {
        if let media = error as? MediaServiceError { return media }
        if error is URLError { return .transport(error.localizedDescription) }
        return .transport(error.localizedDescription)
    }

    private func pollRequest(for job: VideoJob) throws -> URLRequest {
        if let reference = job.pollingURL,
            !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            // Validate the exact origin policy before attaching credentials.
            let url = try MediaEndpointURL.pollingURL(reference)
            return try transport.request(url: url)
        }
        return try transport.request(path: "videos/\(job.id)")
    }

    private func contentRequest(remoteID: String, index: Int) throws -> URLRequest {
        guard !remoteID.isEmpty, !remoteID.contains("/"), !remoteID.contains("?"), !remoteID.contains("#"), index >= 0 else {
            throw MediaServiceError.invalidPath(remoteID)
        }
        return try transport.request(path: "videos/\(remoteID)/content", queryItems: [URLQueryItem(name: "index", value: String(index))])
    }

    /// Download through the canonical authenticated proxy, never unsigned URLs.
    func download(_ job: VideoJob, index: Int = 0) async throws -> (Data, String?) {
        try await transport.sendRaw(contentRequest(remoteID: job.id, index: index))
    }

    static let acceptedVideoMIMEs: Set<String> = ["video/mp4", "video/webm", "video/quicktime"]

    /// Streams the finished video to a temporary file (never fully in
    /// memory) and validates its content type. Caller owns the file.
    func downloadToFile(remoteID: String, index: Int = 0) async throws -> (URL, String) {
        let (file, contentType) = try await transport.downloadToFile(contentRequest(remoteID: remoteID, index: index))
        let mime =
            contentType?.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "video/mp4"
        guard Self.acceptedVideoMIMEs.contains(mime) else {
            try? FileManager.default.removeItem(at: file)
            throw MediaServiceError.decoding("The download was not a supported video (\(mime)).")
        }
        return (file, mime)
    }

    /// Downloads a finished job's video and saves it in ORB exactly once.
    /// Concurrent calls for the same job share one download; a job already
    /// linked to a creation that still exists returns it without any request.
    /// The video streams to disk and moves into the library — no bytes stay
    /// in memory. The durable record keeps the creation ID, so after a
    /// restart the tray knows the result is saved.
    func downloadAndSave(remoteID: String, store: SavedCreationsStore) async throws -> SavedCreation {
        let record = jobController.record(remoteID: remoteID)
        // Both ID lookup and remote-ID recovery use the same authoritative read.
        // A failed read is not absence: do not clear a link or start a download.
        if let existing = try store.creationForVideo(savedID: record?.savedCreationID, remoteID: remoteID) {
            if record?.savedCreationID == existing.id {
                if let record { jobController.retryPendingPersistence(id: record.id) }
            } else {
                // The authoritative lookup established the old ID is absent
                // and found this job's committed replacement. Ordinary linking
                // is first-wins, so release only that now-proven stale link.
                if record?.savedCreationID != nil {
                    jobController.clearSavedCreation(remoteID: remoteID)
                }
                jobController.recordSavedCreation(remoteID: remoteID, creationID: existing.id)
            }
            return existing
        }
        if record?.savedCreationID != nil {
            jobController.clearSavedCreation(remoteID: remoteID)
        }
        if let running = downloadTasks[remoteID] { return try await running.value }
        let task = Task<SavedCreation, Error> { @MainActor in
            let file: URL
            let mime: String
            if let retained = retainedDownloads[remoteID],
                FileManager.default.fileExists(atPath: retained.file.path)
            {
                (file, mime) = (retained.file, retained.mimeType)
            } else {
                retainedDownloads[remoteID] = nil
                (file, mime) = try await downloadToFile(remoteID: remoteID)
            }
            // Transfer ownership before the outer manifest save can fail.
            retainedDownloads[remoteID] = (file, mime)
            do {
                let creation = try await store.save(
                    fileAt: file, mimeType: mime, kind: .video,
                    modelID: record?.modelID ?? "unknown", prompt: record?.prompt, videoRemoteID: remoteID
                )
                retainedDownloads[remoteID] = nil
                jobController.recordSavedCreation(remoteID: remoteID, creationID: creation.id)
                return creation
            } catch {
                // SavedCreations preserves this file until both storage commits.
                // Retain our ownership for the next Retry or an explicit export.
                throw error
            }
        }
        downloadTasks[remoteID] = task
        downloadingRemoteIDs.insert(remoteID)
        defer {
            downloadTasks[remoteID] = nil
            downloadingRemoteIDs.remove(remoteID)
        }
        return try await task.value
    }

    /// Cancels one job's owned poll loop. The remote job keeps running and
    /// the durable record is marked `.stoppedLocally` — explicitly distinct
    /// from remote failure/cancellation and still resumable. A record that
    /// still says polling although no loop in this process owns it is
    /// demoted too, so Stop always leaves a job that can be resumed.
    func stopPolling(remoteID: String) {
        guard
            pollTasks[remoteID] != nil
                || jobController.record(remoteID: remoteID)?.pollingState == .polling
        else { return }
        jobController.recordStoppedLocally(remoteID: remoteID)
        AppToasts.jobFinished(.stoppedLocally, kind: "video")
        cancelLoop(remoteID: remoteID)
    }

    /// Cancels every owned polling task. Local stopping only ends polling;
    /// remote jobs keep running and `activeJob` keeps its last known state.
    func stopPolling() {
        var stopped = Set(pollTasks.keys)
        if let active = activeJob, !active.isTerminal { stopped.insert(active.id) }
        for remoteID in stopped {
            jobController.recordStoppedLocally(remoteID: remoteID)
        }
        if !stopped.isEmpty { AppToasts.jobFinished(.stoppedLocally, kind: "video") }
        for remoteID in Array(pollTasks.keys) { cancelLoop(remoteID: remoteID) }
    }

    private func cancelLoop(remoteID: String) {
        pollTasks[remoteID]?.task.cancel()
        pollTasks[remoteID] = nil
        inFlightRemoteIDs.remove(remoteID)
    }

    // MARK: Durable resume affordance (W09 step 3 wiring)

    /// Known records that can still be resumed (remote ID present, polling
    /// not terminal), including unsaved in-memory snapshots. Views use
    /// this passthrough instead of reaching into `JobController.shared`, so
    /// tests and alternate hosts stay isolated from shared state.
    var resumableRecords: [JobRecord] { jobController.resumableJobs() }

    /// Finished jobs whose video was never saved in ORB. Pending snapshots
    /// survive restart when the recovery journal is available.
    var downloadableRecords: [JobRecord] { jobController.downloadableJobs() }

    /// Every known job, with pending snapshots overriding stale database rows.
    var allJobRecords: [JobRecord] { jobController.allJobs() }

    /// All, resumable and downloadable records from ONE storage read
    /// (STUDIO-5). Views cache the result and refresh it on
    /// `jobRecordsRevision` / `activeJob` changes, never from `body`.
    struct JobRecordSnapshot: Equatable {
        var all: [JobRecord] = []
        var resumable: [JobRecord] = []
        var downloadable: [JobRecord] = []
        static let empty = JobRecordSnapshot()
    }

    /// Storage reads performed by `jobRecordSnapshot()` (diagnostics/tests).
    private(set) var jobSnapshotReads = 0

    func jobRecordSnapshot() -> JobRecordSnapshot {
        jobSnapshotReads += 1
        let all = jobController.allJobs()
        let conflicts = jobController.persistenceConflicts
        return JobRecordSnapshot(
            all: all,
            resumable: all.filter { $0.isResumable && conflicts[$0.id] == nil },
            downloadable: all.filter { $0.needsDownload && conflicts[$0.id] == nil }
        )
    }

    /// Dismisses a finished or failed job from the tray (STUDIO-4). Refused
    /// while this process still polls it, or when it is resumable,
    /// downloadable or unsaved.
    @discardableResult
    func dismissJob(_ record: JobRecord) -> Bool {
        guard !isRunInFlight(for: record) else { return false }
        return jobController.dismiss(id: record.id)
    }

    var unsavedJobRecordCount: Int { jobController.unsavedRecordCount }
    var unsavedJobRecords: [JobRecord] { jobController.pendingRecords }
    var jobPersistenceErrors: [UUID: String] { jobController.persistenceErrors }
    var memoryOnlyJobRecordIDs: Set<UUID> { jobController.memoryOnlyRecordIDs }
    var jobPersistenceConflicts: [UUID: JobPersistenceConflict] { jobController.persistenceConflicts }
    var jobPersistenceIssueRecords: [JobRecord] {
        allJobRecords.filter { jobPersistenceErrors[$0.id] != nil }
    }
    var jobPersistenceWarning: String? {
        guard unsavedJobRecordCount > 0 || durablePersistenceError != nil else { return nil }
        let memoryCount = memoryOnlyJobRecordIDs.count
        let journalCount = unsavedJobRecordCount - memoryCount
        var parts: [String] = []
        if journalCount > 0 {
            parts.append(
                "\(journalCount) unsaved job record(s) are backed by the local recovery journal and can be recovered after restart. Conflicts require a local choice before saving."
            )
        }
        if memoryCount > 0 {
            parts.append(
                "\(memoryCount) job record(s) have latest changes kept only in memory. These changes will be lost when ORB quits; retry saving before closing.")
        }
        if unsavedJobRecordCount == 0 {
            parts.append("Local job recovery needs attention. Saved SQLite records remain durable; see the recovery error below.")
        }
        parts.append("Retry and conflict resolution only change local records; they never submit or bill another job.")
        return parts.joined(separator: " ")
    }

    @discardableResult
    func resolveJobPersistenceConflict(id: UUID, resolution: JobPersistenceResolution, reviewToken: UUID? = nil) -> Bool {
        jobController.resolvePendingPersistence(id: id, resolution: resolution, reviewToken: reviewToken)
    }

    /// Local-only retry, optionally scoped to one original UUID. Never calls
    /// transport, restarts polling, downloads results or records usage again.
    @discardableResult
    func retryPendingJobPersistence(id: UUID? = nil) -> Int {
        jobController.retryPendingPersistence(id: id)
    }

    /// Last persistence failure from the durable store, surfaced beside the
    /// resume affordance so a failed write is visible, never silent.
    var durablePersistenceError: String? { jobController.lastPersistenceError }

    /// True while this service's owned poll loop is running for the record's
    /// remote job. Deliberately reads the in-flight set rather than
    /// `activeJob`: after a local stop `activeJob` still holds the last
    /// known (non-terminal) state, but no run is in flight.
    func isRunInFlight(for record: JobRecord) -> Bool {
        guard let remoteID = record.remoteID else { return false }
        return inFlightRemoteIDs.contains(remoteID)
    }
}
