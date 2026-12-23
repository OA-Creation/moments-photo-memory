import Foundation
import MomentsCore
import Testing

@Suite struct PhotosDeletionBurstTests {
    @Test func tidyingUpIsNotUnusual() {
        #expect(!PhotosDeletionBurst.isUnusual(removed: 49, library: 60))
        #expect(!PhotosDeletionBurst.isUnusual(removed: 500, library: 20_000))
        #expect(!PhotosDeletionBurst.isUnusual(removed: 0, library: 0))
    }

    @Test func losingALargePartIsUnusual() {
        #expect(PhotosDeletionBurst.isUnusual(removed: 50, library: 250))
        #expect(!PhotosDeletionBurst.isUnusual(removed: 50, library: 251))
        #expect(PhotosDeletionBurst.isUnusual(removed: 4_000, library: 20_000))
    }

    @Test func aLossGoesOnForADay() {
        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(!PhotosDeletionBurst.continues(lastSeen: nil, now: seen))
        #expect(PhotosDeletionBurst.continues(lastSeen: seen, now: seen.addingTimeInterval(23 * 3600)))
        #expect(!PhotosDeletionBurst.continues(lastSeen: seen, now: seen.addingTimeInterval(25 * 3600)))
    }
}
