import Foundation

/// Platform-independent thermal pressure level mirrored from `ProcessInfo.ThermalState`.
public enum BackgroundThermalState: Sendable, Equatable {
    case nominal, fair, serious, critical
}

/// Shared power and thermal pause gate for background Vision scans.
/// Pauses in Low Power Mode or when thermal state is `.serious`/`.critical`.
public struct BackgroundWorkGate: Sendable {
    public typealias StateProvider = @Sendable () -> (lowPowerMode: Bool, thermalState: BackgroundThermalState)

    public static let defaultPollIntervalNanoseconds: UInt64 = 30_000_000_000
    public static let shared = BackgroundWorkGate()

    public let pollIntervalNanoseconds: UInt64
    private let stateProvider: StateProvider

    public init(
        pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
        stateProvider: @escaping StateProvider = { BackgroundWorkGate.systemState() }
    ) {
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.stateProvider = stateProvider
    }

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

    /// Waits while paused. Returns `true` when work may proceed, or `false` if cancelled.
    public func waitIfPaused(
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        onPause: @Sendable () -> Void = {}
    ) async -> Bool {
        while isPaused {
            if isCancelled() || Task.isCancelled { return false }
            onPause()
            do { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) } catch { return false }
        }
        return !(isCancelled() || Task.isCancelled)
    }
}
