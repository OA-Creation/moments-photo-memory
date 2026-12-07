import Foundation
import Network
import Observation

/// Whether macOS says this Mac is online, for the photo viewer to say why an
/// original from iCloud didn't come. Nothing here asks a server. Until macOS
/// has answered, the Mac counts as online, so nothing claims "offline"
/// without its word. Started at launch, so it has answered by the time a
/// photo opens.
@MainActor
@Observable
final class NetworkStatus {
    static let shared = NetworkStatus()

    private(set) var isOnline = true

    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { (path: NWPath) in
            let online: Bool = path.status == .satisfied
            Task { @MainActor in
                NetworkStatus.shared.update(online)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momentsphotomemory.Moments.network-status"))
    }

    private func update(_ online: Bool) {
        if isOnline != online { isOnline = online }
    }
}
