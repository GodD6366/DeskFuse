import Foundation

/// User-created, named history collection. Membership is deliberately separate
/// from `history.favorite`: a favorite is a retention/visibility decision, while
/// a list is an ordered user-defined grouping.
public struct HistoryList: Equatable, Sendable {
    public let id: String
    public let name: String
    public let position: Int64
    public let createdAtMilliseconds: Int64
    public let updatedAtMilliseconds: Int64
    public let memberCount: Int
}

public struct HistoryListMember: Equatable, Sendable {
    public let historyID: UUID
    public let position: Int64
    public let title: String
    public let preview: String
    public let availability: HistoryAvailability
}

public struct HistoryListContents: Equatable, Sendable {
    public let list: HistoryList
    public let members: [HistoryListMember]
}

/// Bounds for user-authored collection metadata. They are separate from content
/// capacity so a large title or list name cannot bypass the history byte budget.
public struct HistoryCollectionLimits: Equatable, Sendable {
    public static let standard = try! HistoryCollectionLimits()

    public let lists: Int
    public let members: Int
    public let titleBytes: Int
    public let listNameBytes: Int
    public let listIDBytes: Int

    public init(
        lists: Int = 200_000,
        members: Int = 200_000,
        titleBytes: Int = 16 * 1024,
        listNameBytes: Int = 4 * 1024,
        listIDBytes: Int = 128
    ) throws {
        guard (1...200_000).contains(lists),
              (1...1_000_000).contains(members),
              (1...64 * 1024).contains(titleBytes),
              (1...64 * 1024).contains(listNameBytes),
              (1...1_024).contains(listIDBytes) else {
            throw HistoryError.invalidData
        }
        self.lists = lists
        self.members = members
        self.titleBytes = titleBytes
        self.listNameBytes = listNameBytes
        self.listIDBytes = listIDBytes
    }
}

enum HistoryCollectionValidation {
    static func title(_ value: String?, limits: HistoryCollectionLimits) throws -> String {
        let title = value ?? ""
        guard title.utf8.count <= limits.titleBytes else { throw HistoryError.invalidData }
        return title
    }

    static func listName(_ value: String, limits: HistoryCollectionLimits) throws -> String {
        guard !value.isEmpty, value.utf8.count <= limits.listNameBytes else { throw HistoryError.invalidData }
        return value
    }

    static func listID(_ value: String, limits: HistoryCollectionLimits) throws -> String {
        guard !value.isEmpty, value.utf8.count <= limits.listIDBytes,
              !value.utf8.contains(0) else { throw HistoryError.invalidData }
        return value
    }

    static func utf8Prefix(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var result = ""
        var count = 0
        for character in value {
            let bytes = String(character).utf8.count
            guard count + bytes <= maximumBytes else { break }
            result.append(character)
            count += bytes
        }
        return result
    }
}
