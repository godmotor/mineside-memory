import Foundation

/// 因果词表：词项关系线索（动作/触发词 → 常见对象或后继词）。
///
/// 资源由 `DevelopTools/causal_lexicon.py` 生成到 `Cells/Memory/causal_lexicon.tsv`，
/// 无表头四列 `source target relation weight`。
/// 问句命中任一端时，扩展到同一关系的两端，交给 `MemoryStore` 做字面补召回；
/// trigram FTS 对单字词无法单独命中，所以两端都会作为字面词传入。
/// `semantic_related` 行组成语义/因果关联图，重排器再按权重做多跳扩展。
struct CausalLexicon {
    struct Edge: Equatable {
        let source: String
        let target: String
        let relation: String
        let weight: Double
    }

    struct Expansion: Equatable {
        let term: String
        let weight: Double
    }

    let edges: [Edge]

    static func load(directory: URL? = nil) -> CausalLexicon {
        var url: URL?
        if let directory {
            let candidate = directory.appendingPathComponent("causal_lexicon.tsv")
            if FileManager.default.fileExists(atPath: candidate.path) { url = candidate }
        }
        if url == nil {
            url = Bundle.main.url(forResource: "causal_lexicon", withExtension: "tsv")
        }
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else {
            return CausalLexicon(edges: [])
        }
        return parse(text)
    }

    static func parse(_ text: String) -> CausalLexicon {
        var edges: [Edge] = []
        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4,
                  !fields[0].isEmpty, !fields[1].isEmpty, !fields[2].isEmpty,
                  let weight = Double(fields[3]), weight > 0, weight <= 1 else { continue }
            edges.append(Edge(source: fields[0], target: fields[1],
                              relation: fields[2], weight: weight))
        }
        return CausalLexicon(edges: edges)
    }

    /// 返回命中关系的两端及相关词，按权重从高到低。问句里已出现的端点也保留，
    /// 因为单字词无法靠 trigram 自己命中。
    func expandedTerms(for query: String, limit: Int = 8, minimumWeight: Double = 0.8) -> [String] {
        let q = query.lowercased().filter { !$0.isWhitespace }
        guard !q.isEmpty, limit > 0 else { return [] }
        var weights: [String: Double] = [:]
        var order: [String] = []
        // 旧 FTS 字面桥只保留动作—对象关系；semantic_related 只用于重排打分的多跳扩展，
        // 避免把「家人」这类 seed 自己塞进 FTS 而绕过相关性闸门。
        for edge in edges where edge.weight >= minimumWeight && edge.relation != "semantic_related" {
            // 单字 cue 只有在左右都不是词内实语素时才触发（避免 家 命中 家人、上 命中 上次）。
            // 单字 source 还要求 primary(1.0)，避免「买/去」这类泛化动词拉入大片无关词。
            let sourceHit: Bool
            if edge.source.count == 1 {
                sourceHit = edge.weight >= 1.0 && Self.containsSingleCharCue(edge.source, in: q)
            } else {
                sourceHit = q.contains(edge.source)
            }
            let targetHit = edge.target.count >= 2 && q.contains(edge.target)
            guard sourceHit || targetHit else { continue }
            for word in [edge.target, edge.source] {
                let key = word.lowercased()
                if weights[key] == nil { order.append(key) }
                weights[key] = max(weights[key] ?? 0, edge.weight)
            }
        }
        let ranked = order.enumerated().sorted { lhs, rhs in
            let lw = weights[lhs.element] ?? 0
            let rw = weights[rhs.element] ?? 0
            if lw != rw { return lw > rw }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return Array(ranked.prefix(limit))
    }

    /// 语义/因果关联图的多跳加权扩展：从问句命中的词出发，沿 `semantic_related`
    /// 边走最多 `hops` 步，按边权和衰减系数累乘，返回问句之外的关联词。
    /// 例如「压力」直接连到 治愈/减压/治疗，第二跳再连到 心理咨询/疾病 等。
    func semanticExpandedTerms(for query: String, limit: Int = 24,
                               minimumWeight: Double = 0.75, hops: Int = 2,
                               decay: Double = 0.6, minimumScore: Double = 0.35) -> [Expansion] {
        let q = query.lowercased().filter { !$0.isWhitespace }
        guard !q.isEmpty, limit > 0, hops >= 0, !edges.isEmpty else { return [] }

        var adjacency: [String: [(term: String, weight: Double)]] = [:]
        var neighborIndex: [String: [String: Int]] = [:]
        var nodeOrder: [String] = []
        var nodeSeen = Set<String>()
        func addNode(_ word: String) {
            if nodeSeen.insert(word).inserted { nodeOrder.append(word) }
        }
        func addNeighbor(_ from: String, _ to: String, _ weight: Double) {
            addNode(from)
            addNode(to)
            var list = adjacency[from] ?? []
            var index = neighborIndex[from] ?? [:]
            if let existing = index[to] {
                if weight > list[existing].weight { list[existing].weight = weight }
            } else {
                index[to] = list.count
                list.append((term: to, weight: weight))
            }
            adjacency[from] = list
            neighborIndex[from] = index
        }
        for edge in edges where edge.relation == "semantic_related" && edge.weight >= minimumWeight {
            let source = edge.source.lowercased()
            let target = edge.target.lowercased()
            addNeighbor(source, target, edge.weight)
            addNeighbor(target, source, edge.weight)
        }
        guard !adjacency.isEmpty else { return [] }

        var best: [String: Double] = [:]
        var discovered: [String: Int] = [:]
        var discoveredCount = 0
        for word in nodeOrder {
            let hit: Bool
            if word.count >= 2 { hit = q.contains(word) }
            else if word.count == 1 { hit = Self.containsSingleCharCue(word, in: q) }
            else { hit = false }
            if hit {
                best[word] = 1.0
                discovered[word] = discoveredCount
                discoveredCount += 1
            }
        }
        var current = nodeOrder.filter { best[$0] != nil }
        for hop in 0..<hops {
            var next: [String] = []
            var nextSeen = Set<String>()
            for source in current {
                let base = best[source] ?? 0
                for neighbor in adjacency[source] ?? [] where neighbor.weight >= minimumWeight {
                    let score = base * neighbor.weight * (hop > 0 ? decay : 1.0)
                    guard score >= minimumScore else { continue }
                    if score > (best[neighbor.term] ?? 0) {
                        if best[neighbor.term] == nil {
                            discovered[neighbor.term] = discoveredCount
                            discoveredCount += 1
                        }
                        best[neighbor.term] = score
                        if nextSeen.insert(neighbor.term).inserted { next.append(neighbor.term) }
                    }
                }
            }
            current = next
        }
        let results = best.compactMap { term, weight -> Expansion? in
            guard !q.contains(term) else { return nil }
            return Expansion(term: term, weight: weight)
        }
        let sorted = results.sorted { lhs, rhs in
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            let l = discovered[lhs.term] ?? Int.max
            let r = discovered[rhs.term] ?? Int.max
            if l != r { return l < r }
            return lhs.term < rhs.term
        }
        return Array(sorted.prefix(limit))
    }

    /// 单字 cue 的上下文护栏：左右必须是边界/标点/功能字或常见谓词。
    private static func containsSingleCharCue(_ word: String, in query: String) -> Bool {
        guard let target = word.first, word.count == 1 else { return query.contains(word) }
        let chars: [Swift.Character] = Array(query)
        for (i, ch) in chars.enumerated() where ch == target {
            let leftOK = i == 0 || isSafeCueContext(chars[i - 1])
            let rightOK = i + 1 == chars.count || isSafeCueContext(chars[i + 1])
            if leftOK && rightOK { return true }
        }
        return false
    }

    private static let safeCueContext: Set<Swift.Character> = Set(
        "的了是在有和与及或就也还又都才很太最更不没别无会能可要想着过吗呢吧啊呀嘛么什哪谁咋怎这那此每个些种位张本部件条只首双对我你他她它咱们已曾刚正快慢好爱喜欢时候前后里外中间上下内早晚今昨明年月日天几半全整多大小看听说读写买吃喝玩穿戴洗做来去回开坐站走跑学教问答想给用拿放找送收借还花存挣睡起"
    )

    private static func isSafeCueContext(_ character: Swift.Character) -> Bool {
        if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1,
           (0x4E00...0x9FFF).contains(scalar.value) {
            return safeCueContext.contains(character)
        }
        return true
    }
}
