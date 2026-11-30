import Foundation

/// 将固定页长的源站列表按条目偏移重新分页；只读取相交源页，末页计数按查询缓存。
actor FixedPageSourcePager<Item: Sendable & Equatable> {
    private typealias Page = ExternalSourcePage<Item>

    private struct Query: Hashable {
        let key: String
        let pageSize: Int
    }

    private struct PageKey: Hashable {
        let query: Query
        let page: Int
    }

    private struct PendingPage {
        let id: UUID
        let task: Task<Page, Error>
    }

    private struct Total {
        let sourcePages: Int
        let items: Int
    }

    private var pages: [PageKey: Page] = [:]
    private var pageOrder: [PageKey] = []
    private var pending: [PageKey: PendingPage] = [:]
    private var totals: [Query: Total] = [:]
    private var queryOrder: [Query] = []
    private var generation: UInt64 = 0

    func page(key: String, page: Int, pageSize: Int, sourcePageSize: Int,
              load: @escaping @Sendable (Int) async throws -> ExternalSourcePage<Item>) async throws
        -> ExternalSourcePage<Item> {
        guard page > 0, (1...100).contains(pageSize), (1...100).contains(sourcePageSize) else {
            throw ExternalSourceError.invalidResponse
        }
        let (start, startOverflow) = (page - 1).multipliedReportingOverflow(by: pageSize)
        let (end, endOverflow) = start.addingReportingOverflow(pageSize)
        guard !startOverflow, !endOverflow else { throw ExternalSourceError.invalidResponse }
        let query = Query(key: key, pageSize: sourcePageSize)
        let requestGeneration = generation
        let firstPage = start / sourcePageSize + 1
        let first = try await sourcePage(PageKey(query: query, page: firstPage), load: load)
        let sourcePages = first.totalPages
        let lastPage = min(sourcePages, (end - 1) / sourcePageSize + 1)
        guard firstPage <= lastPage else { throw ExternalSourceError.invalidResponse }

        var loaded = [firstPage: first]
        var remaining = firstPage < lastPage ? Array((firstPage + 1)...lastPage) : []
        if totals[query]?.sourcePages != sourcePages {
            totals[query] = nil
            if sourcePages != firstPage, !remaining.contains(sourcePages) { remaining.append(sourcePages) }
        }
        try await withThrowingTaskGroup(of: (Int, Page).self) { group in
            var iterator = remaining.makeIterator()
            for _ in 0..<min(3, remaining.count) {
                if let number = iterator.next() {
                    group.addTask {
                        (number, try await self.sourcePage(PageKey(query: query, page: number), load: load))
                    }
                }
            }
            while let (number, response) = try await group.next() {
                guard response.totalPages == sourcePages else { throw ExternalSourceError.invalidResponse }
                loaded[number] = response
                if let number = iterator.next() {
                    group.addTask {
                        (number, try await self.sourcePage(PageKey(query: query, page: number), load: load))
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard requestGeneration == generation else { throw CancellationError() }
        let total: Int
        if let cached = totals[query] {
            total = cached.items
        } else {
            guard let last = loaded[sourcePages] else { throw ExternalSourceError.invalidResponse }
            let (prefix, prefixOverflow) = (sourcePages - 1).multipliedReportingOverflow(by: sourcePageSize)
            let (count, countOverflow) = prefix.addingReportingOverflow(last.items.count)
            guard !prefixOverflow, !countOverflow else { throw ExternalSourceError.invalidResponse }
            total = count
            remember(Total(sourcePages: sourcePages, items: count), for: query)
        }
        guard page <= Pagination.pageCount(totalCount: total, pageSize: pageSize) else {
            throw ExternalSourceError.invalidResponse
        }
        var items: [Item] = []
        for number in firstPage...lastPage {
            guard let response = loaded[number] else { throw ExternalSourceError.invalidResponse }
            let sourceStart = (number - 1) * sourcePageSize
            let lower = min(response.items.count, max(0, start - sourceStart))
            let upper = min(response.items.count, end - sourceStart)
            items.append(contentsOf: response.items[lower..<upper])
        }
        guard items.count == min(pageSize, max(0, total - start)) else {
            throw ExternalSourceError.invalidResponse
        }
        return ExternalSourcePage(items: items, page: page, pageSize: pageSize, totalCount: total)
    }

    func invalidate() {
        generation &+= 1
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll()
        pages.removeAll()
        pageOrder.removeAll()
        totals.removeAll()
        queryOrder.removeAll()
    }

    private func sourcePage(_ key: PageKey,
                            load: @escaping @Sendable (Int) async throws -> Page) async throws -> Page {
        try Task.checkCancellation()
        if let cached = pages[key] { return cached }
        let requestGeneration = generation
        let request: PendingPage
        if let existing = pending[key] {
            request = existing
        } else {
            request = PendingPage(id: UUID(), task: Task { try await load(key.page) })
            pending[key] = request
        }
        do {
            let response = try await request.task.value
            try Task.checkCancellation()
            guard requestGeneration == generation else { throw CancellationError() }
            guard response.pagination.isValid, response.page == key.page,
                  response.pageSize == key.query.pageSize, key.page <= response.totalPages,
                  response.items.count <= key.query.pageSize,
                  key.page == response.totalPages || response.items.count == key.query.pageSize,
                  !response.items.isEmpty || (key.page == 1 && response.totalPages == 1) else {
                throw ExternalSourceError.invalidResponse
            }
            if pages.updateValue(response, forKey: key) == nil {
                pageOrder.append(key)
                if pageOrder.count > 32 { pages[pageOrder.removeFirst()] = nil }
            }
            if pending[key]?.id == request.id { pending[key] = nil }
            return response
        } catch {
            if pending[key]?.id == request.id { pending[key] = nil }
            throw error
        }
    }

    private func remember(_ total: Total, for query: Query) {
        if totals.updateValue(total, forKey: query) == nil {
            queryOrder.removeAll { $0 == query }
            queryOrder.append(query)
            if queryOrder.count > 16 { totals[queryOrder.removeFirst()] = nil }
        }
    }
}
