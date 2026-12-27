import Foundation

@main
struct QueryTrigramHarness {
    static func main() {
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        let english = "When did Caroline go to the LGBTQ support group?"
        let englishTerms = MemoryStore.trigrams(english)
        check(englishTerms.contains("gro"),
              "English query terms reach the final content word instead of stopping at the 24-gram prefix")
        check(!englishTerms.contains("Whe") && !englishTerms.contains("hen"),
              "English stop words do not consume the trigram budget")
        check(englishTerms.count <= 24, "English query remains capped at 24 terms")
        check(englishTerms.count == Set(englishTerms).count, "English query terms remain unique")
        check(MemoryStore.trigrams("I?").isEmpty, "queries shorter than one trigram stay empty")
        check(MemoryStore.trigrams("What did Caroline buy?") == [
            "Wha", "hat", "atd", "tdi", "did", "idC", "dCa", "Car",
            "aro", "rol", "oli", "lin", "ine", "neb", "ebu", "buy",
        ], "queries that fit under the legacy cap retain their original terms")

        let denseEnglish = "Did Caroline discuss watercolor exhibitions, visiting independent bookstores, and booking tickets for the midnight planetarium?"
        check(MemoryStore.trigrams(denseEnglish).contains("ium"),
              "English query still reaches its final content word when the content terms themselves exceed 24")

        let chinese = "昨天林晓和朋友去了山顶看流星雨，第二天又去附近的海边拍摄蓝色鹦鹉的照片并告诉家人这次旅行很开心"
        let chineseTerms = MemoryStore.trigrams(chinese)
        check(chineseTerms.contains("很开心"),
              "Chinese query samples terms across the full question, including the final detail")
        check(chineseTerms.count <= 24, "Chinese query remains capped at 24 terms")

        let mixed = "请记住 meeting 后我们决定保留 project Aurora 的 schedule 到下周日，音乐会在广州举行"
        let mixedTerms = MemoryStore.trigrams(mixed)
        check(mixedTerms.contains("aur"), "mixed-language query retains a Latin content term")
        check(mixedTerms.contains("音乐会"), "mixed-language query retains a CJK query term")
        check(mixedTerms.count <= 24, "mixed-language query remains capped at 24 terms")
        check(mixedTerms.count == Set(mixedTerms).count, "mixed-language query terms remain unique")

        if failures.isEmpty {
            print("QUERY_TRIGRAM_PASS checks=\(checks)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("QUERY_TRIGRAM_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
    }
}
