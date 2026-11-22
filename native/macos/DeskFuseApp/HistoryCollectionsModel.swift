import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// UI-facing collection actions for `HistoryModel`.
///
/// Stored state (`lists`, `listID`) belongs to `HistoryModel`; this extension
/// keeps every write behind `HistorySession` and re-reads rows or lists instead
/// of changing local copies. That keeps a slow rename/add/remove from editing a
/// row that the person has already moved away from.
extension HistoryModel {
    var currentList: HistoryList? {
        guard let listID else { return nil }
        return lists.first { $0.id == listID }
    }

    func refreshLists() async {
        guard let session = runtime.session else { return }
        do {
            let loaded = try await session.lists()
            lists = loaded
            if let listID, !loaded.contains(where: { $0.id == listID }) {
                self.listID = nil
            }
        } catch is CancellationError {
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
        }
    }

    func selectList(_ id: String?) async {
        guard !actionBusy else { return }
        listID = id
        error = nil
        await refresh()
    }

    @discardableResult
    func createList(named name: String) async -> HistoryList? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            error = "列表名称不能为空。"
            return nil
        }
        guard name.utf8.count <= HistoryCollectionLimits.standard.listNameBytes else {
            error = "列表名称过长，请缩短后重试。"
            return nil
        }
        guard let session = runtime.session else {
            error = "历史库尚未打开，列表未创建。"
            return nil
        }
        guard beginCollectionAction() else { return nil }
        defer { actionBusy = false }
        do {
            let created = try await session.createList(name: name)
            await refreshLists()
            showCollectionNotice("已创建列表“\(created.name)”")
            return created
        } catch is CancellationError {
            return nil
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return nil
        }
    }

    @discardableResult
    func renameList(_ id: String, to name: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            error = "列表名称不能为空。"
            return false
        }
        guard name.utf8.count <= HistoryCollectionLimits.standard.listNameBytes else {
            error = "列表名称过长，请缩短后重试。"
            return false
        }
        guard let session = runtime.session else {
            error = "历史库尚未打开，列表未重命名。"
            return false
        }
        guard beginCollectionAction() else { return false }
        defer { actionBusy = false }
        do {
            try await session.renameList(id, to: name)
            await refreshLists()
            showCollectionNotice("已重命名列表")
            return true
        } catch is CancellationError {
            return false
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return false
        }
    }

    /// Deletes only the list and its memberships. History rows remain in the
    /// library, so the confirmation copy in the view must say so explicitly.
    @discardableResult
    func deleteList(_ id: String) async -> Bool {
        guard let session = runtime.session else {
            error = "历史库尚未打开，列表未删除。"
            return false
        }
        guard beginCollectionAction() else { return false }
        defer { actionBusy = false }
        do {
            try await session.deleteList(id)
            if listID == id {
                listID = nil
                await refreshLists()
                await refresh()
            } else {
                await refreshLists()
            }
            showCollectionNotice("已删除列表，历史内容仍保留")
            return true
        } catch is CancellationError {
            return false
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return false
        }
    }

    @discardableResult
    func setTitle(_ id: UUID, title: String?) async -> Bool {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed?.isEmpty == true ? nil : trimmed
        if let value, value.utf8.count > HistoryCollectionLimits.standard.titleBytes {
            error = "标题过长，请缩短后重试。"
            return false
        }
        guard let session = runtime.session else {
            error = "历史库尚未打开，标题未保存。"
            return false
        }
        guard beginCollectionAction() else { return false }
        defer { actionBusy = false }
        do {
            try await session.setTitle(id, title: value)
            await refresh()
            if selection == id {
                await loadDetail(force: true)
            }
            showCollectionNotice(value == nil ? "已恢复内容预览标题" : "标题已保存")
            return true
        } catch is CancellationError {
            return false
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return false
        }
    }

    @discardableResult
    func addHistory(_ historyID: UUID, to target: String) async -> Bool {
        let targetName = lists.first { $0.id == target }?.name ?? "列表"
        guard let session = runtime.session else {
            error = "历史库尚未打开，条目未加入列表。"
            return false
        }
        guard beginCollectionAction() else { return false }
        defer { actionBusy = false }
        do {
            try await session.addListMember(historyID, to: target)
            await refreshLists()
            if listID == target {
                await refresh()
            }
            showCollectionNotice("已加入“\(targetName)”")
            return true
        } catch is CancellationError {
            return false
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return false
        }
    }

    @discardableResult
    func removeHistory(_ historyID: UUID, from target: String) async -> Bool {
        let targetName = currentList?.name ?? "列表"
        guard let session = runtime.session else {
            error = "历史库尚未打开，条目未从列表移除。"
            return false
        }
        guard beginCollectionAction() else { return false }
        defer { actionBusy = false }
        do {
            try await session.removeListMember(historyID, from: target)
            await refreshLists()
            if self.listID == target {
                await refresh()
            }
            showCollectionNotice("已从“\(targetName)”移除")
            return true
        } catch is CancellationError {
            return false
        } catch {
            runtime.recordFailure(error)
            self.error = Self.collectionMessage(error)
            return false
        }
    }

    private func beginCollectionAction() -> Bool {
        guard !actionBusy else { return false }
        actionBusy = true
        error = nil
        return true
    }

    private func showCollectionNotice(_ message: String) {
        confirmation = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.confirmation == message {
                self?.confirmation = nil
            }
        }
    }

    private static func collectionMessage(_ error: any Error) -> String {
        guard let error = error as? HistoryError else {
            return HistoryPresentation.recovery(error)
        }
        switch error {
        case .invalidData, .invalidOffset:
            return "列表名称或标题不符合要求：列表名称不能为空，标题和名称也不能超过长度上限。"
        case .immutableConflict:
            return "这个条目已经在该列表中，未重复加入。"
        case .protectedCapacity:
            return "列表或条目数量已达到上限。请先删除不再需要的列表。"
        case .missingEntry:
            return "列表或历史条目已不存在，可能已被删除。"
        case .cancelled:
            return "历史库已关闭，操作未完成。"
        default:
            return HistoryPresentation.recovery(error)
        }
    }
}
