import Darwin
import Foundation

final class MemoryStore {
    struct Summary {
        let sid: String
        let at: String
        let fromTurn: Int
        let toTurn: Int
        let coversTurns: String
        let text: String
        let episodeText: String
        let userName: String
        let assistantName: String
        let slotsJSON: String
    }
}

@main
struct SummaryExtractionHarness {
    static func main() {
        var failures: [String] = []
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        let dogTurns: [(String, String)] = [
            ("真酷！我喜欢带着我的四只小狗去逛新公园。上周末太有趣了——我们的狗狗们可以到处跑，呼吸新鲜空气。除此之外，我最近还加入了一个养狗人小组，学习如何更好地照顾它们。", ""),
            ("", "听起来很棒！你的四只小狗一定玩得很开心。你多久和养狗人小组聚一次？"),
            ("是啊，它们玩得很开心。我尽量每周和其他养狗人聚一次，向其他“狗爸妈”取经，也让狗狗们一起玩。你呢？有没有想过加入一个？", ""),
            ("", "看起来很有趣！看到那些可爱的小狗，我也想再养一只了，但我还不确定。照顾两只狗已经很费心了。对于养多只狗的主人，你有什么建议吗？"),
            ("也许你应该先把托比和巴迪照顾好。在考虑再多养几只狗之前，让它们健康快乐地生活是很好的第一步。", ""),
            ("", "谢谢，我想这正是我需要听到的。我会先好好照顾我的狗狗们。"),
            ("那就好！如果需要帮助就告诉我，我随时都在！看它们多开心？你不需要更多的狗来让它们开心！:)", ""),
            ("", "谢谢你，奥黛丽！你真是太好了。我想我已经做到在城市里也能把狗狗照顾好了。"),
        ]
        let dogDrafts = dogTurns.enumerated().map { i, pair in
            MemorySummarizer.Draft(round: 641 + i, user: pair.0, assistant: pair.1)
        }
        let dog = MemorySummarizer.makeSummary(dogDrafts, at: "2023-10-01 10:00",
                                               fromTurn: 641, toTurn: 648,
                                               userName: "奥黛丽", assistantName: "安德鲁")
        let statements = dog.text
        check(statements.contains("安德鲁对奥黛丽表示感谢"), "thanks becomes structured statement")
        check(statements.contains("奥黛丽对安德鲁表示认可"), "acknowledgment becomes structured statement")
        check(statements.contains("安德鲁会好好照顾狗狗们"), "commitment becomes structured statement")
        check(statements.contains("安德鲁能在城市里把狗狗照顾好"), "ability + place becomes structured statement")
        check(statements.contains("奥黛丽建议安德鲁先把托比和巴迪照顾好"), "advice becomes structured statement")
        check(statements.contains("奥黛丽愿意帮助安德鲁"), "help offer becomes structured statement")
        check(statements.contains("奥黛丽喜欢带着四只小狗去逛新公园"), "pronoun is resolved to speaker name")
        check(!statements.contains(" U:") && !statements.contains(" A:") && !statements.contains("1 U"),
              "structured summary contains no transcript markers")
        check(!statements.contains("真酷！我喜欢带着我的四只小狗去逛新公园。上周末太有趣了"),
              "structured summary is not a verbatim copy of raw turns")
        check(statements.count <= MemorySummarizer.maxCharsPerSummary,
              "structured summary respects the retrieval-index character bound")
        check(dog.text != dog.episodeText, "summary and raw episode are distinct representations")

        // Complete raw episode: every non-empty message survives intact, including >96-char turns.
        let longUser = String(repeating: "长", count: 220) + "用户尾标记"
        let longAssistant = String(repeating: "答", count: 240) + "助手尾标记"
        let long = MemorySummarizer.makeSummary(
            [MemorySummarizer.Draft(round: 1, user: longUser, assistant: ""),
             MemorySummarizer.Draft(round: 2, user: "", assistant: longAssistant),
             MemorySummarizer.Draft(round: 3, user: "短句", assistant: "短答")],
            at: "", fromTurn: 1, toTurn: 3, userName: "用户", assistantName: "助手")
        check(long.episodeText.contains(longUser) && long.episodeText.contains(longAssistant),
              "raw episode keeps complete long messages without truncation")
        check(long.episodeText.contains("1 U:") && long.episodeText.contains("2 A:")
              && long.episodeText.contains("3 U:短句") && long.episodeText.contains("3 A:短答"),
              "raw episode keeps turn and side markers for every stored message")
        check(!long.episodeText.contains("…"), "raw episode never clips messages with ellipsis")

        // Per-clause structured slots with speaker/action/object/condition.
        let slots = MemorySummarizer.decodeSlots(dog.slotsJSON)
        check(!slots.isEmpty, "slot JSON decodes")
        check(slots.allSatisfy { !$0.text.isEmpty && !$0.speaker.isEmpty && !$0.subject.isEmpty && !$0.action.isEmpty },
              "every sentence/clause carries text, speaker, subject and action")
        check(slots.contains { $0.speaker == "安德鲁" && $0.action == "照顾" && $0.object.contains("狗狗") },
              "commitment sentence extracts action/object slots")
        check(slots.contains { $0.condition.contains("在城市里") && $0.speaker == "安德鲁" },
              "place condition is extracted into structured slot")
        check(slots.contains { $0.speaker == "奥黛丽" && $0.action == "建议" && $0.object.contains("托比和巴迪") },
              "advice sentence extracts advice slot with object")
        check(slots.contains { $0.speechAct == "thanks" && $0.speaker == "安德鲁" && $0.object == "奥黛丽" },
              "thanks sentence extracts subject/action/object slot")
        check(slots.contains { $0.speechAct == "acknowledgment" && $0.speaker == "奥黛丽" && $0.object == "安德鲁" },
              "ack sentence extracts subject/action/object slot")
        check(!dog.slotsJSON.contains("助手") && !dog.slotsJSON.contains("用户"),
              "explicit speaker names are used instead of generic roles")

        // Name inference from greetings when callers do not pass speaker names.
        let inferredDrafts = [
            MemorySummarizer.Draft(round: 1, user: "嘿，安德鲁！很高兴见到你！",
                                   assistant: "嘿，奥黛丽！我也很高兴。"),
        ]
        let inferred = MemorySummarizer.inferNames(from: inferredDrafts)
        check(inferred.user == "奥黛丽" && inferred.assistant == "安德鲁",
              "greeting addressee is inferred per side: \(inferred)")

        // compress: whole chunks only, complete episodes plus structured index + named speakers.
        let rounds = (1...16).map { i in
            MemorySummarizer.Draft(round: i,
                                   user: i == 1 ? "嘿，安德鲁！我最近加入读书会。" : "第\(i)轮用户内容",
                                   assistant: i == 1 ? "嘿，奥黛丽！听起来不错。" : "第\(i)轮助手内容")
        }
        let fresh = MemorySummarizer().compress(rounds, existing: [], at: "2023-10-01")
        check(fresh.count == 1 && fresh[0].fromTurn == 1 && fresh[0].toTurn == 8,
              "window rounds are sealed as one 8-turn block")
        check(fresh[0].userName == "奥黛丽" && fresh[0].assistantName == "安德鲁",
              "compress persists inferred speaker names")
        check(fresh[0].episodeText.contains("第8轮用户内容") && fresh[0].episodeText.contains("第8轮助手内容"),
              "sealed episode contains every turn of the block")
        check(!fresh[0].text.isEmpty && !fresh[0].text.contains(" U:")
              && !fresh[0].text.contains(" A:") && fresh[0].text != fresh[0].episodeText
              && fresh[0].episodeText.contains("第8轮用户内容"),
              "sealed text is structured summary, not raw transcript copy")
        check(!MemorySummarizer.decodeSlots(fresh[0].slotsJSON).isEmpty,
              "sealed row persists per-sentence slots")

        if failures.isEmpty {
            print("SUMMARY_EXTRACTION_PASS checks=\(checks) structured_chars=\(dog.text.count) episode_chars=\(dog.episodeText.count)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("SUMMARY_EXTRACTION_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
    }
}
