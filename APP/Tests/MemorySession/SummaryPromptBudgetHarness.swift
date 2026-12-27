import Darwin
import Foundation

final class MemoryStore {
    struct Fact {
        let entityType: String
        let entity: String
        let slotLabel: String
        let value: String
        let status: String
        let validFrom: String
    }

    struct Summary {
        let sid: String
        let at: String
        let fromTurn: Int
        let toTurn: Int
        let coversTurns: String
        let text: String
    }
}

final class MemoryRetriever {
    struct Hit {
        let fact: MemoryStore.Fact
        let score: Double
    }

    struct ContextHit {
        enum Kind { case fact, event, summary }
        let kind: Kind
        let label: String
        let text: String
        let at: String?
        let score: Double
        var fid: String = ""
        var superseded: Bool = false
        var selectedText: String? = nil
    }
}

final class MemoryTraceReporter {
    func recordPrompt(chars: Int, text: String, memoryChars: Int, facts: Int, summaryLines: Int) {}
}

@main
struct SummaryPromptBudgetHarness {
    static func main() {
        var failures: [String] = []
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        func fullSummary(from first: Int) -> String {
            let rounds = (first..<(first + MemorySummarizer.chunkRounds)).map { turn in
                MemorySummarizer.Draft(round: turn,
                                       user: String(repeating: "u", count: 100),
                                       assistant: String(repeating: "a", count: 100))
            }
            return MemorySummarizer.digest(rounds, maxLineChars: MemorySummarizer.maxLineChars)
        }

        let full = (0..<14).map { index in fullSummary(from: 1 + index * 8) }
        check(full[0].count == MemorySummarizer.maxCharsPerSummary,
              "fixture reaches the computed full-summary bound")

        let hits = full.enumerated().map { index, text in
            MemoryRetriever.ContextHit(kind: .summary,
                                       label: "第\(1 + index * 8)-\(8 + index * 8)轮",
                                       text: text, at: nil, score: 1.0 - Double(index) * 0.05)
        }
        let rendered = MemoryPrompt.renderContextContentWithStats(hits, tokenBudget: 200, eventBudget: 80)
        check(rendered.memorySummaryLines == 13,
              "thirteen compressed full-summary candidates fit the unchanged default retrieval budget")
        check((0..<13).allSatisfy { index in
            rendered.text.contains("第\(1 + index * 8)-\(8 + index * 8)轮")
        }, "all first through thirteenth ranked summary blocks are rendered")
        check(!rendered.text.contains("第105-112轮"),
              "renderer does not exceed the character-bounded full-summary capacity")
        check(rendered.text.count <= MemoryPrompt.defaultSummaryBudget,
              "rendered summary context stays within the derived character bound")

        let short = (0..<12).map { i in
            MemoryRetriever.ContextHit(kind: .summary, label: "第\(1 + i * 8)-\(8 + i * 8)轮",
                                       text: String(repeating: "x", count: 200), at: nil,
                                       score: 1.0 - Double(i) * 0.05)
        }
        let packed = MemoryPrompt.renderContextContentWithStats(short, tokenBudget: 200, eventBudget: 800)
        check(packed.memorySummaryLines == 12,
              "twelve typical-length summaries fill the existing constant summary budget")
        check(packed.text.count <= MemoryPrompt.defaultSummaryBudget,
              "packed typical summaries stay within the unchanged default summary budget")

        let compressed = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .summary, label: "第1-8轮",
                                       text: "1 U:The zebra reads the zebra. Zebra reading, the zebra!",
                                       at: nil, score: 1.0),
        ], compressEnglish: true)
        check(compressed.text.contains("（摘要）第1-8轮 zebra read") &&
              !compressed.text.contains("zebra zebra") && !compressed.text.contains("the zebra"),
              "English summary rendering removes stopwords and dedupes stems: \(compressed.text)")
        let uncompressed = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .summary, label: "第1-8轮",
                                       text: "1 U:The zebra reads the zebra. Zebra reading, the zebra!",
                                       at: nil, score: 1.0),
        ], compressEnglish: false)
        check(uncompressed.text.contains("The zebra reads the zebra."),
              "English summary rendering remains verbatim unless compression is requested")
        let cjkSummary = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .summary, label: "第1-8轮",
                                       text: "1 U:今天去公园散步。 2 A:好。", at: nil, score: 1.0),
        ], compressEnglish: true)
        check(cjkSummary.text.contains("今天去公园散步。"),
              "CJK summaries bypass English stopword/stem compression")

        let datedEvent = [
            MemoryRetriever.ContextHit(kind: .event, label: "经历", text: "去海边看日落",
                                       at: "2023-07-03 10:00", score: 1.0),
        ]
        let temporalEvent = MemoryPrompt.renderContextContentWithStats(
            datedEvent, question: "我什么时候去海边看日落？")
        let plainEvent = MemoryPrompt.renderContextContentWithStats(
            datedEvent, question: "我去了哪里？")
        let unqueriedEvent = MemoryPrompt.renderContextContentWithStats(datedEvent)
        check(temporalEvent.text.contains("2023-07-03 10:00") &&
              unqueriedEvent.text.contains("2023-07-03 10:00") &&
              !plainEvent.text.contains("2023-07-03 10:00") &&
              plainEvent.text.contains("去海边看日落"),
              "event timestamps are retained for temporal or unqueried prompts and omitted for non-temporal questions; got \(temporalEvent.text) | \(plainEvent.text)")

        if failures.isEmpty {
            print("SUMMARY_PROMPT_BUDGET_PASS checks=\(checks) budget=\(MemoryPrompt.defaultSummaryBudget)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("SUMMARY_PROMPT_BUDGET_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
    }
}
