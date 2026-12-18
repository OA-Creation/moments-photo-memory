import Foundation

/// Pure-logic rules, caps, AAC-LC targets, and payload validation for V14 voice memories.
public enum VoiceMemoryRules {
    /// Minimum valid recording duration (s); shorter taps are discarded as accidental.
    public static let minimumDurationSeconds: Double = 0.5
    /// Hard maximum duration for one voice memory (3:00).
    public static let maximumDurationSeconds: Double = 180.0
    /// Final countdown warning window before hitting ``maximumDurationSeconds``.
    public static let warningThresholdSeconds: Double = 15.0
    /// Hard byte cap accepted for upload or local cache storage (2 MiB).
    public static let maximumByteCount: Int = 2 * 1_024 * 1_024
    /// Maximum voice memories one author may attach to a single photo.
    public static let maxPerPhotoPerAuthor: Int = 3

    public static let defaultCodecRaw: String = "aac_m4a"
    public static let fileExtension: String = "m4a"
    public static let supportedCodecs: Set<String> = [defaultCodecRaw]
    public static let sampleRateHz: Double = 24_000
    public static let channelCount: Int = 1
    public static let targetBitRateBps: Int = 32_000

    public enum RecordingOutcome: Equatable, Sendable {
        case tooShort
        case valid(durationSeconds: Double, hitMaximumCap: Bool)
    }

    public enum PayloadValidationError: Error, Equatable, Sendable {
        case emptyPayload
        case exceedsByteLimit(actual: Int, limit: Int)
        case durationTooShort(actual: Double, minimum: Double)
        case durationExceedsLimit(actual: Double, maximum: Double)
        case unsupportedCodec(String)
        case invalidSHA256
    }

    /// Evaluates a recording's duration against the 0.5 s minimum trim and 180 s cap.
    public static func evaluateRecording(durationSeconds: Double) -> RecordingOutcome {
        guard durationSeconds.isFinite, durationSeconds >= minimumDurationSeconds else {
            return .tooShort
        }
        if durationSeconds >= maximumDurationSeconds {
            return .valid(durationSeconds: maximumDurationSeconds, hitMaximumCap: true)
        }
        return .valid(durationSeconds: durationSeconds, hitMaximumCap: false)
    }

    /// Returns `nil` when valid, or the first violated hard limit.
    public static func validatePayload(
        durationSeconds: Double,
        byteCount: Int,
        codecRaw: String = defaultCodecRaw,
        audioSHA256: String? = nil
    ) -> PayloadValidationError? {
        guard durationSeconds.isFinite, durationSeconds >= minimumDurationSeconds else {
            return .durationTooShort(actual: durationSeconds, minimum: minimumDurationSeconds)
        }
        if durationSeconds > maximumDurationSeconds {
            return .durationExceedsLimit(actual: durationSeconds, maximum: maximumDurationSeconds)
        }
        if byteCount <= 0 { return .emptyPayload }
        if byteCount > maximumByteCount {
            return .exceedsByteLimit(actual: byteCount, limit: maximumByteCount)
        }
        if !supportedCodecs.contains(codecRaw) { return .unsupportedCodec(codecRaw) }
        if let audioSHA256, !isValidSHA256Hex(audioSHA256) { return .invalidSHA256 }
        return nil
    }

    public static func isValidByteCount(_ byteCount: Int) -> Bool {
        byteCount > 0 && byteCount <= maximumByteCount
    }

    public static func remainingSlots(existingCountForAuthor: Int) -> Int {
        max(0, maxPerPhotoPerAuthor - max(0, existingCountForAuthor))
    }

    public static func canRecordMore(existingCountForAuthor: Int) -> Bool {
        remainingSlots(existingCountForAuthor: existingCountForAuthor) > 0
    }

    public static func remainingSeconds(elapsed: Double) -> Double {
        guard elapsed.isFinite else { return maximumDurationSeconds }
        return min(maximumDurationSeconds, max(0.0, maximumDurationSeconds - max(0.0, elapsed)))
    }

    public static func isInWarningWindow(elapsed: Double) -> Bool {
        guard elapsed.isFinite, elapsed >= 0 else { return false }
        return elapsed >= maximumDurationSeconds - warningThresholdSeconds
    }

    public static func formatDuration(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(Double(Int32.max), max(0.0, seconds)) : 0.0
        let total = Int(clamped.rounded())
        let minutes = total / 60
        let remainder = total % 60
        return "\(minutes):\(remainder < 10 ? "0" : "")\(remainder)"
    }

    public static func sha256Hex(of data: Data) -> String {
        hexString(FilmHash.sha256(data))
    }

    public static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    internal static func hexString(_ bytes: Data) -> String {
        var chars = [UInt8]()
        chars.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}
