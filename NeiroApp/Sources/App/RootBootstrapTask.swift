/// 启动任务独立于视图显隐；失败信息与手动重试仍由各服务负责。
@MainActor
final class RootBootstrapTask {
    private var task: Task<Void, Never>?

    @discardableResult
    func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        if let task { return task }
        let task = Task { await operation() }
        self.task = task
        return task
    }
}
