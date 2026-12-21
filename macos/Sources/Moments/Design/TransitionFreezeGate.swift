import Foundation
import Observation
import os

/// Coordinates transition-time deferral across Mac and iPhone without polling.
///
/// While any transition token is active (`isInFlight == true`), secondary work
/// (high-res decodes, Vision saliency, background SwiftData fetches, neighbor
/// pre-warming) suspends cooperatively via `waitUntilSettled()`. When the last
/// token ends — or automatically after `maxDuration` if an animation is
/// interrupted — every queued waiter resumes immediately in FIFO order.
@MainActor
@Observable
final class TransitionFreezeGate {
    static let shared = TransitionFreezeGate()

    struct Token: Hashable, Sendable {
        let id: UUID
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private enum WaiterState {
        case pending
        case registered
        case cancelled
        case resumed
    }

    private var activeTokens: Set<UUID> = []
    @ObservationIgnored private var waiters: [Waiter] = []
    @ObservationIgnored private var safetyTimers: [UUID: Task<Void, Never>] = [:]

    #if DEBUG
    enum WaiterEvent {
        case enqueued(UUID)
        case resumed(UUID)
    }
    @ObservationIgnored var observeWaiter: ((WaiterEvent) -> Void)?
    #endif

    var isInFlight: Bool { !activeTokens.isEmpty }

    init() {}

    /// Starts a transition freeze window with an automatic safety expiration so
    /// an interrupted or cancelled gesture/animation can never deadlock waiters.
    func begin(maxDuration: Duration = .milliseconds(550)) -> Token {
        let token = Token(id: UUID())
        activeTokens.insert(token.id)
        safetyTimers[token.id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: maxDuration)
            guard !Task.isCancelled else { return }
            self?.end(token)
        }
        return token
    }

    /// Ends a transition token, cancelling its safety timer. When no active
    /// tokens remain, resumes all suspended waiters in FIFO order.
    func end(_ token: Token) {
        safetyTimers.removeValue(forKey: token.id)?.cancel()
        guard activeTokens.remove(token.id) != nil else { return }
        if activeTokens.isEmpty {
            resumeAllWaiters()
        }
    }

    /// Clears all active tokens and immediately resumes every waiter in FIFO order.
    func endAll() {
        let timers = safetyTimers.values
        safetyTimers.removeAll()
        for timer in timers { timer.cancel() }
        if !activeTokens.isEmpty {
            activeTokens.removeAll()
        }
        resumeAllWaiters()
    }

    /// Returns immediately without suspending when idle; otherwise suspends
    /// cooperatively until all active transitions settle or the awaiting task
    /// is cancelled.
    func waitUntilSettled() async {
        guard !activeTokens.isEmpty, !Task.isCancelled else { return }
        let waiterID = UUID()
        let state = OSAllocatedUnfairLock(initialState: WaiterState.pending)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let isIdle = activeTokens.isEmpty
                let shouldResumeImmediately = state.withLock { current -> Bool in
                    if current == .cancelled || isIdle || Task.isCancelled {
                        current = .resumed
                        return true
                    }
                    current = .registered
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: continuation))
                #if DEBUG
                observeWaiter?(.enqueued(waiterID))
                #endif
            }
        } onCancel: {
            let shouldCancelRegistered = state.withLock { current -> Bool in
                switch current {
                case .pending:
                    current = .cancelled
                    return false
                case .registered:
                    current = .cancelled
                    return true
                case .cancelled, .resumed:
                    return false
                }
            }
            if shouldCancelRegistered {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(id: waiterID)
                }
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        #if DEBUG
        observeWaiter?(.resumed(waiter.id))
        #endif
        waiter.continuation.resume()
    }

    private func resumeAllWaiters() {
        guard !waiters.isEmpty else { return }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            #if DEBUG
            observeWaiter?(.resumed(waiter.id))
            #endif
            waiter.continuation.resume()
        }
    }
}
