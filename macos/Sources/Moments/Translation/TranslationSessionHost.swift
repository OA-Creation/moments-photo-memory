import Foundation
import MomentsCore
import Observation
import SwiftUI
import Translation

/// One protected translation item sent to an Apple `TranslationSession`
/// (either directly via `TranslationSession(installedSource:target:)` on
/// iOS/macOS 26+ or bridged through `TranslationSessionHost` on macOS 15).
struct TranslationSessionPayload: Equatable, Hashable, Sendable {
    let id: String
    let protectedText: ProtectedText
    /// When `true`, sends `protectedText.originalText` verbatim without
    /// placeholders or `skipsTranslation` (used as a safe fallback if an older
    /// NMT build corrupts placeholder tokens).
    let bypassProtection: Bool

    init(
        id: String,
        protectedText: ProtectedText,
        bypassProtection: Bool = false
    ) {
        self.id = id
        self.protectedText = protectedText
        self.bypassProtection = bypassProtection
    }
}

/// Bridge contract between `AppleTranslationEngine` and the zero-size SwiftUI
/// `TranslationSessionHost` mounted at the root of the Mac and iPhone apps.
protocol TranslationSessionBridging: Sendable {
    /// Explicitly triggers Apple's native language-pack download sheet via
    /// `TranslationSession.prepareTranslation()`.
    ///
    /// MUST ONLY be called in response to an explicit user tap on the inline
    /// download prompt — never during automatic or background translation.
    func prepareLanguagePack(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async throws

    /// Translates a homogeneous `(source, target)` batch through the SwiftUI
    /// `.translationTask` session bridge (used on macOS 15.0–15.x where
    /// `TranslationSession(installedSource:target:)` is unavailable).
    ///
    /// Callers MUST confirm `LanguageAvailability == .installed` before
    /// invoking this method so `.translationTask` never pops a surprise
    /// download dialog.
    func translateBatchViaHost(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String]
}

/// Pair of source and target languages used to track active download prompts.
struct TranslationLanguagePair: Equatable, Hashable, Sendable {
    let source: TranslationLanguage
    let target: TranslationLanguage
}

/// Coordinates the zero-size SwiftUI `.translationTask` host so:
/// 1. All OS versions (macOS 15+, macOS 26+, iOS 26+) can run explicit
///    user-initiated `session.prepareTranslation()` downloads on demand.
/// 2. macOS 15.0–15.x can bridge already-installed batch translations through
///    a single invisible root host without leaking SwiftUI into services.
@MainActor
@Observable
final class TranslationSessionHostController: TranslationSessionBridging {
    private enum JobKind {
        case prepareDownload(
            continuation: CheckedContinuation<Void, Error>
        )
        case translateBatch(
            payloads: [TranslationSessionPayload],
            preferHighFidelity: Bool,
            continuation: CheckedContinuation<[String: String], Error>
        )
    }

    private struct QueuedJob {
        let id: UUID
        let source: TranslationLanguage
        let target: TranslationLanguage
        let preferHighFidelity: Bool
        let kind: JobKind
    }

    /// Current `.translationTask` configuration bound by `TranslationSessionHost`.
    private(set) var configuration: TranslationSession.Configuration?

    /// Whether at least one `TranslationSessionHost` view is currently mounted.
    private(set) var isHostAttached: Bool = false

    /// The language pair currently presenting Apple's download confirmation
    /// sheet, if any (observed by inline UI prompts).
    private(set) var activeDownloadPair: TranslationLanguagePair?

    /// Counts how many times a configuration was created or invalidated
    /// (verified by unit tests to ensure sequential jobs stay serialized and
    /// same-pair jobs invalidate properly).
    @ObservationIgnored private(set) var configurationActivationCount: Int = 0

    /// Tracks each mounted `TranslationSessionHost` instance by token so
    /// overlapping SwiftUI view rebuilds or multiple Mac windows never tear
    /// down an active host when an older view instance disappears.
    @ObservationIgnored private var attachedHostTokens: Set<UUID> = []

    /// Job whose configuration has been activated and is awaiting `.translationTask`.
    @ObservationIgnored private var activeJob: QueuedJob?

    /// `true` while `handleSession` (or `completeActiveJobForTesting`) is
    /// actively awaiting a `TranslationSession` call. Prevents `enqueue` from
    /// mutating `configuration` and cancelling the running `.translationTask`.
    @ObservationIgnored private var isExecutingSession: Bool = false
    @ObservationIgnored private var executingJobID: UUID?
    @ObservationIgnored private var executingSessionCancel: (() -> Void)?
    @ObservationIgnored private var cancelledExecutingJobIDs: Set<UUID> = []

    @ObservationIgnored private var pendingJobs: [QueuedJob] = []

    init() {}

    /// Registers a mounted `TranslationSessionHost` instance and returns its token.
    @discardableResult
    func attachHost(token: UUID = UUID()) -> UUID {
        attachedHostTokens.insert(token)
        isHostAttached = true
        return token
    }

    /// Unregisters a previously attached host token. Queued jobs are only
    /// failed once the last host instance detaches.
    func detachHost(token: UUID) {
        attachedHostTokens.remove(token)
        guard attachedHostTokens.isEmpty else { return }
        isHostAttached = false
        let error = TranslationEngineError.engineUnavailable(reason: "TranslationSessionHost detached")
        failAllJobs(with: error)
        configuration = nil
        activeDownloadPair = nil
    }

    /// Removes all attached host registrations (for teardown and tests).
    func detachAllHosts() {
        attachedHostTokens.removeAll()
        isHostAttached = false
        let error = TranslationEngineError.engineUnavailable(reason: "TranslationSessionHost detached")
        failAllJobs(with: error)
        configuration = nil
        activeDownloadPair = nil
    }

    // MARK: - TranslationSessionBridging

    func prepareLanguagePack(
        from source: TranslationLanguage,
        to target: TranslationLanguage
    ) async throws {
        guard isHostAttached else {
            throw TranslationEngineError.engineUnavailable(reason: "TranslationSessionHost is not attached")
        }
        let jobID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                    return
                }
                let job = QueuedJob(
                    id: jobID,
                    source: source,
                    target: target,
                    preferHighFidelity: true,
                    kind: .prepareDownload(continuation: continuation)
                )
                enqueue(job)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelJob(id: jobID)
            }
        }
    }

    func translateBatchViaHost(
        _ payloads: [TranslationSessionPayload],
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) async throws -> [String: String] {
        guard !payloads.isEmpty else { return [:] }
        guard isHostAttached else {
            throw TranslationEngineError.engineUnavailable(reason: "TranslationSessionHost is not attached")
        }
        let jobID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                    return
                }
                let job = QueuedJob(
                    id: jobID,
                    source: source,
                    target: target,
                    preferHighFidelity: preferHighFidelity,
                    kind: .translateBatch(
                        payloads: payloads,
                        preferHighFidelity: preferHighFidelity,
                        continuation: continuation
                    )
                )
                enqueue(job)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelJob(id: jobID)
            }
        }
    }

    // MARK: - SwiftUI .translationTask Callback

    /// Invoked by `TranslationSessionHost`'s `.translationTask` whenever
    /// `configuration` is assigned or invalidated.
    func handleSession(_ session: TranslationSession) async {
        guard !isExecutingSession, let job = activeJob else { return }
        // Transition from pending-activation (`activeJob`) into
        // actively-executing (`isExecutingSession == true`) so new jobs stay
        // queued until this session finishes and never mutate `configuration`.
        activeJob = nil
        isExecutingSession = true
        executingJobID = job.id
        if #available(iOS 26.0, macOS 26.0, *) {
            executingSessionCancel = { session.cancel() }
        } else {
            executingSessionCancel = nil
        }

        defer {
            isExecutingSession = false
            executingJobID = nil
            executingSessionCancel = nil
            cancelledExecutingJobIDs.remove(job.id)
            startNextJobIfIdle()
        }

        switch job.kind {
        case .prepareDownload(let continuation):
            activeDownloadPair = TranslationLanguagePair(source: job.source, target: job.target)
            defer { activeDownloadPair = nil }
            do {
                try await session.prepareTranslation()
                if cancelledExecutingJobIDs.contains(job.id) || Task.isCancelled {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume()
                }
            } catch {
                let mapped = AppleTranslationEngine.mapTranslationError(
                    error,
                    source: job.source,
                    target: job.target
                )
                if mapped == .cancelled || cancelledExecutingJobIDs.contains(job.id) {
                    MomentsLog.notice(.app, "translation-prepare-cancelled")
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    MomentsLog.error(.app, "translation-prepare-failed", error: error)
                    continuation.resume(throwing: mapped)
                }
            }

        case .translateBatch(let payloads, _, let continuation):
            do {
                let translated = try await AppleTranslationEngine.runBatch(
                    payloads: payloads,
                    using: session,
                    source: job.source,
                    target: job.target
                )
                if cancelledExecutingJobIDs.contains(job.id) || Task.isCancelled {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume(returning: translated)
                }
            } catch {
                let mapped = AppleTranslationEngine.mapTranslationError(
                    error,
                    source: job.source,
                    target: job.target
                )
                if mapped == .cancelled || cancelledExecutingJobIDs.contains(job.id) {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    MomentsLog.error(.app, "translation-host-batch-failed", error: error)
                    continuation.resume(throwing: mapped)
                }
            }
        }
    }

    /// Test helper: executes the currently active job with a custom async
    /// closure under the exact same `isExecutingSession` serialization guard
    /// used by `handleSession(_:)`.
    func completeActiveJobForTesting(
        prepare: () async throws -> Void = {},
        translate: ([TranslationSessionPayload], TranslationLanguage, TranslationLanguage) async throws -> [String: String] = { _, _, _ in [:] }
    ) async {
        guard !isExecutingSession, let job = activeJob else { return }
        activeJob = nil
        isExecutingSession = true
        executingJobID = job.id
        executingSessionCancel = nil

        defer {
            isExecutingSession = false
            executingJobID = nil
            executingSessionCancel = nil
            cancelledExecutingJobIDs.remove(job.id)
            startNextJobIfIdle()
        }

        switch job.kind {
        case .prepareDownload(let continuation):
            activeDownloadPair = TranslationLanguagePair(source: job.source, target: job.target)
            defer { activeDownloadPair = nil }
            do {
                try await prepare()
                if cancelledExecutingJobIDs.contains(job.id) {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume()
                }
            } catch {
                if cancelledExecutingJobIDs.contains(job.id) {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume(throwing: error)
                }
            }

        case .translateBatch(let payloads, _, let continuation):
            do {
                let output = try await translate(payloads, job.source, job.target)
                if cancelledExecutingJobIDs.contains(job.id) {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume(returning: output)
                }
            } catch {
                if cancelledExecutingJobIDs.contains(job.id) {
                    continuation.resume(throwing: TranslationEngineError.cancelled)
                } else {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Queue Management

    private func enqueue(_ job: QueuedJob) {
        pendingJobs.append(job)
        startNextJobIfIdle()
    }

    private func startNextJobIfIdle() {
        guard activeJob == nil, !isExecutingSession, !pendingJobs.isEmpty else { return }
        let next = pendingJobs.removeFirst()
        activeJob = next
        activateConfiguration(
            source: next.source,
            target: next.target,
            preferHighFidelity: next.preferHighFidelity
        )
    }

    private func activateConfiguration(
        source: TranslationLanguage,
        target: TranslationLanguage,
        preferHighFidelity: Bool
    ) {
        let sourceLocale = Locale.Language(identifier: source.appleTranslationIdentifier)
        let targetLocale = Locale.Language(identifier: target.appleTranslationIdentifier)
        configurationActivationCount += 1

        if #available(iOS 26.4, macOS 26.4, *) {
            let strategy: TranslationSession.Strategy = preferHighFidelity ? .highFidelity : .lowLatency
            if var existing = configuration,
               existing.source == sourceLocale,
               existing.target == targetLocale,
               existing.preferredStrategy == strategy
            {
                existing.invalidate()
                configuration = existing
            } else {
                configuration = TranslationSession.Configuration(
                    source: sourceLocale,
                    target: targetLocale,
                    preferredStrategy: strategy
                )
            }
        } else {
            if var existing = configuration,
               existing.source == sourceLocale,
               existing.target == targetLocale
            {
                existing.invalidate()
                configuration = existing
            } else {
                configuration = TranslationSession.Configuration(
                    source: sourceLocale,
                    target: targetLocale
                )
            }
        }
    }

    private func cancelJob(id: UUID) {
        if let index = pendingJobs.firstIndex(where: { $0.id == id }) {
            let job = pendingJobs.remove(at: index)
            resumeCancelled(job)
            return
        }
        if let current = activeJob, current.id == id {
            activeJob = nil
            resumeCancelled(current)
            startNextJobIfIdle()
            return
        }
        if executingJobID == id {
            cancelledExecutingJobIDs.insert(id)
            executingSessionCancel?()
        }
    }

    private func failAllJobs(with error: Error) {
        if let current = activeJob {
            activeJob = nil
            resume(current, throwing: error)
        }
        if let executingID = executingJobID {
            cancelledExecutingJobIDs.insert(executingID)
            executingSessionCancel?()
        }
        let queued = pendingJobs
        pendingJobs.removeAll()
        for job in queued {
            resume(job, throwing: error)
        }
    }

    private func resumeCancelled(_ job: QueuedJob) {
        resume(job, throwing: TranslationEngineError.cancelled)
    }

    private func resume(_ job: QueuedJob, throwing error: Error) {
        switch job.kind {
        case .prepareDownload(let continuation):
            continuation.resume(throwing: error)
        case .translateBatch(_, _, let continuation):
            continuation.resume(throwing: error)
        }
    }
}

/// Zero-size, non-interactive SwiftUI view that mounts Apple's `.translationTask`
/// modifier at the app root without affecting layout or accessibility.
struct TranslationSessionHost: View {
    let controller: TranslationSessionHostController
    @State private var hostToken = UUID()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onAppear {
                controller.attachHost(token: hostToken)
            }
            .onDisappear {
                controller.detachHost(token: hostToken)
            }
            .translationTask(controller.configuration) { session in
                await controller.handleSession(session)
            }
    }
}

extension View {
    /// Attaches a zero-size `TranslationSessionHost` in the background so
    /// explicit language-pack downloads and macOS 15 translation sessions work
    /// anywhere in the scene.
    func translationSessionHost(_ controller: TranslationSessionHostController) -> some View {
        background {
            TranslationSessionHost(controller: controller)
        }
    }
}
