import Foundation

/// 保存候选选择顺序，筛选输入不改变已选择的实体。
struct AdvancedSearchEntitySelection {
    private(set) var entities: [SearchEntity] = []

    func contains(_ entity: SearchEntity) -> Bool {
        entities.contains { $0.id == entity.id }
    }

    mutating func toggle(_ entity: SearchEntity) {
        guard !entity.id.isEmpty,
              !entity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let index = entities.firstIndex(where: { $0.id == entity.id }) {
            entities.remove(at: index)
        } else {
            entities.append(entity)
        }
    }

    mutating func removeAll() {
        entities.removeAll()
    }

    func tokens(namespace: SearchNamespace, negated: Bool) -> [SearchToken] {
        entities.map { .structured(namespace: namespace, value: $0.expressionValue, negated: negated) }
    }
}
