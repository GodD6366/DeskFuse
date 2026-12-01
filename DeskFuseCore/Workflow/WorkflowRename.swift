import Foundation

struct WorkflowRenamePlan: Equatable, Sendable {
    struct Move: Equatable, Sendable {
        let from: String
        let to: String

        init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    let moves: [Move]

    init(moves: [Move]) {
        self.moves = moves
    }
}

/// Renames only the selected top-level items. Files keep their final
/// extension; directories are treated as one name. Names are compared
/// case-insensitively and collisions get an incrementing ` 2`, ` 3` suffix
/// before the extension.
enum WorkflowRenamer {
    static func plan(
        items: [WorkflowWorkspaceItem],
        step: WorkflowStep
    ) throws -> WorkflowRenamePlan {
        struct Desired {
            let item: WorkflowWorkspaceItem
            let base: String
            let suffix: String
            let name: String
        }
        var desired: [Desired] = []
        desired.reserveCapacity(items.count)
        for item in items {
            let parts = WorkflowNames.split(item.name)
            let preservesExtension = item.kind == .file
            var base = preservesExtension ? parts.base : item.name
            let suffix = preservesExtension ? parts.extension : ""
            if !step.find.isEmpty {
                base = base.replacingOccurrences(
                    of: step.find,
                    with: step.replacement,
                    options: [.literal]
                )
            }
            base = step.prefix + base + step.suffix
            guard !base.isEmpty else { throw WorkflowError.invalidRename }
            let name = WorkflowNames.compose(base: base, extension: suffix)
            guard WorkflowNames.isSafeComponent(name) else { throw WorkflowError.invalidRename }
            desired.append(Desired(item: item, base: base, suffix: suffix, name: name))
        }

        // Unchanged names are reserved first so a renamed item cannot take a
        // name that another item already owns.
        var taken: Set<String> = []
        for entry in desired where entry.name == entry.item.name {
            taken.insert(WorkflowNames.collisionKey(entry.name))
        }
        var moves: [WorkflowRenamePlan.Move] = []
        moves.reserveCapacity(desired.count)
        for entry in desired where entry.name != entry.item.name {
            let key = WorkflowNames.collisionKey(entry.name)
            let name: String
            if taken.insert(key).inserted {
                name = entry.name
            } else {
                name = try WorkflowNames.unique(
                    base: entry.base,
                    extension: entry.suffix,
                    taken: &taken
                )
            }
            if name != entry.item.name {
                moves.append(.init(from: entry.item.name, to: name))
            }
        }
        return WorkflowRenamePlan(moves: moves)
    }

    /// Two-phase rename: every source name is vacated to a unique temporary
    /// name before any final name is installed, so swapping two names cannot
    /// clobber one of them.
    static func apply(
        _ plan: WorkflowRenamePlan,
        in directory: TransferDirectory,
        cancellation: WorkflowCancellationToken
    ) throws {
        guard !plan.moves.isEmpty else { return }
        var staged: [(temporary: String, destination: String)] = []
        do {
            for move in plan.moves {
                try cancellation.check()
                let temporary = ".rename.\(UUID().uuidString)"
                try directory.moveExclusive(move.from, to: directory, name: temporary)
                staged.append((temporary, move.to))
            }
            for entry in staged {
                try cancellation.check()
                try directory.moveExclusive(entry.temporary, to: directory, name: entry.destination)
            }
            try directory.synchronize()
        } catch {
            for entry in staged {
                if try directory.exists(entry.temporary) {
                    try? directory.moveExclusive(entry.temporary, to: directory, name: entry.destination)
                }
            }
            throw error
        }
    }
}
