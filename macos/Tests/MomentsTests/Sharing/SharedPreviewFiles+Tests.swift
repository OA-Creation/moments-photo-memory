import Foundation
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

extension SharedPreviewFiles {
    /// A picture of this person's own. The app itself always says whose it is.
    func write(_ data: Data, mediaID: String) throws -> URL {
        try write(data, mediaID: mediaID, from: .own)
    }
}
