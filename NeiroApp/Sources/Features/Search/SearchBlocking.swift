import Foundation

extension BlockTarget {
    static func entity(_ entity: SearchEntity, namespace: SearchNamespace?) -> BlockTarget? {
        switch namespace {
        case .tag, .tagw: return .searchTag(entity)
        case .circle: return .circle(id: Int(entity.id), name: entity.name)
        case .va: return .voiceActor(id: entity.id, name: entity.name)
        default: return nil
        }
    }
}

extension SearchSuggestion {
    var blockTarget: BlockTarget? {
        guard let entity, let token, case .structured(let namespace, _, _) = token else { return nil }
        return BlockTarget.entity(entity, namespace: namespace)
    }
}
