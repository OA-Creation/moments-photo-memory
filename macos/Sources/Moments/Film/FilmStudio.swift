import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import Observation
import Security

/// This Mac's link to a film relay: which relay, this device's id there,
/// and its key. The relay's address comes only from an invite the person
/// imports (it is never in the app), is kept in this Mac's settings, and
/// the device key never leaves the Keychain.
@MainActor
@Observable
final class FilmStudio {
    static let shared = FilmStudio(store: FilmStudio.defaultStore())
    static let selectedModelKey = "moments.film.selectedModel"
    static let partnerAutoConfirmDefaultKey = "moments.film.partnerAutoConfirmDefault"
    private static let pairedViaCloudKitKey = "moments.film.pairedViaCloudKitDeviceID"
    private static let ignoredCloudInviteCodeKey = "moments.film.ignoredCloudInviteCode"

    enum PartnerSharingRole: Equatable, Sendable {
        case none
        case owner
        case partner
    }

    struct Link: Equatable, Sendable {
        var relay: URL
        var deviceID: String
        /// The relay's owner (the Mac that set the relay up), not a device it invited.
        var isOwner: Bool
    }

    private struct PublishedCloudInvite {
        let relay: String
        let refreshAfter: Date
    }

    private(set) var link: Link?
    private(set) var status: FilmRelayStatus?
    /// Every device the relay knows (the owner sees them all).
    private(set) var devices: [FilmRelayDevice] = []
    private(set) var problem: FilmRelayError?
    private(set) var isBusy = false
    private(set) var selectedModelID: String?
    /// True once the owner has synced a fresh partner invite through
    /// `moments-shared` (or a partner Mac is already linked on the relay).
    private(set) var partnerInviteSyncedViaCloudKit = false
    /// True when this partner Mac auto-paired via a CloudKit shared-zone invite.
    private(set) var pairedViaCloudKit = false

    private let store: FilmLinkStore
    private let cloudMediaStore: OnDemandCloudMediaStore
    private let partnerSharingRole: @MainActor () -> PartnerSharingRole
    var sharingRole: PartnerSharingRole { partnerSharingRole() }
    private let defaults: UserDefaults
    private let clock = FilmRelayClock()
    private var isSyncingPartnerPairing = false
    private var lastPublishedCloudInvite: PublishedCloudInvite?
    private var lastJoinedCloudInviteCode: String?
    /// Notified when `join` connects or `disconnect` clears the relay link so
    /// directors start or stop polling cleanly.
    var onConnectionChanged: (@MainActor (Link?) -> Void)?

    init(
        store: FilmLinkStore,
        cloudMediaStore: OnDemandCloudMediaStore = .shared,
        partnerSharingRole: @escaping @MainActor () -> PartnerSharingRole = FilmStudio.defaultPartnerSharingRole,
        defaults: UserDefaults = .standard
    ) {
        self.store = store
        self.cloudMediaStore = cloudMediaStore
        self.partnerSharingRole = partnerSharingRole
        self.defaults = defaults
        let loadedLink = store.loadLink()
        self.link = loadedLink
        self.selectedModelID = store.loadSelectedModel()
        if let loadedLink, !loadedLink.isOwner {
            self.pairedViaCloudKit = defaults.string(forKey: Self.pairedViaCloudKitKey) == loadedLink.deviceID
        }
    }

    static func defaultPartnerSharingRole() -> PartnerSharingRole {
        guard let sharing = SharingController.current else { return .none }
        switch sharing.phase {
        case .shared(isOwner: true): return .owner
        case .shared(isOwner: false): return .partner
        default: return .none
        }
    }

    /// Partner Macs currently linked to the owner's relay.
    var partnerDevices: [FilmRelayDevice] {
        devices.filter { $0.id != link?.deviceID && !$0.isOwner }
    }

    /// True when Chapter Films is actively shared with the partner via iCloud
    /// (either owner with an active iCloud share + synced invite/connected
    /// partner, or partner paired through iCloud).
    var isSharedWithPartnerViaCloudKit: Bool {
        guard let link else { return false }
        if link.isOwner {
            return partnerSharingRole() == .owner && (!partnerDevices.isEmpty || partnerInviteSyncedViaCloudKit)
        }
        return pairedViaCloudKit || partnerSharingRole() == .partner
    }

    /// Owner's remembered `autoConfirm` preference for partner invites
    /// (respected by automatic CloudKit partner pairing).
    var defaultPartnerAutoConfirm: Bool {
        get { defaults.bool(forKey: Self.partnerAutoConfirmDefaultKey) }
        set { defaults.set(newValue, forKey: Self.partnerAutoConfirmDefaultKey) }
    }

    var availableModels: [FilmRelayStatus.Model] {
        status?.models ?? []
    }

    var hasMultipleModels: Bool {
        availableModels.count > 1
    }

    /// The director model used when a run does not pick a one-shot override:
    /// the saved preference if the relay still advertises it, otherwise the
    /// relay's default or first available model.
    var effectiveModelID: String? {
        guard let status else { return selectedModelID }
        let validIDs = Set(status.models.map(\.id))
        if let selected = selectedModelID, !selected.isEmpty, validIDs.contains(selected) {
            return selected
        }
        if let relayDefault = status.defaultModel, !relayDefault.isEmpty,
           validIDs.isEmpty || validIDs.contains(relayDefault) {
            return relayDefault
        }
        return status.models.first?.id
    }

    var effectiveModelLabel: String? {
        modelLabel(for: effectiveModelID)
    }

    func selectModel(_ id: String?) {
        let normalized: String? = id.flatMap { $0.isEmpty ? nil : $0 }
        selectedModelID = normalized
        store.saveSelectedModel(normalized)
    }

    func modelLabel(for id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        return status?.models.first(where: { $0.id == id })?.label ?? id
    }

    /// A client signed with this device's key; nil before joining or when the key can't be read.
    func client() -> FilmRelayClient? {
        guard let link, let key = store.privateKey(), let signer = try? FilmDeviceKey(deviceID: link.deviceID, privateKeyData: key) else { return nil }
        return FilmRelayClient(base: link.relay, signer: signer, clock: clock, transport: store.transport)
    }

    /// Makes this Mac's key, joins the relay with the invite's one-time code
    /// and keeps the link. A failed join leaves the old link as it was.
    func join(_ invite: FilmInvite) async throws {
        isBusy = true
        defer { isBusy = false }
        let key = FilmDeviceKey.newPrivateKey()
        let joined = try await FilmRelayClient(base: invite.relay, signer: nil, transport: store.transport)
            .join(code: invite.code, deviceName: store.deviceName, publicKey: try FilmDeviceKey.publicKey(of: key))
        guard store.setPrivateKey(key) else { throw FilmRelayError.notJoined }
        let link = Link(relay: invite.relay, deviceID: joined.deviceID, isOwner: joined.isOwner)
        store.saveLink(link)
        self.link = link
        status = nil
        devices = []
        problem = nil
        onConnectionChanged?(link)
        await refresh()
    }

    /// Parses pasted invite text and joins the relay, returning a user-facing
    /// error line on failure or `nil` on success.
    func join(inviteText: String) async -> String? {
        switch FilmInvite.parse(text: inviteText) {
        case .failure(let problem):
            return Self.message(for: problem)
        case .success(let invite):
            return await joinReturningProblem(invite)
        }
    }

    /// Reads an invite JSON file and joins the relay, returning a user-facing
    /// error line on failure or `nil` on success.
    func join(inviteFile url: URL) async -> String? {
        let reading = url.startAccessingSecurityScopedResource()
        defer { if reading { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return Self.message(for: FilmInvite.Problem.notAnInvite)
        }
        switch FilmInvite.parse(data) {
        case .failure(let problem):
            return Self.message(for: problem)
        case .success(let invite):
            return await joinReturningProblem(invite)
        }
    }

    private func joinReturningProblem(_ invite: FilmInvite) async -> String? {
        do {
            try await join(invite)
            return nil
        } catch let error as FilmRelayError {
            return Self.message(for: error)
        } catch {
            return Self.message(for: FilmRelayError.badAnswer)
        }
    }

    /// Reads the relay's state for this device: what is left today, and
    /// (for the owner) which devices it knows.
    func refresh() async {
        guard link != nil else { return }
        guard let client = client() else {
            problem = .notJoined
            return
        }
        do {
            let status = try await client.status()
            self.status = status
            noticePause(status.pause)
            if status.isOwner != link?.isOwner, var link {
                link.isOwner = status.isOwner
                store.saveLink(link)
                self.link = link
            }
            devices = status.isOwner ? try await client.devices() : []
            problem = nil
            if status.isOwner, partnerDevices.isEmpty {
                await syncPartnerPairingIfNeeded()
            }
        } catch let error as FilmRelayError {
            problem = error
        } catch {
            problem = .badAnswer
        }
    }

    /// The relay pauses itself when it is woken too often or runs keep
    /// failing, and holds new jobs. Only the owner hears about it, once per
    /// pause, as a notification; the partner's Mac never shows it.
    private func noticePause(_ pause: FilmRelayStatus.Pause?) {
        let defaults = UserDefaults.standard
        guard let pause, link?.isOwner == true else {
            defaults.removeObject(forKey: Self.pauseNoticeKey)
            return
        }
        let mark = "\(pause.reason)@\(Int64((pause.since?.timeIntervalSince1970 ?? 0) * 1000))"
        guard defaults.string(forKey: Self.pauseNoticeKey) != mark else { return }
        defaults.set(mark, forKey: Self.pauseNoticeKey)
        FilmNotifier.post(title: String(localized: "Chapter films are paused"), body: Self.pauseLine(pause))
    }

    private static let pauseNoticeKey = "film.pauseNoticed"

    /// Why the relay paused, in a line.
    static func pauseLine(_ pause: FilmRelayStatus.Pause) -> String {
        switch pause.reason {
        case "too-many-wakes": return String(localized: "Paused: woken too many times in a short while")
        case "repeated-failures": return String(localized: "Paused: several runs in a row didn't finish")
        default: return String(localized: "Paused on the server")
        }
    }

    /// The owner lets held films start again.
    func resume() async {
        guard let client = client() else { return }
        do {
            try await client.resume()
            problem = nil
        } catch let error as FilmRelayError {
            problem = error
        } catch {
            problem = .badAnswer
        }
        await refresh()
    }

    /// Turns "start her films without asking me" on or off for a partner's Mac.
    func setAutoConfirm(_ device: FilmRelayDevice, _ on: Bool) async {
        guard let client = client() else { return }
        do {
            try await client.setAutoConfirm(device: device.id, on)
            if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index].autoConfirm = on }
            defaultPartnerAutoConfirm = on
        } catch let error as FilmRelayError {
            problem = error
        } catch {
            problem = .badAnswer
        }
    }

    /// Synchronizes partner pairing over the existing `moments-shared` CloudKit
    /// zone with zero schema changes:
    /// - Owner Mac (connected, active partner share, no partner device yet):
    ///   mints a fresh 24-hour single-use partner invite respecting
    ///   `autoConfirm` and uploads it into `moments-shared`.
    /// - Partner Mac (unconnected, active partner share): fetches (or accepts
    ///   `prefetchedInviteData`) and joins automatically in the background.
    /// Returns `true` when an invite was uploaded (owner) or joined (partner).
    @discardableResult
    func syncPartnerPairingIfNeeded(
        autoConfirm: Bool? = nil,
        prefetchedInviteData: Data? = nil,
        now: Date = .now
    ) async -> Bool {
        guard !isSyncingPartnerPairing else { return false }
        isSyncingPartnerPairing = true
        defer { isSyncingPartnerPairing = false }

        if let link, link.isOwner {
            guard partnerSharingRole() == .owner else { return false }
            guard await cloudMediaStore.isSharedBackendConfigured else { return false }
            if !partnerDevices.isEmpty {
                partnerInviteSyncedViaCloudKit = true
                return false
            }
            let relayKey = link.relay.absoluteString
            if let published = lastPublishedCloudInvite,
               published.relay == relayKey,
               now < published.refreshAfter {
                partnerInviteSyncedViaCloudKit = true
                return false
            }
            guard let client = client() else { return false }
            do {
                let effectiveAutoConfirm = autoConfirm ?? defaultPartnerAutoConfirm
                let invite = try await client.makeInvite(autoConfirm: effectiveAutoConfirm)
                try await cloudMediaStore.uploadPartnerFilmInvite(invite.fileData())
                let expiry = invite.expires ?? now.addingTimeInterval(24 * 3_600)
                let refreshAfter = expiry.addingTimeInterval(-4 * 3_600)
                lastPublishedCloudInvite = PublishedCloudInvite(
                    relay: relayKey,
                    refreshAfter: now < refreshAfter ? refreshAfter : expiry
                )
                partnerInviteSyncedViaCloudKit = true
                return true
            } catch {
                MomentsLog.error(.trips, "film.partner-cloud-invite-upload", error: error)
                return false
            }
        }

        if link == nil, !isBusy {
            guard partnerSharingRole() == .partner else { return false }
            let rawData: Data?
            if let prefetchedInviteData, !prefetchedInviteData.isEmpty {
                rawData = prefetchedInviteData
            } else {
                rawData = await cloudMediaStore.fetchPartnerFilmInvite()
            }
            guard let rawData,
                  case .success(let invite) = FilmInvite.parse(rawData, now: now) else {
                return false
            }
            if defaults.string(forKey: Self.ignoredCloudInviteCodeKey) == invite.code {
                return false
            }
            do {
                try await join(invite)
                if let joinedDeviceID = link?.deviceID {
                    defaults.set(joinedDeviceID, forKey: Self.pairedViaCloudKitKey)
                }
                pairedViaCloudKit = true
                lastJoinedCloudInviteCode = invite.code
                return true
            } catch FilmRelayError.refused(_, "bad-invite") {
                defaults.set(invite.code, forKey: Self.ignoredCloudInviteCodeKey)
                return false
            } catch {
                MomentsLog.error(.trips, "film.partner-cloud-invite-join", error: error)
                return false
            }
        }

        return false
    }

    /// A one-time invite for the partner's Mac, written as a file to send
    /// by AirDrop. Valid for 24 hours. With `autoConfirm`, films that Mac
    /// asks for start without the owner's yes.
    func makeInviteFile(autoConfirm: Bool = false) async throws -> URL {
        guard let client = client() else { throw FilmRelayError.notJoined }
        Self.cleanUpStaleInviteFiles()
        let invite = try await client.makeInvite(autoConfirm: autoConfirm)
        let folder = FileManager.default.temporaryDirectory.appending(path: "Moments Film Invite \(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: String(localized: "Moments Film Invite") + ".json")
        try invite.fileData().write(to: file, options: [.atomic])
        return file
    }

    static func cleanUpStaleInviteFiles(olderThan age: TimeInterval = 3_600, now: Date = .now) {
        let root = FileManager.default.temporaryDirectory
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("Moments Film Invite ") {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) >= age {
                try? manager.removeItem(at: entry)
            }
        }
    }

    func remove(_ device: FilmRelayDevice) async {
        guard let client = client() else { return }
        do {
            try await client.removeDevice(device.id)
            devices.removeAll { $0.id == device.id }
        } catch let error as FilmRelayError {
            problem = error
        } catch {
            problem = .badAnswer
        }
    }

    /// Forgets the relay on this Mac and deletes its key. The relay keeps
    /// the device until its owner removes it; it can never sign again.
    func disconnect() {
        if let code = lastJoinedCloudInviteCode {
            defaults.set(code, forKey: Self.ignoredCloudInviteCodeKey)
            lastJoinedCloudInviteCode = nil
        }
        defaults.removeObject(forKey: Self.pairedViaCloudKitKey)
        store.removeLink()
        store.setPrivateKey(nil)
        store.saveSelectedModel(nil)
        link = nil
        status = nil
        devices = []
        problem = nil
        selectedModelID = nil
        partnerInviteSyncedViaCloudKit = false
        pairedViaCloudKit = false
        lastPublishedCloudInvite = nil
        onConnectionChanged?(nil)
    }

    /// What a problem means for the person, in a line.
    static func message(for problem: FilmRelayError) -> String {
        switch problem {
        case .offline:
            return String(localized: "Can't reach the relay. Check the connection and try again.")
        case .notJoined:
            return String(localized: "This Mac's key can't be read from the keychain. Import an invite again to reconnect.")
        case .badAnswer:
            return String(localized: "The relay answered in a way Moments doesn't understand.")
        case .refused(_, let code):
            switch code {
            case "bad-invite":
                return String(localized: "This invite was already used or has expired. Ask for a new one.")
            case "unknown-device":
                return String(localized: "The relay no longer knows this Mac. Import a new invite to reconnect.")
            case "paused-by-admin":
                return String(localized: "Paused on the server")
            case "too-many-tries":
                return String(localized: "Too many tries with invites. Wait an hour and try again.")
            case "clock":
                return String(localized: "This Mac's clock is off. Set the time automatically and try again.")
            default:
                return String(format: String(localized: "The relay couldn't do it (%@)."), code)
            }
        }
    }

    static func message(for problem: FilmInvite.Problem) -> String {
        switch problem {
        case .notAnInvite: return String(localized: "This isn't a Moments film invite.")
        case .badAddress: return String(localized: "The relay address in this invite isn't a secure web address, so Moments didn't use it.")
        case .expired: return String(localized: "This invite was already used or has expired. Ask for a new one.")
        }
    }

    // MARK: Where the link lives

    private static func defaultStore() -> FilmLinkStore {
        #if DEBUG
        if TestDataIsolationGuard.isTestProcess {
            return FilmStandInStore.forUITests()
        }
        #endif
        return FilmKeychainStore()
    }
}

/// Where a link and its key are kept, and how requests are sent.
protocol FilmLinkStore: Sendable {
    var deviceName: String { get }
    var transport: FilmRelayClient.Transport { get }
    func loadLink() -> FilmStudio.Link?
    func saveLink(_ link: FilmStudio.Link)
    func removeLink()
    func loadSelectedModel() -> String?
    func saveSelectedModel(_ id: String?)
    func privateKey() -> Data?
    @discardableResult func setPrivateKey(_ key: Data?) -> Bool
}

/// The real one: the link in this Mac's settings, the key in the Keychain
/// (this device only, never synced).
struct FilmKeychainStore: FilmLinkStore {
    private static let relayKey = "film.relay"
    private static let deviceKey = "film.deviceID"
    private static let ownerKey = "film.isOwner"
    private static let service = "Moments Film"
    private static let account = "device-key"

    var deviceName: String { Host.current().localizedName ?? "Mac" }
    var transport: FilmRelayClient.Transport { FilmRelayClient.urlSession }

    private var defaults: UserDefaults {
        TestDataIsolationGuard.assertSafeUserDefaults(.standard, purpose: "FilmKeychainStore")
        return .standard
    }

    func loadLink() -> FilmStudio.Link? {
        guard let relay = FilmInvite.relayAddress(defaults.string(forKey: Self.relayKey)),
              let device = defaults.string(forKey: Self.deviceKey), !device.isEmpty else { return nil }
        return FilmStudio.Link(relay: relay, deviceID: device, isOwner: defaults.bool(forKey: Self.ownerKey))
    }

    func saveLink(_ link: FilmStudio.Link) {
        defaults.set(link.relay.absoluteString, forKey: Self.relayKey)
        defaults.set(link.deviceID, forKey: Self.deviceKey)
        defaults.set(link.isOwner, forKey: Self.ownerKey)
    }

    func removeLink() {
        for key in [Self.relayKey, Self.deviceKey, Self.ownerKey] { defaults.removeObject(forKey: key) }
    }

    func loadSelectedModel() -> String? {
        guard let model = defaults.string(forKey: FilmStudio.selectedModelKey), !model.isEmpty else { return nil }
        return model
    }

    func saveSelectedModel(_ id: String?) {
        if let id, !id.isEmpty {
            defaults.set(id, forKey: FilmStudio.selectedModelKey)
        } else {
            defaults.removeObject(forKey: FilmStudio.selectedModelKey)
        }
    }

    private var query: [String: Any] {
        TestDataIsolationGuard.assertSafeKeychainService(Self.service, purpose: "FilmKeychainStore")
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: Self.account]
    }

    func privateKey() -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data, data.count == 32 else { return nil }
        return data
    }

    @discardableResult
    func setPrivateKey(_ key: Data?) -> Bool {
        SecItemDelete(query as CFDictionary)
        guard let key else { return true }
        var item = query
        item[kSecValueData as String] = key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

#if DEBUG
/// UI tests: an in-memory relay and an in-memory link, never the real
/// settings, Keychain or network. `-MomentsUITestFilm owner` or `partner`
/// starts already joined.
final class FilmStandInStore: FilmLinkStore, @unchecked Sendable {
    let relay: FilmRelayStandIn
    private let lock = NSLock()
    private var link: FilmStudio.Link?
    private var key: Data?
    private var selectedModel: String?

    init(relay: FilmRelayStandIn) { self.relay = relay }

    static func forUITests() -> FilmStandInStore {
        let relay = FilmRelayStandIn()
        let poster = FilmStandInSamples.poster()
        relay.outputs = [
            .character: ["character.json": Data("{}".utf8), "poster.jpg": poster],
            .script: ["script.json": Data(FilmStandInSamples.script.utf8)],
            .draw: ["film.mp4": Data(), "poster.jpg": poster, "source.zip": Data()],
            .revise: ["film.mp4": Data(), "poster.jpg": poster, "source.zip": Data()],
            .sample: ["sample.mp4": Data(), "poster.jpg": poster, "style.js": Data("addStyle({ id: 'custom', custom: true })".utf8),
                      "style.json": Data(FilmStandInSamples.style.utf8)],
        ]
        let store = FilmStandInStore(relay: relay)
        let arguments = ProcessInfo.processInfo.arguments
        relay.failNextRun = arguments.contains("-MomentsUITestFilmFail")
        relay.pauseReason = arguments.contains("-MomentsUITestFilmPaused") ? "too-many-wakes" : nil
        guard let index = arguments.firstIndex(of: "-MomentsUITestFilm"), index + 1 < arguments.count else { return store }
        let owner = arguments[index + 1] == "owner"
        let other = relay.addDevice(name: owner ? "小鹿的 MacBook Air" : "我的 MacBook Pro", owner: !owner)
        // -MomentsUITestFilmAsk <chapter id>: the partner asked for this chapter's film.
        if owner, let ask = arguments.firstIndex(of: "-MomentsUITestFilmAsk"), ask + 1 < arguments.count {
            relay.addUploadedJob(kind: .script, by: other, chapter: arguments[ask + 1], title: "雨城三日", style: "water")
        }
        let me = relay.addDevice(name: owner ? "我的 MacBook Pro" : "小鹿的 MacBook Air", owner: owner)
        store.link = FilmStudio.Link(relay: URL(string: "https://film.example.org")!, deviceID: me.id, isOwner: owner)
        store.key = FilmDeviceKey.newPrivateKey()
        return store
    }

    var deviceName: String { "Mac" }
    var transport: FilmRelayClient.Transport { relay.transport }
    func loadLink() -> FilmStudio.Link? { lock.withLock { link } }
    func saveLink(_ link: FilmStudio.Link) { lock.withLock { self.link = link } }
    func removeLink() { lock.withLock { link = nil } }
    func loadSelectedModel() -> String? { lock.withLock { selectedModel } }
    func saveSelectedModel(_ id: String?) { lock.withLock { selectedModel = id } }
    func privateKey() -> Data? { lock.withLock { key } }
    @discardableResult func setPrivateKey(_ key: Data?) -> Bool { lock.withLock { self.key = key }; return true }
}

/// What the stand-in relay hands back in UI tests: a short fictional script
/// and a plain card (no photo, nobody real).
enum FilmStandInSamples {
    /// A fictional self-described style, as a sample run hands it back.
    static let style = #"{"format": "moments-film-style/1", "name": "作业本彩铅", "asked": "像小朋友用彩色铅笔画在作业本上", "understood": ["纸：白色作业本，淡蓝格子", "线：灰色铅笔线，每张都有点抖", "上色：斜着排线，涂出边一点", "动：每秒 12 张"]}"#

    static let script = #"""
    {"format": "moments-film-script/1", "title": "Sample", "style": "flat", "bpm": 120, "seconds": 6,
     "people": {"A": "我", "B": "恋人"},
     "days": [{"day": 1, "date": "2026-04-03", "card": "Arrived"}],
     "shots": [
      {"id": "s01", "part": "opening", "day": null, "seconds": 1.5, "draw": "Rain over the harbour", "subtitles": [], "sticker": null, "photos": ["p001"]},
      {"id": "s02", "part": "day", "day": 1, "seconds": 2, "draw": "Two people under one umbrella",
       "subtitles": [{"by": "A", "quote": "m1", "text": "Five minutes, I said"}], "sticker": {"place": "Pier", "time": "11:20"}, "photos": ["p001", "p002"]},
      {"id": "s03", "part": "day", "day": 1, "seconds": 1.5, "draw": "A bowl of noodles steaming up the lens",
       "subtitles": [{"by": "B", "quote": "m1c1", "text": "Worth it"}], "sticker": null, "photos": ["p002"]},
      {"id": "s04", "part": "ending", "day": null, "seconds": 1, "draw": "The umbrella closes", "subtitles": [], "sticker": null, "photos": []}
     ]}
    """#

    /// A warm card with two circles, as a JPEG.
    static func poster() -> Data {
        let width = 480, height = 270
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(srgbRed: 0.91, green: 0.85, blue: 0.78, alpha: 1)) // design-allow: color-literal a test image, not the interface
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.69, green: 0.29, blue: 0.18, alpha: 1)) // design-allow: color-literal a test image, not the interface
        context.fillEllipse(in: CGRect(x: 140, y: 80, width: 90, height: 90))
        context.setFillColor(CGColor(srgbRed: 0.54, green: 0.35, blue: 0.55, alpha: 1)) // design-allow: color-literal a test image, not the interface
        context.fillEllipse(in: CGRect(x: 250, y: 80, width: 90, height: 90))
        guard let image = context.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
#endif
