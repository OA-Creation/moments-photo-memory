import Foundation

/// Normalizes audio amplitude samples into a fixed 48-byte `UInt8` peak array
/// (`0...255`) stored on `VoiceMemory.waveformBins` for instant rendering before download.
public enum WaveformBins {
    public static let binCount: Int = 48
    public static let silent: Data = Data(repeating: 0, count: binCount)

    /// Downsamples or spreads `samples` into `binCount` normalized `UInt8` peak bins.
    /// Empty, all-zero, or non-finite inputs safely produce `binCount` zero bytes.
    public static func normalize(samples: [Float], binCount: Int = Self.binCount) -> Data {
        guard binCount > 0 else { return Data() }
        guard !samples.isEmpty else { return Data(repeating: 0, count: binCount) }

        var peaks = [Float](repeating: 0, count: binCount)
        if samples.count >= binCount {
            for bin in 0..<binCount {
                let start = (bin * samples.count) / binCount
                let end = max(start + 1, ((bin + 1) * samples.count) / binCount)
                var bucketPeak: Float = 0
                for index in start..<min(end, samples.count) {
                    let value = sanitizedMagnitude(samples[index])
                    if value > bucketPeak { bucketPeak = value }
                }
                peaks[bin] = bucketPeak
            }
        } else {
            for bin in 0..<binCount {
                let sourceIndex = min(samples.count - 1, (bin * samples.count) / binCount)
                peaks[bin] = sanitizedMagnitude(samples[sourceIndex])
            }
        }

        let globalPeak = peaks.max() ?? 0
        guard globalPeak > 0 else { return Data(repeating: 0, count: binCount) }

        var bytes = [UInt8]()
        bytes.reserveCapacity(binCount)
        for peak in peaks {
            let scaled = (Double(peak) / Double(globalPeak) * 255.0).rounded()
            bytes.append(UInt8(min(255.0, max(0.0, scaled))))
        }
        return Data(bytes)
    }

    /// Converts decibel meter readings (e.g. `-60...0 dBFS`) into normalized peak bins.
    public static func normalize(
        decibels: [Float],
        noiseFloorDB: Float = -60.0,
        binCount: Int = Self.binCount
    ) -> Data {
        guard binCount > 0 else { return Data() }
        guard !decibels.isEmpty else { return Data(repeating: 0, count: binCount) }
        let floor = noiseFloorDB.isFinite && noiseFloorDB < 0 ? noiseFloorDB : -60.0
        let linear = decibels.map { db -> Float in
            guard db.isFinite else { return 0 }
            if db <= floor { return 0 }
            if db >= 0 { return 1 }
            return (db - floor) / (0 - floor)
        }
        return normalize(samples: linear, binCount: binCount)
    }

    /// Resamples stored waveform data to exactly `binCount` bytes (zeros when empty).
    public static func normalizedData(_ raw: Data, binCount: Int = Self.binCount) -> Data {
        guard binCount > 0 else { return Data() }
        if raw.isEmpty { return Data(repeating: 0, count: binCount) }
        if raw.count == binCount { return raw }

        let rawBytes = [UInt8](raw)
        var out = [UInt8](repeating: 0, count: binCount)
        if rawBytes.count > binCount {
            for bin in 0..<binCount {
                let start = (bin * rawBytes.count) / binCount
                let end = max(start + 1, ((bin + 1) * rawBytes.count) / binCount)
                var bucketPeak: UInt8 = 0
                for index in start..<min(end, rawBytes.count) where rawBytes[index] > bucketPeak {
                    bucketPeak = rawBytes[index]
                }
                out[bin] = bucketPeak
            }
        } else {
            for bin in 0..<binCount {
                out[bin] = rawBytes[min(rawBytes.count - 1, (bin * rawBytes.count) / binCount)]
            }
        }
        return Data(out)
    }

    /// Decodes stored waveform bytes into unit amplitudes (`0.0...1.0`) of length `binCount`.
    public static func unitAmplitudes(from data: Data, binCount: Int = Self.binCount) -> [Double] {
        normalizedData(data, binCount: binCount).map { Double($0) / 255.0 }
    }

    private static func sanitizedMagnitude(_ value: Float) -> Float {
        value.isFinite ? abs(value) : 0
    }
}
