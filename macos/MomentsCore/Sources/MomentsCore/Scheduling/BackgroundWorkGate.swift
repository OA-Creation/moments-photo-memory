import Foundation
#if os(macOS) || os(iOS)
import Dispatch
#endif

/// Platform-independent thermal pressure level mirrored from `ProcessInfo.ThermalState`.
public enum BackgroundThermalState: Sendable, Equatable {
    case nominal, fair, serious, critical
}

/// Shared power and thermal pause gate for background Vision scans.
/// Pauses in Low Power Mode or when thermal state is `.serious`/`.critical`.
///
/// On Apple platforms, `BackgroundWorkGate.shared` observes
/// `NSProcessInfoPowerStateDidChange` and `ProcessInfo.thermalStateDidChangeNotification`
/// so paused tasks wake immediately on recovery with zero idle polling in Low Power Mode.
public struct BackgroundWorkGate: Sendable {
    public typealias StateProvider = @Sendable () -> (lowPowerMode: Bool, thermalState: BackgroundThermalState)

    public static let defaultPollIntervalNanoseconds: UInt64 = 30_000_000_000
    public static let minimumPollIntervalNanoseconds: UInt64 = 1_000_000
    public static let customCancellationPollIntervalNanoseconds: UInt64 = 100_000_000

    #if os(macOS) || os(iOS)
    public static let shared = BackgroundWorkGate(notificationCenter: .default)
    #else
    public static let shared = BackgroundWorkGate()
    #endif

    /// Non-pausing gate used as the default for direct `.run(...)` helpers so
    /// headless unit tests never hang when the host Mac is hot or in Low Power Mode.
    public static let alwaysOpen = BackgroundWorkGate(stateProvider: { (false, .nominal) })

    public let pollIntervalNanoseconds: UInt64
    private let stateProvider: StateProvider
    #if os(macOS) || os(iOS)
    private let notificationCenter: NotificationCenter?
    #endif

    public init(
        pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
        stateProvider: @escaping StateProvider = { BackgroundWorkGate.systemState() }
    ) {
        self.pollIntervalNanoseconds = max(Self.minimumPollIntervalNanoseconds, pollIntervalNanoseconds)
        self.stateProvider = stateProvider
        #if os(macOS) || os(iOS)
        self.notificationCenter = nil
        #endif
    }

    #if os(macOS) || os(iOS)
    public init(
        notificationCenter: NotificationCenter,
        pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
        stateProvider: @escaping StateProvider = { BackgroundWorkGate.systemState() }
    ) {
        self.pollIntervalNanoseconds = max(Self.minimumPollIntervalNanoseconds, pollIntervalNanoseconds)
        self.stateProvider = stateProvider
        self.notificationCenter = notificationCenter
    }
    #endif

    public static func shouldPause(lowPowerMode: Bool, thermalState: BackgroundThermalState) -> Bool {
        lowPowerMode || thermalState == .serious || thermalState == .critical
    }

    public static func systemState() -> (lowPowerMode: Bool, thermalState: BackgroundThermalState) {
        #if os(macOS) || os(iOS)
        let info = ProcessInfo.processInfo
        let thermal: BackgroundThermalState = switch info.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
        return (info.isLowPowerModeEnabled, thermal)
        #else
        return (false, .nominal)
        #endif
    }

    public var isPaused: Bool {
        let state = stateProvider()
        return Self.shouldPause(lowPowerMode: state.lowPowerMode, thermalState: state.thermalState)
    }

    /// Waits while paused. Invokes `onPause` once per pause entry.
    /// Returns `true` when work may proceed, or `false` if cancelled.
    ///
    /// When `isCancelled` is `nil` (the default) on Apple notification-backed gates,
    /// paused tasks suspend with zero idle wakeups until a power/thermal notification
    /// or `Task.cancel()` fires. Supplying a custom `isCancelled` closure adds a light
    /// cancellation check so flag-based cancellation never hangs while suspended.
    public func waitIfPaused(
        isCancelled: (@Sendable () -> Bool)? = nil,
        onPause: @Sendable () -> Void = {}
    ) async -> Bool {
        let checkCancelled: @Sendable () -> Bool = { (isCancelled?() ?? false) || Task.isCancelled }
        var notifiedPause = false
        while isPaused {
            if checkCancelled() { return false }
            if !notifiedPause {
                notifiedPause = true
                onPause()
            }
            #if os(macOS) || os(iOS)
            if let center = notificationCenter {
                let woke = await waitForSystemWakeup(center: center, isCancelled: isCancelled)
                if !woke { return false }
                continue
            }
            #endif
            if checkCancelled() { return false }
            do { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) } catch { return false }
        }
        return !checkCancelled()
    }

    #if os(macOS) || os(iOS)
    private func waitForSystemWakeup(
        center: NotificationCenter,
        isCancelled: (@Sendable () -> Bool)?
    ) async -> Bool {
        final class WakeBox: @unchecked Sendable {
            private let lock = NSLock()
            private let center: NotificationCenter
            private var continuation: CheckedContinuation<Bool, Never>?
            private var observers: [NSObjectProtocol] = []
            private var cancelTimer: DispatchSourceTimer?
            private var done = false
            private var pendingResult: Bool?

            init(center: NotificationCenter) { self.center = center }

            func install(
                continuation: CheckedContinuation<Bool, Never>,
                observers: [NSObjectProtocol],
                isOpen: () -> Bool,
                isCancelled: () -> Bool,
                customCancellationCheck: (@Sendable () -> Bool)?,
                cancelPollNanoseconds: Int
            ) {
                let immediate: (CheckedContinuation<Bool, Never>, [NSObjectProtocol], Bool)? = lock.withLock {
                    if done {
                        return (continuation, observers, pendingResult ?? false)
                    }
                    if isCancelled() {
                        done = true
                        return (continuation, observers, false)
                    }
                    if isOpen() {
                        done = true
                        return (continuation, observers, true)
                    }
                    self.continuation = continuation
                    self.observers = observers
                    if let customCancellationCheck {
                        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                        let interval = DispatchTimeInterval.nanoseconds(cancelPollNanoseconds)
                        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
                        timer.setEventHandler { [weak self] in
                            if customCancellationCheck() {
                                self?.finish(with: false)
                            }
                        }
                        self.cancelTimer = timer
                        timer.resume()
                    }
                    return nil
                }
                if let (cont, tokens, result) = immediate {
                    for token in tokens { center.removeObserver(token) }
                    cont.resume(returning: result)
                }
            }

            func finish(with value: Bool) {
                let (cont, tokens, timer): (CheckedContinuation<Bool, Never>?, [NSObjectProtocol], DispatchSourceTimer?) = lock.withLock {
                    guard !done else { return (nil, [], nil) }
                    done = true
                    pendingResult = value
                    let c = continuation
                    continuation = nil
                    let o = observers
                    observers = []
                    let t = cancelTimer
                    cancelTimer = nil
                    return (c, o, t)
                }
                timer?.cancel()
                for token in tokens { center.removeObserver(token) }
                cont?.resume(returning: value)
            }
        }

        let box = WakeBox(center: center)
        let cancelPollNs = Int(min(pollIntervalNanoseconds, Self.customCancellationPollIntervalNanoseconds))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let wake: @Sendable (Notification) -> Void = { _ in
                    box.finish(with: true)
                }
                let powerObserver = center.addObserver(
                    forName: .NSProcessInfoPowerStateDidChange,
                    object: nil,
                    queue: nil,
                    using: wake
                )
                let thermalObserver = center.addObserver(
                    forName: ProcessInfo.thermalStateDidChangeNotification,
                    object: nil,
                    queue: nil,
                    using: wake
                )
                box.install(
                    continuation: continuation,
                    observers: [powerObserver, thermalObserver],
                    isOpen: { !self.isPaused },
                    isCancelled: { (isCancelled?() ?? false) || Task.isCancelled },
                    customCancellationCheck: isCancelled,
                    cancelPollNanoseconds: cancelPollNs
                )
            }
        } onCancel: {
            box.finish(with: false)
        }
    }
    #endif
}
