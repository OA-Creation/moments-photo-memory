// high-risk: chapter films: what this Mac keeps of each chapter's film (the request, its scripts, the films made so far) and the approved characters
import Foundation

/// What a Mac remembers about one chapter's film between launches: the job
/// it follows on the relay, the style and wish it was started with, and the
/// films already collected (newest first, at most `FilmFolder.keptVersions`).
public struct FilmChapterRecord: Codable, Equatable, Sendable {
    public struct Version: Codable, Equatable, Sendable, Identifiable {
        /// The relay job that drew it.
        public var id: String
        public var style: String
        public var madeAt: Date
        public var seconds: Double?
        /// "Version 3": counts every film this chapter has had, also the
        /// ones no longer kept. Given when it is kept.
        public var number: Int?
        /// The model ID used to draw this version (e.g. `opus`, `gemini-4-neon`).
        public var model: String?
        /// Display name of the model at the time it was drawn (e.g. `Opus 5.5`, `Gemini 4 Neon`).
        public var modelLabel: String?

        public init(id: String, style: String, madeAt: Date, seconds: Double? = nil, number: Int? = nil,
                    model: String? = nil, modelLabel: String? = nil) {
            self.id = id
            self.style = style
            self.madeAt = madeAt
            self.seconds = seconds
            self.number = number
            self.model = model
            self.modelLabel = modelLabel
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: try values.decode(String.self, forKey: .id),
                style: try values.decode(String.self, forKey: .style),
                madeAt: try values.decode(Date.self, forKey: .madeAt),
                seconds: try values.decodeIfPresent(Double.self, forKey: .seconds),
                number: try values.decodeIfPresent(Int.self, forKey: .number),
                model: try values.decodeIfPresent(String.self, forKey: .model),
                modelLabel: try values.decodeIfPresent(String.self, forKey: .modelLabel)
            )
        }
    }

    public var chapterID: String
    public var title: String
    public var style: String
    /// "Something to put in", as typed when it was started.
    public var note: String?
    /// The job this Mac follows now; nil when nothing is running.
    public var jobID: String?
    public var jobKind: FilmJob.Kind?
    /// Started by the partner's Mac (the owner's Mac learns of it from the relay).
    public var byPartner: Bool
    /// A script came back (`script.json` beside the record) and waits to be read.
    public var scriptReady: Bool
    /// A self-described style's sample came back (beside the record, in
    /// `sample/`) and waits to be looked at.
    public var sampleReady: Bool
    /// The people's words for the self-described style being sampled.
    public var sampleWords: String?
    /// The last run failed; the kind to start again.
    public var failed: FilmJob.Kind?
    /// The package's photo names (`p001`) and the photos they are, so the
    /// script can show which photos a shot uses. Stays on this Mac.
    public var photos: [String: String]
    public var versions: [Version]
    /// The version picked to play ("change back"); nil plays the newest.
    public var shown: String?
    /// The model ID used for the current or most recent run of this chapter.
    public var model: String?
    /// Display name of the model used for the current or most recent run.
    public var modelLabel: String?

    /// The version that plays: the one picked, else the newest.
    public var shownVersion: Version? {
        versions.first { $0.id == shown } ?? versions.first
    }

    public init(chapterID: String, title: String, style: String, note: String? = nil, jobID: String? = nil,
                jobKind: FilmJob.Kind? = nil, byPartner: Bool = false, scriptReady: Bool = false,
                sampleReady: Bool = false, sampleWords: String? = nil, failed: FilmJob.Kind? = nil,
                photos: [String: String] = [:], versions: [Version] = [], shown: String? = nil,
                model: String? = nil, modelLabel: String? = nil) {
        self.chapterID = chapterID
        self.title = title
        self.style = style
        self.note = note
        self.jobID = jobID
        self.jobKind = jobKind
        self.byPartner = byPartner
        self.scriptReady = scriptReady
        self.sampleReady = sampleReady
        self.sampleWords = sampleWords
        self.failed = failed
        self.photos = photos
        self.versions = versions
        self.shown = shown
        self.model = model
        self.modelLabel = modelLabel
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            chapterID: try values.decode(String.self, forKey: .chapterID),
            title: try values.decodeIfPresent(String.self, forKey: .title) ?? "",
            style: try values.decodeIfPresent(String.self, forKey: .style) ?? "",
            note: try values.decodeIfPresent(String.self, forKey: .note),
            jobID: try values.decodeIfPresent(String.self, forKey: .jobID),
            jobKind: try? values.decodeIfPresent(FilmJob.Kind.self, forKey: .jobKind),
            byPartner: try values.decodeIfPresent(Bool.self, forKey: .byPartner) ?? false,
            scriptReady: try values.decodeIfPresent(Bool.self, forKey: .scriptReady) ?? false,
            sampleReady: try values.decodeIfPresent(Bool.self, forKey: .sampleReady) ?? false,
            sampleWords: try values.decodeIfPresent(String.self, forKey: .sampleWords),
            failed: try? values.decodeIfPresent(FilmJob.Kind.self, forKey: .failed),
            photos: try values.decodeIfPresent([String: String].self, forKey: .photos) ?? [:],
            versions: try values.decodeIfPresent([Version].self, forKey: .versions) ?? [],
            shown: try values.decodeIfPresent(String.self, forKey: .shown),
            model: try values.decodeIfPresent(String.self, forKey: .model),
            modelLabel: try values.decodeIfPresent(String.self, forKey: .modelLabel)
        )
    }
}

extension FilmJob.Kind: Codable {}

/// The characters, drawn once and used in every film.
public struct FilmCharacterRecord: Codable, Equatable, Sendable {
    /// The character job running now.
    public var jobID: String?
    /// What the people asked for, one line per person.
    public var note: String?
    /// A card came back and waits for "That's it" or "Redraw".
    public var waitingForYes: Bool
    /// An approved `character.json` is in the folder.
    public var approved: Bool

    public init(jobID: String? = nil, note: String? = nil, waitingForYes: Bool = false, approved: Bool = false) {
        self.jobID = jobID
        self.note = note
        self.waitingForYes = waitingForYes
        self.approved = approved
    }
}

/// Where films live on this Mac (inside the app's own Application Support
/// folder; never in a repository):
///
///     characters/record.json, character.json, poster.jpg
///     characters/new/character.json, poster.jpg    (a card being looked at)
///     chapters/<chapter>/record.json, script.json
///     chapters/<chapter>/<job>/film.mp4, poster.jpg, source.zip
public struct FilmFolder: Sendable {
    public static let keptVersions = 3
    /// Expanded version retention used by the app so chapters can keep A/B runs across models.
    public static let multiModelKeptVersions = 6
    /// The files a finished film hands back.
    public static let filmFiles = ["film.mp4", "poster.jpg", "source.zip"]
    public static let characterFiles = ["character.json", "poster.jpg"]

    public let root: URL
    public let keptVersions: Int

    public init(root: URL, keptVersions: Int = FilmFolder.keptVersions) {
        TestDataIsolationGuard.assertSafeFileURL(root, purpose: "FilmFolder")
        self.root = root
        self.keptVersions = max(1, keptVersions)
    }

    // MARK: Chapters

    public func chapterFolder(_ chapterID: String) -> URL {
        root.appendingPathComponent("chapters", isDirectory: true)
            .appendingPathComponent(Self.safeName(chapterID), isDirectory: true)
    }

    public func record(_ chapterID: String) -> FilmChapterRecord? {
        read(FilmChapterRecord.self, chapterFolder(chapterID).appendingPathComponent("record.json"))
    }

    public func save(_ record: FilmChapterRecord) throws {
        try write(record, chapterFolder(record.chapterID).appendingPathComponent("record.json"))
    }

    /// Every chapter this Mac has a film record for.
    public func records() -> [FilmChapterRecord] {
        let folder = root.appendingPathComponent("chapters", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            read(FilmChapterRecord.self, folder.appendingPathComponent(name).appendingPathComponent("record.json"))
        }
    }

    public func scriptURL(_ chapterID: String) -> URL {
        chapterFolder(chapterID).appendingPathComponent("script.json")
    }

    public func scriptURL(_ chapterID: String, version: String) -> URL {
        versionFolder(chapterID, version: version).appendingPathComponent("script.json")
    }

    public func script(_ chapterID: String) -> FilmScript? {
        guard let data = try? Data(contentsOf: scriptURL(chapterID)) else { return nil }
        return try? FilmScript(data: data)
    }

    /// Reads the script snapshot kept beside `version` when present, falling
    /// back to the chapter's top-level `script.json` for older versions.
    public func script(_ chapterID: String, version: String?) -> FilmScript? {
        if let version,
           let data = try? Data(contentsOf: scriptURL(chapterID, version: version)),
           let parsed = try? FilmScript(data: data) {
            return parsed
        }
        return script(chapterID)
    }

    public func saveScript(_ script: FilmScript, for chapterID: String) throws {
        try FileManager.default.createDirectory(at: chapterFolder(chapterID), withIntermediateDirectories: true)
        try script.data().write(to: scriptURL(chapterID), options: .atomic)
    }

    /// Removes all kept film files and records for a permanently deleted chapter.
    public func removeChapter(_ chapterID: String) {
        try? FileManager.default.removeItem(at: chapterFolder(chapterID))
    }

    /// Removes chapter film folders whose chapter no longer exists, leaving
    /// dynamic long-stay chapters (`stay.*`) and chapters with active runs intact.
    @discardableResult
    public func pruneOrphanedChapters(keeping validChapterIDs: Set<String>) -> [String] {
        let chaptersRoot = root.appendingPathComponent("chapters", isDirectory: true)
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: chaptersRoot.path)) ?? []
        let validSafeNames = Set(validChapterIDs.map(Self.safeName))
        var removed: [String] = []
        for name in names where !name.hasPrefix(".") {
            let folder = chaptersRoot.appendingPathComponent(name, isDirectory: true)
            let record = read(FilmChapterRecord.self, folder.appendingPathComponent("record.json"))
            let chapterID = record?.chapterID ?? name
            if chapterID.hasPrefix("stay.") || validChapterIDs.contains(chapterID) || validSafeNames.contains(name) {
                continue
            }
            if record?.jobID != nil {
                continue
            }
            do {
                try manager.removeItem(at: folder)
                removed.append(chapterID)
            } catch {
                continue
            }
        }
        return removed
    }

    public func versionFolder(_ chapterID: String, version: String) -> URL {
        chapterFolder(chapterID).appendingPathComponent(Self.safeName(version), isDirectory: true)
    }

    public func filmURL(_ chapterID: String, version: String) -> URL {
        versionFolder(chapterID, version: version).appendingPathComponent("film.mp4")
    }

    public func posterURL(_ chapterID: String, version: String) -> URL {
        versionFolder(chapterID, version: version).appendingPathComponent("poster.jpg")
    }

    /// The film's sources, which a "change it" run starts from.
    public func sourceURL(_ chapterID: String, version: String) -> URL {
        versionFolder(chapterID, version: version).appendingPathComponent("source.zip")
    }

    /// One kept chapter film version whose `film.mp4` exists on disk.
    public struct LocalFilmArtifact: Equatable, Sendable {
        public let chapterID: String
        public let versionID: String
        public let filmURL: URL

        public init(chapterID: String, versionID: String, filmURL: URL) {
            self.chapterID = chapterID
            self.versionID = versionID
            self.filmURL = filmURL
        }
    }

    /// Enumerates every kept chapter film version that has a non-empty
    /// `film.mp4` on disk, suitable for background iCloud `CKAsset` persistence.
    public func localFilmArtifacts() -> [LocalFilmArtifact] {
        let manager = FileManager.default
        var found: [LocalFilmArtifact] = []
        for record in records() {
            for version in record.versions {
                let url = filmURL(record.chapterID, version: version.id)
                guard let attributes = try? manager.attributesOfItem(atPath: url.path),
                      let size = (attributes[.size] as? NSNumber)?.int64Value,
                      size > 0 else {
                    continue
                }
                found.append(LocalFilmArtifact(chapterID: record.chapterID, versionID: version.id, filmURL: url))
            }
        }
        return found
    }

    /// True only for tiny JSON metadata files inside `Moments Films/`
    /// (`record.json`, `script.json`, `character.json`, `style.json` and
    /// manifest JSONs) that travel inside 14-day rolling `LibraryBackup`
    /// archives. Strictly excludes `*.mp4`, `*.mov`, `*.zip`, and images so
    /// backups remain KB-lightweight while iCloud holds the video binaries.
    public static func isLightweightBackupMetadataFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard !name.hasPrefix(".") else { return false }
        return url.pathExtension.lowercased() == "json"
    }

    /// Keeps a collected film as the newest version, numbered after the
    /// ones before it and shown from now on, and lets the oldest go past
    /// `keptVersions`. Answers the record as saved.
    @discardableResult
    public func addVersion(_ version: FilmChapterRecord.Version, files: [String: Data], to record: FilmChapterRecord) throws -> FilmChapterRecord {
        let parent = chapterFolder(record.chapterID)
        let folder = versionFolder(record.chapterID, version: version.id)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for (name, data) in files where Self.filmFiles.contains(name) {
                try data.write(to: staging.appendingPathComponent(name), options: .atomic)
            }
            if let scriptData = files["script.json"] ?? (try? Data(contentsOf: scriptURL(record.chapterID))) {
                try scriptData.write(to: staging.appendingPathComponent("script.json"), options: .atomic)
            }
            try replaceDirectory(at: folder, with: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        var record = record
        var version = version
        if let kept = record.versions.first(where: { $0.id == version.id }) {
            version.number = version.number ?? kept.number
        } else if version.number == nil {
            let last: Int = record.versions.compactMap(\.number).max() ?? record.versions.count
            version.number = last + 1
        }
        record.versions.removeAll { $0.id == version.id }
        record.versions.insert(version, at: 0)
        record.shown = nil
        let staleVersions = Array(record.versions.dropFirst(keptVersions))
        record.versions = Array(record.versions.prefix(keptVersions))
        try save(record)
        for old in staleVersions {
            try? FileManager.default.removeItem(at: versionFolder(record.chapterID, version: old.id))
        }
        return record
    }

    // MARK: Self-described styles

    /// What a sample run hands back.
    public static let sampleFiles = ["poster.jpg", "sample.mp4", "style.js", "style.json"]

    public func sampleFolder(_ chapterID: String) -> URL {
        chapterFolder(chapterID).appendingPathComponent("sample", isDirectory: true)
    }

    /// Keeps a sample that came back, in place of the one before.
    public func keepSample(_ files: [String: Data], for chapterID: String) throws {
        let parent = chapterFolder(chapterID)
        let folder = sampleFolder(chapterID)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".staging-sample-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for (name, data) in files where Self.sampleFiles.contains(name) {
                try data.write(to: staging.appendingPathComponent(name), options: .atomic)
            }
            try replaceDirectory(at: folder, with: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// The sample being looked at, as a style (its id is `sample`).
    public func sample(_ chapterID: String) -> FilmCustomStyle? {
        (try? Data(contentsOf: sampleFolder(chapterID).appendingPathComponent("style.json")))
            .flatMap { FilmCustomStyle(id: "sample", json: $0) }
    }

    /// The sample's `style.js`, which a second try starts from.
    public func sampleScript(_ chapterID: String) -> Data? {
        try? Data(contentsOf: sampleFolder(chapterID).appendingPathComponent("style.js"))
    }

    public var stylesFolder: URL { root.appendingPathComponent("styles", isDirectory: true) }

    private func styleFolder(_ id: String) -> URL? {
        guard id.hasPrefix(FilmCustomStyle.prefix) else { return nil }
        let card = String(id.dropFirst(FilmCustomStyle.prefix.count))
        guard !card.isEmpty else { return nil }
        return stylesFolder.appendingPathComponent(Self.safeName(card), isDirectory: true)
    }

    /// "That's it": the sample's style becomes a card; answers its id.
    public func keepSampleAsStyle(_ chapterID: String) throws -> String {
        let id = FilmCustomStyle.prefix + UUID().uuidString.prefix(8).lowercased()
        guard let folder = styleFolder(id) else { throw CocoaError(.fileWriteUnknown) }
        let sample = sampleFolder(chapterID)
        guard FileManager.default.fileExists(atPath: sample.appendingPathComponent("style.js").path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try FileManager.default.createDirectory(at: stylesFolder, withIntermediateDirectories: true)
        let staging = stylesFolder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for name in ["style.js", "style.json", "poster.jpg"] {
                let from = sample.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: from.path) else { continue }
                try FileManager.default.copyItem(at: from, to: staging.appendingPathComponent(name))
            }
            try replaceDirectory(at: folder, with: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return id
    }

    /// The kept cards, newest first.
    public func customStyles() -> [FilmCustomStyle] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: stylesFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let dated: [(Date, FilmCustomStyle)] = folders.compactMap { folder in
            let id = FilmCustomStyle.prefix + folder.lastPathComponent
            guard let style = customStyle(id) else { return nil }
            let made = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return (made, style)
        }
        return dated.sorted { $0.0 > $1.0 }.map(\.1)
    }

    public func customStyle(_ id: String) -> FilmCustomStyle? {
        guard let folder = styleFolder(id), let data = try? Data(contentsOf: folder.appendingPathComponent("style.json")) else { return nil }
        return FilmCustomStyle(id: id, json: data)
    }

    /// The card's `style.js`, which every run of a film in it carries.
    public func customStyleScript(_ id: String) -> Data? {
        styleFolder(id).flatMap { try? Data(contentsOf: $0.appendingPathComponent("style.js")) }
    }

    public func customStylePoster(_ id: String) -> URL? {
        styleFolder(id)?.appendingPathComponent("poster.jpg")
    }

    // MARK: Characters

    public var charactersFolder: URL { root.appendingPathComponent("characters", isDirectory: true) }
    public var newCharactersFolder: URL { charactersFolder.appendingPathComponent("new", isDirectory: true) }

    public var characters: FilmCharacterRecord {
        read(FilmCharacterRecord.self, charactersFolder.appendingPathComponent("record.json")) ?? FilmCharacterRecord()
    }

    public func save(_ characters: FilmCharacterRecord) throws {
        try write(characters, charactersFolder.appendingPathComponent("record.json"))
    }

    /// The approved characters, for a film's package.
    public var approvedCharacter: Data? {
        guard characters.approved else { return nil }
        return try? Data(contentsOf: charactersFolder.appendingPathComponent("character.json"))
    }

    /// A card that came back, kept apart until someone says yes.
    public func keepNewCharacters(_ files: [String: Data]) throws {
        try FileManager.default.createDirectory(at: charactersFolder, withIntermediateDirectories: true)
        let staging = charactersFolder.appendingPathComponent(".staging-new-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for (name, data) in files where Self.characterFiles.contains(name) {
                try data.write(to: staging.appendingPathComponent(name), options: .atomic)
            }
            try replaceDirectory(at: newCharactersFolder, with: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        var record = characters
        record.jobID = nil
        record.waitingForYes = true
        try save(record)
    }

    /// "That's it": the new card becomes the one every film uses; the one
    /// before it stays as `previous/` so it can be brought back.
    public func approveNewCharacters() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: charactersFolder, withIntermediateDirectories: true)
        let previous = charactersFolder.appendingPathComponent("previous", isDirectory: true)
        if characters.approved {
            let previousStaging = charactersFolder.appendingPathComponent(".staging-previous-\(UUID().uuidString)", isDirectory: true)
            do {
                try manager.createDirectory(at: previousStaging, withIntermediateDirectories: true)
                for name in Self.characterFiles {
                    let file = charactersFolder.appendingPathComponent(name)
                    if manager.fileExists(atPath: file.path) {
                        try manager.copyItem(at: file, to: previousStaging.appendingPathComponent(name))
                    }
                }
                try replaceDirectory(at: previous, with: previousStaging)
            } catch {
                try? manager.removeItem(at: previousStaging)
                throw error
            }
        }
        for name in Self.characterFiles {
            let source = newCharactersFolder.appendingPathComponent(name)
            let target = charactersFolder.appendingPathComponent(name)
            guard manager.fileExists(atPath: source.path) else { continue }
            let data = try Data(contentsOf: source)
            try data.write(to: target, options: .atomic)
        }
        try? manager.removeItem(at: newCharactersFolder)
        var record = characters
        record.waitingForYes = false
        record.approved = true
        try save(record)
    }

    // MARK: Plumbing

    private func replaceDirectory(at destination: URL, with staging: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            #if canImport(Darwin)
            _ = try manager.replaceItemAt(destination, withItemAt: staging, backupItemName: nil, options: [])
            #else
            let backup = destination.deletingLastPathComponent()
                .appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
            try manager.moveItem(at: destination, to: backup)
            do {
                try manager.moveItem(at: staging, to: destination)
                try? manager.removeItem(at: backup)
            } catch {
                try? manager.moveItem(at: backup, to: destination)
                throw error
            }
            #endif
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
    }

    /// A file name for an id: letters, digits, `-` and `_` only.
    static func safeName(_ id: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let name = String(id.map { allowed.contains($0) ? $0 : "_" }.prefix(80))
        return name.isEmpty ? "_" : name
    }

    private func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
