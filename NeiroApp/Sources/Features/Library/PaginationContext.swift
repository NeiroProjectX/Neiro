/// 页面重新出现时保留页码，仅在账户或列表上下文变化时回到第一页。
struct PaginationContext {
    private var key: String?

    mutating func page(for key: String, retaining currentPage: Int) -> Int {
        let unchanged = self.key == key
        self.key = key
        return unchanged ? currentPage : 1
    }
}
