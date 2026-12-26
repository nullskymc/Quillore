import Foundation

/// Applies O(1) single-item mutation deltas to an in-memory library item list while
/// preserving the ordering produced by `LibraryStore.appSnapshot()`.
public enum AppLibraryItemPatcher {
    /// Replaces the matching item in `items`, removes it if `trashedAt != nil`, or inserts it
    /// in snapshot sort order when not yet present.
    public static func apply(_ item: AppLibraryItem?, to items: inout [AppLibraryItem]) {
        guard let item else { return }
        if item.trashedAt != nil {
            items.removeAll { $0.key == item.key }
            return
        }
        if let index = items.firstIndex(where: { $0.key == item.key }) {
            items[index] = item
            return
        }
        let insertIndex = items.firstIndex { existing in
            comesBefore(item, existing)
        } ?? items.endIndex
        items.insert(item, at: insertIndex)
    }

    /// Matches `ORDER BY CASE WHEN i.year IS NULL THEN 1 ELSE 0 END, i.year DESC, i.title ASC, i.zotero_key ASC`.
    private static func comesBefore(_ lhs: AppLibraryItem, _ rhs: AppLibraryItem) -> Bool {
        let lhsHasYear = lhs.year != 0
        let rhsHasYear = rhs.year != 0
        if lhsHasYear != rhsHasYear {
            return lhsHasYear
        }
        if lhs.year != rhs.year {
            return lhs.year > rhs.year
        }
        if lhs.title != rhs.title {
            return lhs.title < rhs.title
        }
        return lhs.key < rhs.key
    }
}
