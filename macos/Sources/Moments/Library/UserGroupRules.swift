import Foundation
import SwiftData

/// A smart group's rules, as stored in `UserGroup.rulesData` and kept in step
/// when a place is renamed or two people are merged. Nothing matches photos
/// against them any more: the app makes no smart groups.
public enum UserGroupRuleField: String, Codable, CaseIterable, Hashable, Sendable {
    case place
    case trip
    case type
    case dateRange
    case hasMemory
    case tag
    case person
}

public enum UserGroupRuleOperator: String, Codable, CaseIterable, Hashable, Sendable {
    case equals = "is"
    case isNot
}

public struct UserGroupRule: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var field: UserGroupRuleField
    public var op: UserGroupRuleOperator
    public var value: String
    /// Used by dateRange as an inclusive end date in `yyyy-MM-dd` format.
    public var secondaryValue: String?

    public init(
        id: UUID = UUID(),
        field: UserGroupRuleField,
        op: UserGroupRuleOperator = .equals,
        value: String,
        secondaryValue: String? = nil
    ) {
        self.id = id
        self.field = field
        self.op = op
        self.value = value
        self.secondaryValue = secondaryValue
    }
}

public struct UserGroupRuleSet: Codable, Equatable, Sendable {
    public enum MatchMode: String, Codable, Hashable, Sendable { case all, any }

    public var mode: MatchMode
    public var rules: [UserGroupRule]

    public init(mode: MatchMode = .all, rules: [UserGroupRule] = []) {
        self.mode = mode
        self.rules = rules
    }
}

enum UserGroupRuleEngine {
    /// Only the person who made a chapter renames it or deletes it (issue
    /// #28); adding and removing photos and changing its dates stay open to
    /// both, so this is a check of the app, not of sync.
    static func canEdit(_ group: UserGroup, accountID: String = MomentsAccount.localID) -> Bool {
        group.ownerAccountID == accountID
    }

    static func canDelete(_ group: UserGroup, accountID: String = MomentsAccount.localID) -> Bool {
        canEdit(group, accountID: accountID)
    }
}

extension UserGroupRuleSet {
    static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}
