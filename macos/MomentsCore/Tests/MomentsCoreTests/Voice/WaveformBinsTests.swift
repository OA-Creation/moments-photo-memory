import Foundation
import XCTest
@testable import MomentsCore

final class WaveformBinsTests: XCTestCase {
    func testEmptyAndSilentInputsReturn48ZeroBytes() {
        let empty = WaveformBins.normalize(samples: [])
        XCTAssertEqual(empty.count, 48)
        XCTAssertEqual(empty, WaveformBins.silent)

        let zeros = WaveformBins.normalize(samples: [Float](repeating: 0, count: 120))
        XCTAssertEqual(zeros.count, 48)
        XCTAssertEqual(zeros, WaveformBins.silent)

        let nonFinite = WaveformBins.normalize(samples: [.nan, .infinity, -.infinity, 0])
        XCTAssertEqual(nonFinite.count, 48)
        XCTAssertEqual(nonFinite, WaveformBins.silent)

        XCTAssertEqual(WaveformBins.normalize(decibels: []), WaveformBins.silent)
        XCTAssertEqual(WaveformBins.normalize(samples: [1.0], binCount: 0), Data())
    }

    func testDownsamplingPreservesBucketPeaksAndNormalizesPeakTo255() {
        // 48 buckets * 4 samples each = 192 samples.
        var samples = [Float](repeating: 0, count: 192)
        // Bucket 0 has a negative peak of -0.5 (half of global max -> ~128).
        samples[2] = -0.5
        // Bucket 23 has the global peak of 1.0 (-> 255), plus a NaN that must be ignored.
        samples[23 * 4 + 1] = .nan
        samples[23 * 4 + 2] = 1.0
        // Bucket 47 has a quarter peak of 0.25 (-> ~64).
        samples[47 * 4 + 3] = 0.25

        let bins = WaveformBins.normalize(samples: samples)
        XCTAssertEqual(bins.count, 48)
        XCTAssertEqual(bins[0], 128)
        XCTAssertEqual(bins[23], 255)
        XCTAssertEqual(bins[47], 64)
        XCTAssertEqual(bins[10], 0)
    }

    func testShortInputSpreadsCleanlyAcrossAll48Bins() {
        let bins = WaveformBins.normalize(samples: [0.25, 0.5, 1.0, 0.5])
        XCTAssertEqual(bins.count, 48)
        XCTAssertEqual(bins[0], 64)
        XCTAssertEqual(bins[12], 128)
        XCTAssertEqual(bins[24], 255)
        XCTAssertEqual(bins[47], 128)

        let single = WaveformBins.normalize(samples: [0.42])
        XCTAssertEqual(single.count, 48)
        XCTAssertTrue(single.allSatisfy { $0 == 255 })
    }

    func testDecibelNormalizationRespectsNoiseFloorAndPeak() {
        // -60 dB -> 0, -30 dB -> 0.5 (~128), 0 dB -> 1.0 (255), -90 dB -> 0.
        let bins = WaveformBins.normalize(decibels: [-90, -60, -30, 0], noiseFloorDB: -60)
        XCTAssertEqual(bins.count, 48)
        XCTAssertEqual(bins[0], 0)
        XCTAssertEqual(bins[12], 0)
        XCTAssertEqual(bins[24], 128)
        XCTAssertEqual(bins[36], 255)
    }

    func testNormalizedDataAndUnitAmplitudesHandleEmptyAndMismatchedLengths() {
        let emptyAmps = WaveformBins.unitAmplitudes(from: Data())
        XCTAssertEqual(emptyAmps.count, 48)
        XCTAssertTrue(emptyAmps.allSatisfy { $0 == 0.0 })

        let exact = Data((0..<48).map { UInt8($0 * 5) })
        XCTAssertEqual(WaveformBins.normalizedData(exact), exact)

        let short = Data([0, 255])
        let expanded = WaveformBins.unitAmplitudes(from: short)
        XCTAssertEqual(expanded.count, 48)
        XCTAssertEqual(expanded.first, 0.0)
        XCTAssertEqual(expanded.last, 1.0)

        let long = Data([UInt8](repeating: 10, count: 96) + [255])
        let shrunk = WaveformBins.normalizedData(long)
        XCTAssertEqual(shrunk.count, 48)
        XCTAssertEqual(shrunk.last, 255)
    }
}
