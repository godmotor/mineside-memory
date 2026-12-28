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
        var episodeText: String = ""
        var userName: String = ""
        var assistantName: String = ""
        var slotsJSON: String = "[]"
        var rawEpisodeText: String { episodeText.isEmpty ? text : episodeText }
    }
}

final class MemoryRetriever {
    struct Hit {
        let fact: MemoryStore.Fact
        let score: Double
    }

    struct ContextHit {
        enum Kind { case fact, event, episode }
        let kind: Kind
        let label: String
        let text: String
        let at: String?
        let score: Double
        var fid: String = ""
        var superseded: Bool = false
        var sourceTurn: Int? = nil
        var selectedText: String? = nil
        var userName: String = ""
        var assistantName: String = ""
        var fromTurn: Int = 0
        var toTurn: Int = 0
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

        // Memory block renders only complete raw episodes, never structured summaries.
        let longUser = String(repeating: "长", count: 180) + "用户终标记"
        let longAssistant = String(repeating: "答", count: 210) + "助手终标记"
        let raw = MemorySummarizer.buildEpisode([
            MemorySummarizer.Draft(round: 1, user: longUser, assistant: longAssistant),
        ])
        let episodeSummary = MemoryStore.Summary(
            sid: "s1_1", at: "", fromTurn: 1, toTurn: 1, coversTurns: "1-1",
            text: "STRUCTURED_SUMMARY_SHOULD_NEVER_RENDER", episodeText: raw,
            userName: "奥黛丽", assistantName: "安德鲁", slotsJSON: "[]")
        let memoryBlock = MemoryPrompt.renderMemoryBlock(summaries: [episodeSummary], rounds: [])
        check(memoryBlock.contains("<原文>") && memoryBlock.contains("</原文>") && !memoryBlock.contains("<摘要>"),
              "memory block uses raw-episode tags and no summary tag")
        check(memoryBlock.contains(longUser) && memoryBlock.contains(longAssistant)
              && memoryBlock.contains("奥黛丽") && memoryBlock.contains("安德鲁"),
              "memory block keeps complete raw messages with real speaker names")
        check(!memoryBlock.contains("STRUCTURED_SUMMARY_SHOULD_NEVER_RENDER"),
              "structured summary is never rendered in the memory block")

        // Retrieval rendering also renders only the raw episode.
        let episodeHit = MemoryRetriever.ContextHit(
            kind: .episode, label: "第1-1轮", text: raw, at: nil, score: 1.0,
            userName: "奥黛丽", assistantName: "安德鲁")
        let renderedEpisode = MemoryPrompt.renderContextContentWithStats([episodeHit])
        check(renderedEpisode.memorySummaryLines == 1
              && renderedEpisode.text.contains("（原文）第1-1轮")
              && !renderedEpisode.text.contains("（摘要）"),
              "retrieval renders raw episode with （原文） label")
        check(renderedEpisode.text.contains(longUser) && renderedEpisode.text.contains(longAssistant)
              && renderedEpisode.text.contains("1 奥黛丽：") && renderedEpisode.text.contains("1 安德鲁："),
              "retrieval keeps complete raw messages and turns markers into speaker names")
        check(!renderedEpisode.text.contains("STRUCTURED_SUMMARY_SHOULD_NEVER_RENDER"),
              "structured summary never reaches retrieval rendering")

        // Full budget packing: thirteen over-cap candidates cannot all fit; twelve fit.
        let full = (0..<14).map { index in
            String(repeating: "x", count: MemorySummarizer.maxCharsPerSummary)
        }
        let hits = full.enumerated().map { index, text in
            MemoryRetriever.ContextHit(kind: .episode,
                                       label: "第\(1 + index * 8)-\(8 + index * 8)轮",
                                       text: text, at: nil, score: 1.0 - Double(index) * 0.05,
                                       userName: "奥黛丽", assistantName: "安德鲁")
        }
        let rendered = MemoryPrompt.renderContextContentWithStats(hits, tokenBudget: 200, eventBudget: 80)
        check(rendered.memorySummaryLines == 12,
              "twelve complete full-episode candidates fit the unchanged default retrieval budget")
        check((0..<12).allSatisfy { index in
            rendered.text.contains("第\(1 + index * 8)-\(8 + index * 8)轮")
        }, "all first through twelfth ranked episode blocks are rendered")
        check(!rendered.text.contains("第105-112轮"),
              "renderer does not exceed the character-bounded full-episode capacity")
        check(rendered.text.count <= MemoryPrompt.defaultEpisodeBudget,
              "rendered episode context stays within the derived character bound")

        let short = (0..<12).map { i in
            MemoryRetriever.ContextHit(kind: .episode, label: "第\(1 + i * 8)-\(8 + i * 8)轮",
                                       text: String(repeating: "x", count: 200), at: nil,
                                       score: 1.0 - Double(i) * 0.05)
        }
        let packed = MemoryPrompt.renderContextContentWithStats(short, tokenBudget: 200, eventBudget: 800)
        check(packed.memorySummaryLines == 12,
              "twelve typical-length episodes fill the constant episode budget")
        check(packed.text.count <= MemoryPrompt.defaultEpisodeBudget,
              "packed typical episodes stay within the unchanged default episode budget")

        // Raw English episodes are never stopword/stem compressed, even for English queries.
        let englishRaw = "1 U:The zebra reads the zebra. Zebra reading, the zebra!"
        let compressed = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第1-8轮",
                                       text: englishRaw, at: nil, score: 1.0),
        ], compressEnglish: true)
        check(compressed.text.contains("（原文）第1-8轮")
              && compressed.text.contains("The zebra reads the zebra. Zebra reading, the zebra!")
              && !compressed.text.contains("（摘要）"),
              "English raw episode renders verbatim without summary compression: \(compressed.text)")
        let cjkEpisode = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第1-8轮",
                                       text: "1 U:今天去公园散步。 2 A:好。", at: nil, score: 1.0),
        ], compressEnglish: true)
        check(cjkEpisode.text.contains("（原文）第1-8轮")
              && cjkEpisode.text.contains("今天去公园散步。")
              && cjkEpisode.text.contains("1 用户：") && cjkEpisode.text.contains("2 助手："),
              "CJK raw episode renders complete original text with default speaker labels")

        // selectedText from compact cleaning is rendered verbatim (already complete speaker-labelled messages).
        let selected = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第1-8轮",
                                       text: "ignored", at: nil, score: 1.0,
                                       selectedText: "1 奥黛丽：完整原句一 2 安德鲁：完整原句二",
                                       userName: "奥黛丽", assistantName: "安德鲁"),
        ])
        check(selected.text.contains("1 奥黛丽：完整原句一 2 安德鲁：完整原句二"),
              "compact selected complete messages render verbatim")

        // Structured summary-only hit (no episode) must not leak into output.
        let summaryOnly = MemoryStore.Summary(sid: "s1_8", at: "", fromTurn: 1, toTurn: 8,
                                              coversTurns: "1-8", text: "只该检索的结构化摘要",
                                              episodeText: "", userName: "用户", assistantName: "助手",
                                              slotsJSON: "[]")
        let summaryBlock = MemoryPrompt.renderMemoryBlock(summaries: [summaryOnly], rounds: [])
        check(summaryBlock.contains("只该检索的结构化摘要"),
              "legacy rows without episode_text keep raw-text fallback for old databases")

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
            print("SUMMARY_PROMPT_BUDGET_PASS checks=\(checks) budget=\(MemoryPrompt.defaultEpisodeBudget)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("SUMMARY_PROMPT_BUDGET_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
    }
}
