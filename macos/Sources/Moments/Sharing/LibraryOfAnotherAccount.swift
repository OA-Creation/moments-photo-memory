// high-risk: sharing: keeps a library out of the iCloud of an account it does not belong to
import Foundation
import MomentsCore
import SwiftData

/// The Mac has the library of one Apple Account and another one is signed in
/// (``LibraryAccount``): nothing is sent, fetched or removed until the earlier
/// account is back or the person goes on with this one.
struct LibraryOfAnotherAccount: Equatable {
    /// The account signed in now.
    let signedIn: String
    /// Whether the person may go on with it.
    var mayMove = false

    /// Whether the library has nothing a person could miss. A new one already
    /// holds decisions, its own notes among them. Nil: no library is open yet.
    static func isEmpty(_ container: ModelContainer?) throws -> Bool {
        guard let container else { return true }
        let context = ModelContext(container)
        func has<Model: PersistentModel>(_ type: Model.Type) throws -> Bool {
            try context.fetchCount(FetchDescriptor<Model>()) > 0
        }
        for type in SchemaV14.models where type != LocalDecision.self {
            if try has(type) { return false }
        }
        return true
    }

    /// Small groups are shares too.
    static func hasGroups(_ container: ModelContainer?) throws -> Bool {
        guard let container else { return false }
        let couple: String = SyncModelCoding.coupleCircleID
        return try ModelContext(container).fetchCount(FetchDescriptor<DailyCircle>(predicate: #Predicate { $0.id != couple })) > 0
    }
}
