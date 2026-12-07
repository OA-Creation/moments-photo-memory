#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// This device's Ed25519 key for the film relay. The app keeps
/// `privateKeyData` in the Keychain and never shows or sends it; the relay
/// gets only `publicKeyData` when the device joins.
public struct FilmDeviceKey: FilmRelaySigner {
    public let deviceID: String
    private let key: Curve25519.Signing.PrivateKey

    public init(deviceID: String, privateKeyData: Data) throws {
        self.deviceID = deviceID
        self.key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData)
    }

    /// A new key, before the device has an id.
    public static func newPrivateKey() -> Data {
        Curve25519.Signing.PrivateKey().rawRepresentation
    }

    /// The 32 raw bytes the relay stores for this device.
    public static func publicKey(of privateKeyData: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData).publicKey.rawRepresentation
    }

    public func signature(for message: Data) throws -> Data {
        try key.signature(for: message)
    }
}
#endif
