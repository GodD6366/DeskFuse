import Foundation

/// 用户拖拽出的列表顺序：按已保存的键排序，未出现过的新项保持原相对顺序排在后面。
public enum ManualOrder {
    public static func apply<T>(_ items: [T], saved: [String], key: (T) -> String) -> [T] {
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated().sorted { lhs, rhs in
            switch (rank[key(lhs.element)], rank[key(rhs.element)]) {
            case let (l?, r?): l < r
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// 把 `moving` 放到 `target` 所在位置，返回新的键序列。
    public static func move(_ moving: String, to target: String, in keys: [String]) -> [String] {
        guard moving != target, let from = keys.firstIndex(of: moving), let to = keys.firstIndex(of: target) else { return keys }
        var result = keys
        result.remove(at: from)
        result.insert(moving, at: to)
        return result
    }
}
