import Foundation

// MARK: - Cross-Platform Library Query & Pagination State

/// Tracks the active query key, loaded items, pagination cursor, and error state for library/favorites grids.
/// Enforces cross-filter isolation: switching to a different `queryKey` immediately clears stale rows so
/// a failed filter load can never display items belonging to the previous filter.
struct LibraryQueryPaginationState<Item: Identifiable> where Item.ID == String {
    var loadedQueryKey: String? = nil
    var items: [Item] = []
    var totalCount: Int = 0
    var isLoading: Bool = false
    var isLoadingMore: Bool = false
    var loadError: String? = nil
    var queryGeneration: UInt64 = 0

    var canLoadMore: Bool {
        !isLoading && !isLoadingMore && items.count < totalCount
    }

    var isShowingStaleQuery: Bool {
        guard let loadedQueryKey else { return false }
        return !items.isEmpty && !loadedQueryKey.isEmpty && loadError != nil
    }

    @discardableResult
    mutating func beginFirstPage(queryKey: String) -> UInt64 {
        queryGeneration &+= 1
        isLoading = true
        isLoadingMore = false
        loadError = nil
        if loadedQueryKey != queryKey {
            items = []
            totalCount = 0
            loadedQueryKey = nil
        }
        return queryGeneration
    }

    @discardableResult
    mutating func finishFirstPage(
        generation: UInt64,
        queryKey: String,
        items newItems: [Item],
        total: Int,
        didSucceed: Bool,
        errorMessage: String = "加载失败，请检查网络连接"
    ) -> Bool {
        guard generation == queryGeneration else { return false }
        isLoading = false
        if didSucceed {
            items = newItems
            totalCount = total
            loadedQueryKey = queryKey
            loadError = nil
        } else {
            loadError = errorMessage
        }
        return true
    }

    mutating func beginNextPage(queryKey: String) -> (generation: UInt64, startIndex: Int)? {
        guard canLoadMore, loadedQueryKey == queryKey else { return nil }
        isLoadingMore = true
        loadError = nil
        return (queryGeneration, items.count)
    }

    @discardableResult
    mutating func finishNextPage(
        generation: UInt64,
        items newItems: [Item],
        total: Int,
        didSucceed: Bool,
        errorMessage: String = "加载更多失败，请重试"
    ) -> Bool {
        guard generation == queryGeneration else { return false }
        isLoadingMore = false
        if didSucceed {
            var existingIds = Set(items.map(\.id))
            for item in newItems where existingIds.insert(item.id).inserted {
                items.append(item)
            }
            if total > 0 {
                totalCount = total
            }
            loadError = nil
        } else {
            loadError = errorMessage
        }
        return true
    }

    mutating func cancelNextPage(generation: UInt64) {
        guard generation == queryGeneration else { return }
        isLoadingMore = false
    }

    mutating func cancelAndInvalidate() {
        queryGeneration &+= 1
        isLoading = false
        isLoadingMore = false
    }

    mutating func reset() {
        queryGeneration &+= 1
        loadedQueryKey = nil
        items = []
        totalCount = 0
        isLoading = false
        isLoadingMore = false
        loadError = nil
    }
}
