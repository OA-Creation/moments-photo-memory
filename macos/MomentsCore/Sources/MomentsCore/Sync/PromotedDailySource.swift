// high-risk: sharing: provenance snapshot JSON encoded into MediaItem.dailySourceJSON for S4-1b promoted daily copies
import Foundation

/// Normalized circle kind stored inside ``PromotedDailySource``.
public enum PromotedDailyCircleKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case couple
    case direct
    case group
}

/// Read-only snapshot of a friend's or partner's reply captured when promoting
/// a daily moment into a chapter copy. Never stores raw CloudKit account IDs.
public struct PromotedDailyReplySnapshot: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let authorDisplayName: String
    public let text: String
    public let createdAtMs: Int64

    public init(id: String, authorDisplayName: String, text: String, createdAtMs: Int64) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorDisplayName = PromotedDailySource.sanitizedDisplayName(authorDisplayName)
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.createdAtMs = createdAtMs
    }

    public var createdAt: Date {
        Date(timeIntervalSince1970: Double(createdAtMs) / 1000.0)
    }
}

/// Immutable provenance snapshot stored as UTF-8 JSON in `MediaItem.dailySourceJSON`
/// when a friend's or partner's daily moment is saved as an independent chapter copy
/// (S4-1b). Keeps only display names, circle metadata, original remark, and
/// earliest-first non-promoter friend replies — never raw CloudKit account IDs,
/// GPS coordinates, EXIF, person IDs, or Apple Photos identifiers.
public struct PromotedDailySource: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    /// Upper UTF-8 byte budget so the JSON field stays compact on CloudKit.
    public static let maxEncodedBytes = 32_768
    /// Maximum character length of a single remark or reply snapshot.
    public static let maxTextCharacters = 2_000
    /// Maximum character length of display names (`authorDisplayName`, `circleName`).
    public static let maxNameCharacters = 200
    /// CloudKit's `CKCurrentUserDefaultName` sentinel, never allowed as a display name.
    public static let cloudKitDefaultOwnerName = "__defaultOwner__"

    public let schemaVersion: Int
    public let authorDisplayName: String
    public let circleName: String
    public let circleKindRaw: String
    public let publishedAtMs: Int64
    public let remarkText: String?
    public let friendReplies: [PromotedDailyReplySnapshot]
    public let sourceDailyMomentID: String?

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        authorDisplayName: String,
        circleName: String,
        circleKindRaw: String,
        publishedAtMs: Int64,
        remarkText: String? = nil,
        friendReplies: [PromotedDailyReplySnapshot] = [],
        sourceDailyMomentID: String? = nil,
        forbiddenAccountIDs: Set<String> = []
    ) {
        self.schemaVersion = max(1, schemaVersion)
        self.authorDisplayName = Self.sanitizedDisplayName(authorDisplayName, forbiddenAccountIDs: forbiddenAccountIDs)
        self.circleName = Self.sanitizedDisplayName(circleName, forbiddenAccountIDs: forbiddenAccountIDs)
        self.circleKindRaw = PromotedDailyCircleKind(rawValue: circleKindRaw)?.rawValue ?? PromotedDailyCircleKind.group.rawValue
        self.publishedAtMs = publishedAtMs
        self.remarkText = Self.sanitizedText(remarkText)
        self.friendReplies = Self.normalizedReplies(friendReplies, forbiddenAccountIDs: forbiddenAccountIDs)
        self.sourceDailyMomentID = Self.trimmedNonEmpty(sourceDailyMomentID)
    }

    public var circleKind: PromotedDailyCircleKind {
        PromotedDailyCircleKind(rawValue: circleKindRaw) ?? .group
    }

    public var publishedAt: Date {
        Date(timeIntervalSince1970: Double(publishedAtMs) / 1000.0)
    }

    public static func timestampMs(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    /// Encodes deterministically (sorted keys, unescaped slashes), trimming
    /// trailing replies or remark text if necessary to stay within `maxEncodedBytes`.
    public func encodedJSON(maxBytes: Int = Self.maxEncodedBytes) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let budget = max(256, maxBytes)
        var candidate = self
        if let data = try? encoder.encode(candidate), data.count <= budget {
            return String(decoding: data, as: UTF8.self)
        }
        // Preserve earliest replies first (UI displays earliest 2 and expands the rest).
        var replies = candidate.friendReplies
        while !replies.isEmpty {
            replies.removeLast()
            candidate = PromotedDailySource(
                schemaVersion: candidate.schemaVersion,
                authorDisplayName: candidate.authorDisplayName,
                circleName: candidate.circleName,
                circleKindRaw: candidate.circleKindRaw,
                publishedAtMs: candidate.publishedAtMs,
                remarkText: candidate.remarkText,
                friendReplies: replies,
                sourceDailyMomentID: candidate.sourceDailyMomentID
            )
            if let data = try? encoder.encode(candidate), data.count <= budget {
                return String(decoding: data, as: UTF8.self)
            }
        }
        if var remark = candidate.remarkText {
            while !remark.isEmpty {
                let nextCount = max(0, remark.count / 2)
                remark = String(remark.prefix(nextCount))
                candidate = PromotedDailySource(
                    schemaVersion: candidate.schemaVersion,
                    authorDisplayName: candidate.authorDisplayName,
                    circleName: candidate.circleName,
                    circleKindRaw: candidate.circleKindRaw,
                    publishedAtMs: candidate.publishedAtMs,
                    remarkText: remark.isEmpty ? nil : remark,
                    friendReplies: [],
                    sourceDailyMomentID: candidate.sourceDailyMomentID
                )
                if let data = try? encoder.encode(candidate), data.count <= budget {
                    return String(decoding: data, as: UTF8.self)
                }
            }
        }
        if !candidate.circleName.isEmpty {
            var name = candidate.circleName
            while !name.isEmpty {
                name = String(name.prefix(max(0, name.count / 2)))
                candidate = PromotedDailySource(
                    schemaVersion: candidate.schemaVersion,
                    authorDisplayName: candidate.authorDisplayName,
                    circleName: name,
                    circleKindRaw: candidate.circleKindRaw,
                    publishedAtMs: candidate.publishedAtMs,
                    remarkText: nil,
                    friendReplies: [],
                    sourceDailyMomentID: candidate.sourceDailyMomentID
                )
                if let data = try? encoder.encode(candidate), data.count <= budget {
                    return String(decoding: data, as: UTF8.self)
                }
            }
        }
        if !candidate.authorDisplayName.isEmpty {
            var name = candidate.authorDisplayName
            while !name.isEmpty {
                name = String(name.prefix(max(0, name.count / 2)))
                candidate = PromotedDailySource(
                    schemaVersion: candidate.schemaVersion,
                    authorDisplayName: name,
                    circleName: candidate.circleName,
                    circleKindRaw: candidate.circleKindRaw,
                    publishedAtMs: candidate.publishedAtMs,
                    remarkText: nil,
                    friendReplies: [],
                    sourceDailyMomentID: candidate.sourceDailyMomentID
                )
                if let data = try? encoder.encode(candidate), data.count <= budget {
                    return String(decoding: data, as: UTF8.self)
                }
            }
        }
        return nil
    }

    /// Decodes a `MediaItem.dailySourceJSON` string and re-normalizes reply ordering.
    public static func decode(from json: String?) -> PromotedDailySource? {
        guard let raw = trimmedNonEmpty(json), let data = raw.data(using: .utf8) else { return nil }
        guard let decoded = try? JSONDecoder().decode(PromotedDailySource.self, from: data),
              decoded.schemaVersion >= 1 else { return nil }
        return PromotedDailySource(
            schemaVersion: decoded.schemaVersion,
            authorDisplayName: decoded.authorDisplayName,
            circleName: decoded.circleName,
            circleKindRaw: decoded.circleKindRaw,
            publishedAtMs: decoded.publishedAtMs,
            remarkText: decoded.remarkText,
            friendReplies: decoded.friendReplies,
            sourceDailyMomentID: decoded.sourceDailyMomentID
        )
    }

    /// Rejects raw CloudKit user record IDs (`_<hex>`), `local-me`,
    /// `CKCurrentUserDefaultName` (`__defaultOwner__`), or any caller-known account ID,
    /// and clamps display names to `maxNameCharacters`.
    public static func sanitizedDisplayName(_ raw: String, forbiddenAccountIDs: Set<String> = []) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == SyncAccountMap.localAlias || trimmed == cloudKitDefaultOwnerName { return "" }
        if forbiddenAccountIDs.contains(trimmed) { return "" }
        if looksLikeRawCloudKitAccountID(trimmed) { return "" }
        guard trimmed.count > maxNameCharacters else { return trimmed }
        return String(trimmed.prefix(maxNameCharacters))
    }

    private static func looksLikeRawCloudKitAccountID(_ value: String) -> Bool {
        guard value.hasPrefix("_"), value.count >= 16 else { return false }
        let suffix = value.dropFirst()
        return suffix.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") }
    }

    private static func sanitizedText(_ raw: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(raw) else { return nil }
        guard trimmed.count > maxTextCharacters else { return trimmed }
        return String(trimmed.prefix(maxTextCharacters))
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalizedReplies(
        _ replies: [PromotedDailyReplySnapshot],
        forbiddenAccountIDs: Set<String>
    ) -> [PromotedDailyReplySnapshot] {
        var cleaned: [PromotedDailyReplySnapshot] = []
        cleaned.reserveCapacity(replies.count)
        for reply in replies {
            guard let id = trimmedNonEmpty(reply.id),
                  let text = sanitizedText(reply.text) else { continue }
            let name = sanitizedDisplayName(reply.authorDisplayName, forbiddenAccountIDs: forbiddenAccountIDs)
            cleaned.append(PromotedDailyReplySnapshot(
                id: id,
                authorDisplayName: name,
                text: text,
                createdAtMs: reply.createdAtMs
            ))
        }
        cleaned.sort { lhs, rhs in
            if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs < rhs.createdAtMs }
            return lhs.id < rhs.id
        }
        var seen = Set<String>()
        return cleaned.filter { seen.insert($0.id).inserted }
    }
}
