import Foundation

@main
struct ExtractorGrammarHarness {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: ExtractorGrammarHarness <memory-resources>\n", stderr)
            exit(2)
        }
        MemoryTaxonomy.resourceDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let tax = MemoryTaxonomy.shared else {
            fputs("TAXONOMY_LOAD_FAILED: \(MemoryTaxonomy.loadFailure ?? "unknown")\n", stderr)
            exit(3)
        }
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        let resolved: [(String, String?)] = [
            ("我小时候喜欢看书", "childhood.book@base"),
            ("我小时候最喜欢看书", "like_most.book@childhood_q"),
            ("我小时候最爱读书", "like_most.book@childhood_q"),
            ("我最喜欢吃苹果", "like_most.fruit@base"),
            ("我平时喜欢打游戏", "like.game@base"),
            ("我最喜欢的音乐是古典音乐", "like_most.genre@base"),
            ("I like apples.", "like.fruit@base"),
        ]
        for (text, expected) in resolved {
            let got = SlotResolver.resolve(text, tax: tax).sid
            check(got == expected, "resolve \(text) -> \(expected ?? "nil"), got \(got ?? "nil")")
        }
        check(SlotResolver.longestQualifier("梅拉妮童年最喜欢的书是什么") == "childhood_q",
              "童年 is a childhood_q qualifier cue")

        let slots = tax.bySid.values.map { (sid: $0.sid, label: $0.label, domain: $0.domain) }
        let extractor = FactExtractor(slots: slots, names: [], taxonomy: tax)
        let extracted = extractor.extract("我小时候最爱读《夏洛的网》", speaker: .assistant)
        check(extracted.count == 1, "narrative read-title sentence yields one fact")
        if let fact = extracted.first {
            check(fact.slot == "like_most.book@childhood_q",
                  "narrative fact stores childhood favorite-book slot, got \(fact.slot)")
            check(fact.value.contains("夏洛的网"), "book title is preserved in value, got \(fact.value)")
            check(fact.slotLabel == "小时候最喜欢的书", "slot label matches qualified slot")
            check(fact.entity == "selen" && fact.entityType == "selen", "assistant fact is attributed to selen")
        }
        let explicit = extractor.extract("我小时候最喜欢吃苹果", speaker: .user)
        check(explicit.count == 1 && explicit.first?.slot == "like_most.fruit@childhood_q"
              && explicit.first?.value == "苹果",
              "existing explicit-object childhood preference still extracts")
        check(extractor.extract("梅拉妮童年最喜欢的书是什么？", speaker: .assistant).isEmpty,
              "question form still abstains")

        let positiveCases: [(String, String, String)] = [
            ("《霍比特人》也是我最喜欢的书之一", "like_most.book@base", "霍比特人"),
            ("《哈利·波特》是我最喜欢的书", "like_most.book@base", "哈利·波特"),
            ("我最喜欢的菜之一是千层面", "like_most.vegetable@base", "千层面"),
            ("我很喜欢艾米·埃利斯·纳特写的《Becoming 妮可》", "like.book@base", "妮可"),
            ("我喜欢喝咖啡", "like.coffee@base", "咖啡"),
            ("我平时喜欢打篮球", "like.sport@base", "篮球"),
            ("我喜欢听古典音乐", "like.genre@base", "古典音乐"),
            ("我很喜欢乌龟", "like.pet@base", "乌龟"),
            ("我最喜欢喝咖啡", "like_most.coffee@base", "咖啡"),
            ("我喜欢猫", "like.pet@base", "猫"),
        ]
        for (text, slot, valuePart) in positiveCases {
            let got = extractor.extract(text, speaker: .user)
            check(got.count == 1 && got.first?.slot == slot,
                  "positive grammar \(text) -> \(slot), got \(got.first?.slot ?? "nil")")
            check(got.first?.value.lowercased().contains(valuePart.lowercased()) == true,
                  "positive grammar value \(text) contains \(valuePart), got \(got.first?.value ?? "nil")")
        }

        let negativeCases = [
            "这是我家人的照片",
            "我家人在公园度过了美好的一天",
            "品牌形象是关键",
            "成就感是不可思议的",
            "我觉得我的狗也很喜欢",
            "孩子们太喜欢了",
            "我打赌马克斯很喜欢那些徒步",
            "我偏爱剧情片和浪漫喜剧",
            "我热爱游戏",
            "上周末在咖啡馆的美好时光干杯",
            "这是它们一天中最喜欢的时光",
            "我的蛇就喜欢看我放松的样子",
        ]
        for text in negativeCases {
            check(extractor.extract(text, speaker: .user).isEmpty,
                  "guard keyword/subject boundary abstains: \(text)")
        }

        let store = try MemoryStore(path: ":memory:")
        if let fact = extracted.first {
            try store.upsert(entity: fact.entity, entityType: fact.entityType, domain: fact.domain,
                             slot: fact.slot, slotLabel: fact.slotLabel, value: fact.value)
        }
        let retriever = try MemoryRetriever(store: store, taxonomy: tax)
        let question = "梅拉妮童年最喜欢的书是什么？"
        check(retriever.slotConstraint(question) == .slot("like_most.book@childhood_q"),
              "query constraint aligns with extracted qualified slot")
        let hits = try retriever.retrieve(question)
        check(hits.contains { $0.fact.slot == "like_most.book@childhood_q" && $0.fact.value.contains("夏洛的网") },
              "extracted fact is retrievable for the childhood favorite-book question")
        let contextHits = try retriever.retrieveContext(question)
        check(contextHits.contains { $0.kind == .fact && $0.text.contains("夏洛的网") },
              "retrieveContext returns the extracted favorite-book fact")
        for compound in ["乔恩最喜欢的舞蹈风格是什么？", "吉娜最喜欢的舞蹈回忆是什么？",
                         "约翰喜欢什么类型的音乐？", "乔琳提到瑜伽练习时喜欢听哪些音乐人？"] {
            check(retriever.slotConstraint(compound) == .none,
                  "modifier compound does not over-constrain query: \(compound)")
        }

        if failures.isEmpty {
            print("EXTRACTOR_GRAMMAR_PASS checks=\(checks)")
            return
        }
        for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
        fputs("EXTRACTOR_GRAMMAR_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
        exit(1)
    }
}
