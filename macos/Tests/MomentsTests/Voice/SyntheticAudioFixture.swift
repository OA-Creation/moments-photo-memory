import AVFoundation
import Foundation
import MomentsCore
import XCTest

/// Generates real, short AAC-LC 24 kHz mono `.m4a` test fixtures inside a
/// verified temporary directory. Never commits binary audio and never touches
/// real user directories, microphones, or speakers.
enum SyntheticAudioFixture {
    /// Creates an isolated temporary directory and aborts the test immediately if
    /// it does not live under the system temporary folder.
    static func makeVerifiedTempDirectory(name: String, file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let dir = tempRoot.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        let resolved = dir.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(tempRoot.path + "/") || resolved.path.hasPrefix("/tmp/") || resolved.path.hasPrefix("/private/tmp/") else {
            XCTFail("Refusing to run test outside temp directory: \(resolved.path)", file: file, line: line)
            throw NSError(domain: "SyntheticAudioFixture", code: 1)
        }
        TestDataIsolationGuard.assertSafeFileURL(resolved, purpose: "SyntheticAudioFixture")
        try FileManager.default.createDirectory(at: resolved, withIntermediateDirectories: true)
        return resolved
    }

    /// Writes a valid AAC-LC `.m4a` file containing a quiet 440 Hz sine wave.
    @discardableResult
    static func writeM4A(
        to url: URL,
        durationSeconds: Double = 0.6,
        frequencyHz: Double = 440.0
    ) throws -> Data {
        TestDataIsolationGuard.assertSafeFileURL(url, purpose: "SyntheticAudioFixture.writeM4A")
        let sampleRate = VoiceMemoryRules.sampleRateHz
        let frameCount = AVAudioFrameCount(max(1, Int((sampleRate * max(0.05, durationSeconds)).rounded())))
        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            throw NSError(domain: "SyntheticAudioFixture", code: 2)
        }
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            let omega = 2.0 * Double.pi * frequencyHz / sampleRate
            for index in 0..<Int(frameCount) {
                channel[index] = Float(sin(omega * Double(index)) * 0.25)
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: VoiceMemoryRules.targetBitRateBps,
        ]
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        do {
            let audioFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try audioFile.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }
}
