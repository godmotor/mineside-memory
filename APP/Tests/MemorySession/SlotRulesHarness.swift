import Darwin
import Foundation

private struct RuleCase {
    let name: String
    let text: String
    let slot: String
    let value: String
}

@main
struct SlotRulesHarness {
    static func main() {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: SlotRulesHarness <resource-directory>\n", stderr)
            exit(2)
        }
        MemoryTaxonomy.resourceDirectory = URL(fileURLWithPath: CommandLine.arguments[1])
        var checks = 0
        var failures: [String] = []

        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        guard let taxonomy = MemoryTaxonomy.shared else {
            fputs("TAXONOMY_LOAD_FAILED: \(MemoryTaxonomy.loadFailure ?? "unknown")\n", stderr)
            exit(3)
        }
        check(taxonomy.bySid.count == 35209, "taxonomy has base 34,854 plus 355 extension slots")
        check(taxonomy.labelOf.count == 35209, "all merged slot labels are unique")
        check(taxonomy.lookup(aid: "like", oid: "fruit") == "like.fruit@base",
              "ordinary like.fruit slot is present")
        check(taxonomy.lookup(aid: "dislike", oid: "fruit") == "dislike.fruit@base",
              "ordinary dislike.fruit slot is present")

        let expectedAids: [(String, String, String)] = [
            ("我喜欢吃苹果", "like", "like.fruit@base"),
            ("我爱吃苹果", "like", "like.fruit@base"),
            ("我偏好吃苹果", "like", "like.fruit@base"),
            ("我最喜欢吃苹果", "like_most", "like_most.fruit@base"),
            ("我最爱吃苹果", "like_most", "like_most.fruit@base"),
            ("我不喜欢吃苹果", "dislike", "dislike.fruit@base"),
            ("我不太喜欢苹果", "dislike", "dislike.fruit@base"),
            ("我不太爱吃苹果", "dislike", "dislike.fruit@base"),
            ("我不爱吃苹果", "dislike", "dislike.fruit@base"),
            ("我讨厌苦瓜", "dislike", "dislike.vegetable@base"),
            ("我受不了苦瓜", "dislike", "dislike.vegetable@base"),
            ("我最讨厌苦瓜", "hate_most", "hate_most.vegetable@base"),
            ("我最不喜欢苹果", "hate_most", "hate_most.fruit@base"),
            ("我最受不了苦瓜", "hate_most", "hate_most.vegetable@base"),
            ("I like apples.", "like", "like.fruit@base"),
            ("私はりんごが好きです。", "like", "like.fruit@base"),
        ]
        for (text, aid, expectedSid) in expectedAids {
            check(SlotResolver.longestAttr(text)?.aid == aid,
                  "attribute routing for \(text) -> \(aid)")
            check(SlotResolver.resolve(text, tax: taxonomy).sid == expectedSid,
                  "Swift resolver for \(text) -> \(expectedSid)")
        }

        let extractor = FactExtractor(slots: [], names: [], taxonomy: taxonomy)
        let cases = [
            RuleCase(name: "ordinary_like", text: "我喜欢吃苹果", slot: "like.fruit@base", value: "苹果"),
            RuleCase(name: "ordinary_love_eat", text: "我爱吃苹果", slot: "like.fruit@base", value: "苹果"),
            RuleCase(name: "ordinary_preference", text: "我偏好吃苹果", slot: "like.fruit@base", value: "苹果"),
            RuleCase(name: "highest_like", text: "我最喜欢吃苹果", slot: "like_most.fruit@base", value: "苹果"),
            RuleCase(name: "highest_love_eat", text: "我最爱吃苹果", slot: "like_most.fruit@base", value: "苹果"),
            RuleCase(name: "ordinary_dislike", text: "我不喜欢吃苹果", slot: "dislike.fruit@base", value: "苹果"),
            RuleCase(name: "mild_dislike", text: "我不太喜欢苹果", slot: "dislike.fruit@base", value: "苹果"),
            RuleCase(name: "mild_not_love_eat", text: "我不太爱吃苹果", slot: "dislike.fruit@base", value: "苹果"),
            RuleCase(name: "ordinary_not_love_eat", text: "我不爱吃苹果", slot: "dislike.fruit@base", value: "苹果"),
            RuleCase(name: "plain_averse", text: "我讨厌苦瓜", slot: "dislike.vegetable@base", value: "苦瓜"),
            RuleCase(name: "cannot_stand", text: "我受不了苦瓜", slot: "dislike.vegetable@base", value: "苦瓜"),
            RuleCase(name: "highest_averse", text: "我最讨厌苦瓜", slot: "hate_most.vegetable@base", value: "苦瓜"),
            RuleCase(name: "highest_not_like", text: "我最不喜欢苹果", slot: "hate_most.fruit@base", value: "苹果"),
            RuleCase(name: "highest_cannot_stand", text: "我最受不了苦瓜", slot: "hate_most.vegetable@base", value: "苦瓜"),
            RuleCase(name: "english_like", text: "I like apples.", slot: "like.fruit@base", value: "apples"),
            RuleCase(name: "japanese_like", text: "私はりんごが好きです。", slot: "like.fruit@base", value: "りんご"),
        ]
        for item in cases {
            let extracted = extractor.extract(item.text, speaker: .user)
            check(extracted.count == 1, "\(item.name) emits one fact")
            guard let fact = extracted.first else { continue }
            check(fact.slot == item.slot, "\(item.name) maps to \(item.slot), got \(fact.slot)")
            check(fact.value == item.value, "\(item.name) preserves value \(item.value), got \(fact.value)")
        }
        check(extractor.extract("我不吃苦瓜", speaker: .user).isEmpty,
              "dietary behavior alone is not inferred as dislike")
        check(extractor.extract("我不喜欢吃苹果吗？", speaker: .user).isEmpty,
              "question does not create a preference fact")
        check(SlotResolver.resolve("我不是不喜欢苹果", tax: taxonomy).sid == nil,
              "double-negation preference is abstained by slot resolver")
        check(extractor.extract("我不是不喜欢苹果", speaker: .user).isEmpty,
              "double-negation preference is not written as dislike")

        if failures.isEmpty {
            print("SLOT_RULES_PASS checks=\(checks) preference_cases=\(cases.count)")
            return
        }
        for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
        fputs("SLOT_RULES_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
        exit(1)
    }
}
