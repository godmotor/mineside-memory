import Foundation

@main
struct CausalLexiconHarness {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: CausalLexiconHarness <memory-resources>\n", stderr)
            exit(2)
        }
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        let lexicon = CausalLexicon.load(directory: resources)
        check(!lexicon.edges.isEmpty, "causal_lexicon.tsv loads")
        check(lexicon.edges.contains {
            $0.source == "读" && $0.target == "书" && $0.relation == "verb_object" && $0.weight == 1.0
        }, "读 -> 书 is a primary verb_object relation")
        for (source, target) in [("吃", "饭"), ("喝", "水"), ("看", "电影"), ("听", "歌"),
                                 ("写", "字"), ("洗", "澡"), ("睡", "觉"), ("上", "班"),
                                 ("回", "家"), ("养", "宠物"), ("借", "书")] {
            check(lexicon.edges.contains { $0.source == source && $0.target == target },
                  "relation present: \(source) -> \(target)")
        }
        check(Set(lexicon.edges.map { "\($0.source)\t\($0.target)" }).count == lexicon.edges.count,
              "relation pairs are unique")
        check(lexicon.edges.allSatisfy { $0.weight > 0 && $0.weight <= 1 },
              "relation weights stay in (0, 1]")
        let stressExpansion = lexicon.semanticExpandedTerms(for: "梅拉妮靠什么减压？")
        check(stressExpansion.contains { $0.term == "治愈" && $0.weight == 1.0 },
              "减压 expands to 治愈 at primary semantic weight")
        check(stressExpansion.contains { $0.term == "治疗" && $0.weight == 1.0 },
              "减压 expands to 治疗 at primary semantic weight")
        check(stressExpansion.contains { $0.term == "压力" && $0.weight == 1.0 },
              "减压 expands to 压力 at primary semantic weight")
        let pressureExpansion = lexicon.semanticExpandedTerms(for: "压力")
        check(pressureExpansion.contains { $0.term == "治愈" },
              "压力 expands to 治愈")
        check(pressureExpansion.contains { $0.term == "减压" },
              "压力 expands to 减压")
        let illnessExpansion = lexicon.semanticExpandedTerms(for: "生病")
        check(illnessExpansion.contains { $0.term == "治疗" && $0.weight == 0.85 },
              "生病 expands to 治疗 at group weight")
        check(illnessExpansion.contains { $0.term == "心理" || $0.term == "咨询" },
              "multi-hop bridge: 生病 -> 治疗 -> 心理/咨询")
        let symbolExpansion = lexicon.semanticExpandedTerms(for: "符号")
        check(symbolExpansion.contains { $0.term == "代表" && $0.weight == 0.85 },
              "符号 expands to 代表 at group weight")
        let ageExpansion = lexicon.semanticExpandedTerms(for: "乔琳多大了")
        check(ageExpansion.contains { $0.term == "年龄" && $0.weight == 0.85 },
              "多大 expands to 年龄 at group weight")
        check(ageExpansion.contains { $0.term == "岁" },
              "多大 expands to 岁")
        let spouseExpansion = lexicon.semanticExpandedTerms(for: "她的丈夫")
        check(spouseExpansion.contains { $0.term == "妻子" && $0.weight == 0.85 },
              "丈夫 expands to 妻子 at group weight")
        let mentionExpansion = lexicon.semanticExpandedTerms(for: "他提到过")
        check(mentionExpansion.contains { $0.term == "说过" && $0.weight == 0.85 },
              "提到 expands to 说过 at group weight")
        check(lexicon.semanticExpandedTerms(for: "What did she buy yesterday?").isEmpty,
              "unrelated query gets no semantic expansion")

        let bookQuery = "梅拉妮童年最喜欢的书是什么？"
        let bookTerms = lexicon.expandedTerms(for: bookQuery)
        check(bookTerms.contains("读"), "query 书 expands to 读")
        check(bookTerms.contains("书"), "query 书 keeps single-character 书 for literal recall")
        check(bookTerms.first == "读", "primary relation 读 ranks first, got \(bookTerms.prefix(3))")
        let readQuery = "她小时候爱读什么"
        let readTerms = lexicon.expandedTerms(for: readQuery)
        check(readTerms.contains("书"), "query 读 expands to 书")
        check(readTerms.contains("读"), "query 读 keeps single-character 读 for literal recall")
        check(lexicon.expandedTerms(for: "What did she buy yesterday?").isEmpty,
              "unrelated query gets no expansion")
        let familyTerms = lexicon.expandedTerms(for: "我家里人什么时候买水果的？")
        check(!familyTerms.contains("回") && !familyTerms.contains("家"),
              "single-character object 家 inside 家人/家里人 must not trigger 回→家")
        check(lexicon.expandedTerms(for: "喜欢的书是什么").first == "读",
              "explicit object_verb cue 书 -> 读 ranks 读 first")
        check(CausalLexicon.parse("读\t书\tverb_object\t1.0\nbroken\n").edges.count == 1,
              "parser skips malformed rows")
        check(CausalLexicon.load(directory: URL(fileURLWithPath: "/nonexistent-causal-dir")).edges.isEmpty,
              "missing resource degrades to empty")

        MemoryTaxonomy.resourceDirectory = resources
        guard let taxonomy = MemoryTaxonomy.shared else {
            fputs("TAXONOMY_LOAD_FAILED: \(MemoryTaxonomy.loadFailure ?? "unknown")\n", stderr)
            exit(3)
        }
        let store = try MemoryStore(path: ":memory:")
        try store.upsertEvent(.init(eid: "ev-read", at: "2023-07-01 10:00", actor: "selen",
                                    text: "Selen：我小时候最爱读《夏洛的网》",
                                    sourceTurn: 1, kind: "小时候", embedding: nil))
        try store.upsertSummary(.init(sid: "s97_104", at: "2023-07-01 10:00",
                                      fromTurn: 97, toTurn: 104, coversTurns: "97-104",
                                      text: "Selen：我小时候最爱读《夏洛的网》。看到友谊和同情心能带来改变，真的太打动人了。"))
        let retriever = try MemoryRetriever(store: store, taxonomy: taxonomy)
        let directEvents = try store.searchEvents(bookQuery, limit: 200)
        check(directEvents.isEmpty, "control: literal trigram FTS alone misses 读 for a 书 query; got \(directEvents.count)")
        let events = try retriever.retrieveEvents(bookQuery, limit: 3)
        check(events.contains { $0.text.contains("夏洛的网") },
              "causal lexicon bridges 书 query to 读 event")
        let summaries = try retriever.retrieveSummaries(bookQuery, limit: 2)
        check(summaries.contains { $0.text.contains("夏洛的网") },
              "causal lexicon bridges 书 query to 读 summary")

        guard let bookSlot = taxonomy.slot("like_most.book@base") else {
            fputs("MISSING_BOOK_SLOT\n", stderr)
            exit(4)
        }
        try store.upsert(entity: "user", entityType: "user", domain: bookSlot.domain,
                         slot: bookSlot.sid, slotLabel: bookSlot.label, value: "夏洛的网")
        let readQuestion = "她小时候读什么？"
        let directFacts = try store.search(readQuestion, limit: 200)
        check(directFacts.isEmpty, "control: literal trigram FTS alone misses 书 fact for a 读 query; got \(directFacts.count)")
        let facts = try retriever.retrieve(readQuestion)
        check(facts.contains { $0.fact.slot == bookSlot.sid && $0.fact.value == "夏洛的网" },
              "causal lexicon bridges 读 query to 书 fact")

        if failures.isEmpty {
            print("CAUSAL_LEXICON_PASS checks=\(checks) edges=\(lexicon.edges.count)")
            return
        }
        for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
        fputs("CAUSAL_LEXICON_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
        exit(1)
    }
}
