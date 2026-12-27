import Darwin
import Foundation

// Minimal compile-time collaborators for exercising the production EventExtractor
// without opening a database or loading the full app.
final class MemoryTaxonomy {
    struct Slot {
        let sid: String
        let label: String
        let domain: String
        let aid: String
        let oid: String
        let qualifier: String
    }

    static let shared: MemoryTaxonomy? = nil
    let labelOf: [String: String] = [:]
    let objectsByLabel: [String: [String]] = [:]

    func slot(_ sid: String) -> Slot? { nil }
    func lookup(aid: String, oid: String, qualifier: String = "base") -> String? { nil }
    func longestLabel(in text: String) -> String? { nil }
    func object(ofValue value: String) -> String? { nil }
    func valueHits(in text: String) -> [(value: String, oid: String)] { [] }
}

final class MemoryStore {
    struct Event {
        let eid: String
        let at: String
        let actor: String
        let text: String
        let sourceTurn: Int
        let kind: String
        let embedding: Data?
    }
}

@main
struct EventExtractionHarness {
    static func main() {
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            if !condition { failures.append(label) }
        }

        // LoCoMo conv-30 D10:1, a 313-character turn with an extractable
        // Yesterday event in its middle sentence.
        let longTurn = "Hi Gina! I just wanted to fill you in on my business. Yesterday, I went to a fair to show off my studio, it was both stressful and great! I got some possible leads, so that was awesome. But overall, I've learned that this biz is no cakewalk and having confidence in yourself is important for making it successful!"
        check(longTurn.count > 240, "fixture exceeds the legacy whole-turn limit")
        let longEvent = EventExtractor.extract(longTurn, speaker: .user,
                                               at: "2023-06-21 14:15", sourceTurn: 177)
        check(longEvent?.text.contains("Yesterday, I went to a fair") == true,
              "long turn keeps its dated event sentence")
        check(longEvent?.kind == "yesterday", "long-turn event retains its time anchor")
        check(longEvent?.sourceTurn == 177, "long-turn event retains its source turn")

        let mixed = "Did you hear about my trip yesterday? Last week I visited the museum with my sister."
        let mixedEvent = EventExtractor.extract(mixed, speaker: .user,
                                                at: "2023-06-21 14:15", sourceTurn: 178)
        check(mixedEvent?.text.contains("Last week I visited the museum") == true,
              "question clause is skipped while later declarative event is kept")

        check(EventExtractor.extract("Did I visit the museum yesterday?", speaker: .user,
                                     at: "2023-06-21 14:15", sourceTurn: 179) == nil,
              "question-only text does not create an event")
        check(EventExtractor.extract("The weekend was busy and the story is good.", speaker: .user,
                                     at: "2023-06-21 14:15", sourceTurn: 180) == nil,
              "weak date cue and lexical substring do not create an event")

        let exactLimit = "Yesterday I visited a museum"
            + String(repeating: "x", count: 240 - "Yesterday I visited a museum".count)
        let overLimit = exactLimit + "x"
        check(exactLimit.count == 240, "boundary fixture is exactly 240 characters")
        check(EventExtractor.extract(exactLimit, speaker: .user, at: "2023-06-21 14:15",
                                     sourceTurn: 181) != nil,
              "240-character event sentence remains eligible")
        check(overLimit.count == 241, "oversized sentence fixture exceeds the sentence limit")
        check(EventExtractor.extract(overLimit, speaker: .user, at: "2023-06-21 14:15",
                                     sourceTurn: 182) == nil,
              "single event sentence above 240 characters is rejected")

        // ---- 主体/动作/客体/条件四要素门控 ----
        let vague = "最近发生了一件让我很兴奋的事。"
        var vaguePending: EventExtractor.Pending?
        if case let .pending(p) = EventExtractor.extractWithStatus(
            vague, speaker: .assistant, at: "2023-06-21 14:15", sourceTurn: 183) {
            vaguePending = p
        }
        check(vaguePending != nil, "低信息量事件进入等待窗口而不是直接入库")
        check(vaguePending?.missing.contains("object") == true, "空泛事件缺具体客体")
        check(vaguePending?.missing.contains("action") == true, "空泛事件缺动作性动词")
        check(EventExtractor.extract(vague, speaker: .assistant,
                                     at: "2023-06-21 14:15", sourceTurn: 183) == nil,
              "等待窗口候选不通过 extract 直接落库")

        let concreteFrame = EventExtractor.grammarFrame(in: "昨天我去城西那家旧书店。",
                                                        speaker: .user, anchor: "昨天").frame
        check(concreteFrame?.subject == "我", "具体经历抽出主体")
        check(concreteFrame?.action == "去", "具体经历抽出动作")
        check(concreteFrame?.object.contains("旧书店") == true, "具体经历抽出客体")
        check(concreteFrame?.condition.contains("昨天") == true, "具体经历抽出条件")

        if let pending = vaguePending {
            let merged = EventExtractor.completePending(pending, with: "是慈善篮球比赛。",
                                                         speaker: .assistant,
                                                         at: "2023-06-21 14:15", sourceTurn: 184)
            check(merged?.text.contains("慈善篮球比赛") == true, "后续轮次补全等待事件")
            check(merged?.kind == "最近", "补全后保留原时间锚")
            check(EventExtractor.completePending(pending, with: "天气挺好的。",
                                                 speaker: .assistant,
                                                 at: "2023-06-21 14:15", sourceTurn: 184) == nil,
                  "无关寒暄不会误补等待事件")
        }

        // ---- 两类例外：永恒事件免条件、自足动作免客体 ----
        let dailyFrame = EventExtractor.grammarFrame(in: "我每天跑步。", speaker: .user).frame
        check(dailyFrame != nil, "永恒/习惯事件不需要显式时间条件")
        check(EventExtractor.extract("我每天跑步。", speaker: .user,
                                     at: "2023-06-21 14:15", sourceTurn: 185)?.kind == "",
              "无时间锚的永恒事件仍可入库")
        let showerFrame = EventExtractor.grammarFrame(in: "我洗完澡了。", speaker: .user).frame
        check(showerFrame != nil && showerFrame?.object == "（无）", "不及物自足动作不需要客体")
        check(EventExtractor.extract("我洗完澡了。", speaker: .user,
                                     at: "2023-06-21 14:15", sourceTurn: 186) != nil,
              "洗完澡这类自足事件可入库")
        check(EventExtractor.extract("我住在上海。", speaker: .user,
                                     at: "2023-06-21 14:15", sourceTurn: 187) != nil,
              "永恒状态事件可入库")

        let totalChecks = 27
        if failures.isEmpty {
            print("EVENT_EXTRACTION_PASS checks=\(totalChecks)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("EVENT_EXTRACTION_FAIL checks=\(totalChecks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
    }
}
