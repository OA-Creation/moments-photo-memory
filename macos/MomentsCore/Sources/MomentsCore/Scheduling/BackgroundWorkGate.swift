import Foundation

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
    public func waitIfPaused(
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        onPause: @Sendable () -> Void = {}
    ) async -> Bool {
        var notifiedPause = false
        while isPaused {
            if isCancelled() || Task.isCancelled { return false }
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
            do { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) } catch { return false }
        }
        return !(isCancelled() || Task.isCancelled)
    }

    #if os(macOS) || os(iOS)
    private func waitForSystemWakeup(
        center: NotificationCenter,
        isCancelled: @Sendable () -> Bool
    ) async -> Bool {
        final class WakeBox: @unchecked Sendable {
            private let lock = NSLock()
            private let center: NotificationCenter
            private var continuation: CheckedContinuation<Bool, Never>?
            private var observers: [NSObjectProtocol] = []
            private var done = false

            init(center: NotificationCenter) { self.center = center }

            func install(
                continuation: CheckedContinuation<Bool, Never>,
                observers: [NSObjectProtocol],
                isOpen: () -> Bool,
                isCancelled: () -> Bool
            ) {
                let immediate: Bool? = lock.withLock {
                    if done { return nil }
                    self.continuation = continuation
                    self.observers = observers
                    if isCancelled() { return false }
                    if isOpen() { return true }
                    return nil
                }
                if let immediate {
                    finish(with: immediate)
                }
            }

            func finish(with value: Bool) {
                let (cont, tokens): (CheckedContinuation<Bool, Never>?, [NSObjectProtocol]) = lock.withLock {
                    guard !done else { return (nil, []) }
                    done = true
                    let c = continuation
                    continuation = nil
                    let o = observers
                    observers = []
                    return (c, o)
                }
                for token in tokens { center.removeObserver(token) }
                cont?.resume(returning: value)
            }
        }

        let box = WakeBox(center: center)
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
                    isCancelled: { isCancelled() || Task.isCancelled }
                )
            }
        } onCancel: {
            box.finish(with: false)
        }
    }
    #endif
}
