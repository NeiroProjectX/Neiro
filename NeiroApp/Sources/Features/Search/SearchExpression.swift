import Foundation

// MARK: - 搜索表达式模型

/// 搜索表达式 Token，表示普通文本、排除文本或结构化命名空间键值对。
enum SearchToken: Equatable, Hashable {
    /// 普通文本（精确搜索）。`text` 不含外层引号。
    case plainText(String)
    /// 排除文本。`text` 不含外层引号。
    case excludeText(String)
    /// 结构化条件 `$namespace:value$`。
    /// `negated=true` 表示排除形式 `$-namespace:value$`。
    case structured(namespace: SearchNamespace, value: String, negated: Bool)
}

/// 搜索命名空间枚举。
enum SearchNamespace: String, CaseIterable, Equatable, Hashable {
    case tag, tagw, circle, va
    case rate, price, sell, age, duration, lang

    /// 固定候选值。
    var fixedCandidates: [String] {
        switch self {
        case .rate:     return ["4.7", "4.75", "4.8", "4.85", "4.9", "4.95"]
        case .price:    return ["100", "300", "500", "700", "1000", "2000"]
        case .sell:     return ["100", "300", "500", "700", "1000", "2000"]
        case .age:      return ["general", "r15", "adult"]
        case .duration: return ["20m", "30m", "40m", "50m", "1h", "1.2h"]
        default:        return []
        }
    }

    /// UI 可选择该命名空间值（实体候选或固定候选）。
    var hasSelectableValues: Bool { self != .lang }

    var displayName: String {
        switch self {
        case .tag:      return "标签"
        case .tagw:     return "低愿力"
        case .circle:   return "社团"
        case .va:       return "声优"
        case .rate:     return "评分大于"
        case .price:    return "价格大于"
        case .sell:     return "销量大于"
        case .age:      return "年龄分级"
        case .duration: return "时长大于"
        case .lang:      return "语言"
        }
    }
}

// MARK: - Parser

/// 将搜索文本解析为有序条件，保留引号文本和结构化值内部的空格。
/// 未闭合分隔符按普通输入继续解析，不使整个表达式失败。
enum SearchExpressionParser {

    /// 解析搜索表达式为有序 token 列表。
    static func parse(_ raw: String) -> [SearchToken] {
        var tokens: [SearchToken] = []
        let chars = Array(raw)
        var i = 0
        let n = chars.count

        while i < n {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            if c == "$" {
                if let (token, next) = parseStructured(chars: chars, start: i) {
                    tokens.append(token)
                    i = next
                    continue
                }
                // 未闭合的 $ 退化为普通文本（单个 $ 字符）
                tokens.append(.plainText("$"))
                i += 1
                continue
            }
            if c == "-", i + 1 < n, chars[i + 1] == "\"" {
                if let (text, next) = parseQuoted(chars: chars, start: i + 1) {
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { tokens.append(.excludeText(trimmed)) }
                    i = next
                    continue
                }
                tokens.append(.plainText("-"))
                i += 1
                continue
            }
            if c == "\"" {
                if let (text, next) = parseQuoted(chars: chars, start: i) {
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { tokens.append(.plainText(trimmed)) }
                    i = next
                    continue
                }
                tokens.append(.plainText("\""))
                i += 1
                continue
            }
            var j = i
            var buf = ""
            while j < n, !chars[j].isWhitespace, chars[j] != "$", chars[j] != "\"" {
                buf.append(chars[j])
                if chars[j] == "-", j + 1 < n, chars[j + 1] == "\"" { break }
                j += 1
            }
            if !buf.isEmpty {
                let trimmed = buf.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { tokens.append(.plainText(trimmed)) }
                i = j
            } else {
                i += 1
            }
        }
        return tokens
    }

    /// 解析 `$namespace:value$` 或 `$-namespace:value$`。
    /// 返回 (token, 下一个未消费索引)。
    private static func parseStructured(chars: [Character], start: Int) -> (SearchToken, Int)? {
        var i = start + 1
        let n = chars.count
        var negated = false
        if i < n, chars[i] == "-" {
            negated = true
            i += 1
        }
        var ns = ""
        while i < n, chars[i] != ":", chars[i] != "$" {
            ns.append(chars[i])
            i += 1
        }
        guard i < n, chars[i] == ":" else { return nil }
        i += 1
        var val = ""
        while i < n, chars[i] != "$" {
            val.append(chars[i])
            i += 1
        }
        guard i < n, chars[i] == "$" else { return nil }
        i += 1

        let namespace = SearchNamespace(rawValue: ns.lowercased())
        let trimmedNs = ns.trimmingCharacters(in: .whitespaces)
        let trimmedVal = val.trimmingCharacters(in: .whitespaces)
        guard !trimmedNs.isEmpty, !trimmedVal.isEmpty, let nsEnum = namespace else {
            return nil
        }
        return (.structured(namespace: nsEnum, value: trimmedVal, negated: negated), i)
    }

    /// 解析引号包裹文本。`start` 指向起始 `"`，返回 (内容不含引号, 下一个索引)。
    private static func parseQuoted(chars: [Character], start: Int) -> (String, Int)? {
        var i = start + 1
        let n = chars.count
        var buf = ""
        while i < n, chars[i] != "\"" {
            buf.append(chars[i])
            i += 1
        }
        guard i < n, chars[i] == "\"" else { return nil }
        i += 1
        return (buf, i)
    }
}

// MARK: - Serializer

/// 搜索表达式序列化器，将 Token 列表转换为规范化表达式字符串。
enum SearchExpressionSerializer {

    /// 序列化 token 列表为搜索表达式字符串。
    static func serialize(_ tokens: [SearchToken]) -> String {
        tokens.map { token in
            switch token {
            case .plainText(let text):
                return "\"\(SearchExpressionSerializer.sanitize(text))\""
            case .excludeText(let text):
                return "-\"\(SearchExpressionSerializer.sanitize(text))\""
            case .structured(let ns, let value, let negated):
                let prefix = negated ? "$-" : "$"
                return "\(prefix)\(ns.rawValue):\(value)$"
            }
        }.joined(separator: "\n")
    }

    /// 移除引号与反斜杠，避免产生解析器不支持的转义或破坏文本边界。
    private static func sanitize(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\\", with: "")
    }
}

// MARK: - 表达式工具

/// 表达式工具：构造、解析、长度判断。
enum SearchExpression {
    /// 序列化 token 列表。
    static func serialize(_ tokens: [SearchToken]) -> String {
        SearchExpressionSerializer.serialize(tokens)
    }

    /// 解析表达式字符串。
    static func parse(_ raw: String) -> [SearchToken] {
        SearchExpressionParser.parse(raw)
    }

    /// round-trip：解析再序列化是否稳定（token 集合等价）。
    static func roundTripStable(_ raw: String) -> Bool {
        let tokens = parse(raw)
        let reserialized = serialize(tokens)
        let reparsed = parse(reserialized)
        return tokens == reparsed
    }

    /// 表达式长度是否超过 GET 安全阈值，需用 POST。
    static func needsPost(expression: String) -> Bool {
        expression.count > 500
    }
}

// MARK: - DEBUG 自检（仅 Debug 构建生效）

#if DEBUG
/// 搜索表达式 parser/serializer round-trip 自检。
/// 覆盖：中文、引号、排除、多 token、结构化、$-namespace:value$、直接构造 token。
enum SearchExpressionSelfCheck {
    /// 运行所有 round-trip 样例，失败时 assertionFailure。
    static func assertAll() {
        let rawCases: [String] = [
            "纯爱",
            "\"纯爱\"",
            "-\"纯爱\"",
            "RJ01614939",
            "大山チロル",
            "$tag:纯爱$",
            "$-tag:纯爱$",
            "$tag:双声道立体声/人头麦$",
            "$va:大山チロル$",
            "$circle:Clover Voice$",
            "$rate:4.8$",
            "$price:1000$",
            "$age:adult$",
            "$-age:adult$",
            "$duration:1h$",
            "$tag:纯爱$\n$va:大山チロル$",
            "\"multi word\"\n-\"excluded phrase\"\n$tag:纯爱$",
            "$lang:ja$", // parser 兼容但 UI 不开放
        ]
        for raw in rawCases {
            let tokens = SearchExpressionParser.parse(raw)
            let reserialized = SearchExpressionSerializer.serialize(tokens)
            let reparsed = SearchExpressionParser.parse(reserialized)
            assert(tokens == reparsed,
                   "raw round-trip 失败：\n  raw=\(raw)\n  ser=\(reserialized)\n  tokens=\(tokens)\n  reparsed=\(reparsed)")
        }
        let tokenCases: [[SearchToken]] = [
            [.plainText("纯爱")],
            [.excludeText("纯爱")],
            [.plainText("multi word")],
            [.excludeText("excluded phrase")],
            [.plainText("纯爱"), .excludeText("睡眠"), .structured(namespace: .tag, value: "ASMR", negated: false)],
            [.structured(namespace: .va, value: "大山チロル", negated: false)],
            [.structured(namespace: .age, value: "adult", negated: true)],
        ]
        for tokens in tokenCases {
            let ser = SearchExpressionSerializer.serialize(tokens)
            let reparsed = SearchExpressionParser.parse(ser)
            assert(reparsed == tokens,
                   "token round-trip 失败：ser=\(ser) reparsed=\(reparsed) tokens=\(tokens)")
        }
        let dirty = [SearchToken.plainText("a\"b\\c")]
        let ser = SearchExpressionSerializer.serialize(dirty)
        let reparsed = SearchExpressionParser.parse(ser)
        assert(reparsed == [SearchToken.plainText("abc")],
               "sanitize round-trip 失败：ser=\(ser) reparsed=\(reparsed)")
        let posPrompt = SearchSuggestion(
            displayText: "$tag:", description: "", token: nil,
            isNamespacePrompt: true, namespace: .tag, namespaceNegated: false)
        let negPrompt = SearchSuggestion(
            displayText: "$-tag:", description: "", token: nil,
            isNamespacePrompt: true, namespace: .tag, namespaceNegated: true)
        let posFill = (posPrompt.namespaceNegated ? "$-" : "$") + (posPrompt.namespace?.rawValue ?? "") + ":"
        let negFill = (negPrompt.namespaceNegated ? "$-" : "$") + (negPrompt.namespace?.rawValue ?? "") + ":"
        assert(posFill == "$tag:", "正向 prompt 填充错误：\(posFill)")
        assert(negFill == "$-tag:", "排除 prompt 填充错误：\(negFill)")
    }
}
#endif
