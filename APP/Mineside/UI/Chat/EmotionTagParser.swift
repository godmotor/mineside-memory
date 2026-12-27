//
//  EmotionTagParser.swift
//  Mineside/Views/Chat
//
//  把一条回复里的 `[情绪]` 标签切成片段。
//
//  「她说：[愉悦]好呀[好奇]你说的是哪家？」
//    → [(愉悦, 好呀), (好奇, 你说的是哪家？)]，显示文字 = 「好呀你说的是哪家？」
//
//  只认情绪表里的词。`[图片]`、`[1]` 这类方括号是正文，原样留着 ——
//  误吞一个方括号，用户就看不到那几个字了，而且没有任何报错。
//
//  只用 Foundation：ChatViewModel（State 层）也要用它在本机 TTS 退路上去掉标签，
//  只编 State 的验收台不能因为它拖进 SwiftUI。
//

import Foundation

enum EmotionTagParser {

    struct Segment: Equatable, Sendable {
        /// nil = 第一个标签之前没标的那段，嘴用自己当前的情绪
        let emotion: String?
        let text: String
    }

    /// 嘴认识的情绪标签 → 规范名。
    /// 规范名必须是 `EmotionVoiceMap.labelToBucket` 的键（那张表在 Research 层，这里看不见它，
    /// 所以抄一份；`APP/Tests/ChatEmotionTags` 会逐个对照，表一改就红）。
    static let canonical: [String: String] = [
        "平静": "平静", "愉悦": "愉悦", "好奇": "好奇", "厌恶": "厌恶",
        "兴奋": "兴奋", "低落": "低落", "悲伤": "悲伤", "惊恐": "惊恐",
        // 口语别名：模型和人手写时更常用这些
        "开心": "愉悦", "高兴": "愉悦", "笑": "愉悦",
        "难过": "悲伤", "伤心": "悲伤", "哭": "悲伤",
        "生气": "厌恶", "嫌弃": "厌恶",
        "害怕": "惊恐", "惊讶": "惊恐",
        "疑惑": "好奇",
    ]

    /// 切片段。没有任何情绪标签时返回一段 emotion=nil 的全文。
    static func parse(_ raw: String) -> [Segment] {
        var out: [Segment] = []
        var emotion: String?
        var buffer = ""

        func flush() {
            if !buffer.isEmpty { out.append(Segment(emotion: emotion, text: buffer)) }
            buffer = ""
        }

        var i = raw.startIndex
        while i < raw.endIndex {
            if raw[i] == "[",
               let close = raw[i...].firstIndex(of: "]"),
               raw.distance(from: i, to: close) <= 5,
               let label = canonical[String(raw[raw.index(after: i)..<close])] {
                flush()
                emotion = label
                i = raw.index(after: close)
                continue
            }
            buffer.append(raw[i])
            i = raw.index(after: i)
        }
        flush()

        // 同一情绪连着的两段并成一段（「[愉悦]好[愉悦]呀」不该算两段）；
        // 只有空白的段并进前一段 —— 嘴会把空白段丢掉，留着它，段号就和起播时刻对不上了。
        var merged: [Segment] = []
        for s in out {
            let blank = s.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if blank, merged.isEmpty { continue }
            if let last = merged.last, last.emotion == s.emotion || blank {
                merged[merged.count - 1] = Segment(emotion: last.emotion, text: last.text + s.text)
            } else {
                merged.append(s)
            }
        }
        return merged
    }

    /// 去掉标签后的显示文字。
    static func displayText(_ raw: String) -> String {
        parse(raw).map(\.text).joined()
    }

    /// 这条回复里有没有情绪标签。
    static func hasTags(_ raw: String) -> Bool {
        parse(raw).contains { $0.emotion != nil }
    }

    /// 播放到 `time` 秒时该亮第几段。`starts` 与片段一一对应（嘴给的起播时刻）。
    static func activeIndex(at time: Double, starts: [Double]) -> Int? {
        guard !starts.isEmpty else { return nil }
        var idx = 0
        for (k, s) in starts.enumerated() where time >= s { idx = k }
        return idx
    }
}
