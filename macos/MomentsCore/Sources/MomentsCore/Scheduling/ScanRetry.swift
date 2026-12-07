/// A background scan of one photo (faces, bursts, screen images) can fail:
/// Vision or the model returns an error, which is not the same as finding
/// nothing. A failed photo is not recorded as scanned, so a later pass tries
/// it again; its last try (`maximumTries`) records it as scanned with what
/// that try found, so a photo that can never be read does not keep every
/// pass busy.
public enum ScanRetry {
    /// Tries a photo gets, the first one included.
    public static let maximumTries = 3

    /// After a failed try that followed `earlierFailures` failed tries: the
    /// failed tries to keep, or nil when that was the photo's last try and
    /// it is to be recorded as scanned.
    public static func failuresToKeep(after earlierFailures: Int) -> Int? {
        let failures = max(earlierFailures, 0) + 1
        return failures < maximumTries ? failures : nil
    }
}
