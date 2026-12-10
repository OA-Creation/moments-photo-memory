import Foundation
import MomentsCore

extension OfflinePlaces {
    /// The countries, towns and time zones built into the app (about
    /// 1.9 MB, `Resources/OfflinePlaces/`), read on first use; nil if a file
    /// is missing or damaged. Reading them asks nothing of the network.
    static let shipped: OfflinePlaces? = {
        func data(_ name: String) -> Data? {
            guard let url = Bundle.main.url(forResource: name, withExtension: "bin") else { return nil }
            return try? Data(contentsOf: url)
        }
        guard let countries = data("OfflineCountries").flatMap(OfflineAreaMap.init(data:)),
              let towns = data("OfflineTowns").flatMap(OfflineTowns.init(data:)),
              let timeZones = data("OfflineTimeZones").flatMap(OfflineAreaMap.init(data:)) else {
            MomentsLog.error(.app, "offline-places-unreadable")
            return nil
        }
        return OfflinePlaces(countries: countries, towns: towns, timeZones: timeZones)
    }()
}
