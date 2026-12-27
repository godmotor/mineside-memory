import Foundation

/// 确定性兼底分类器：**纯函数**吃一段（已剥离标注的）助手回复，吐一个 mood。
///
/// ## 口径（写给后面接手的人）
///
/// · 输入是**助手回复的可见文本**，不是用户那句话。需求 §2.2 交互 2 的验收标准写的是
///   「给定一组能明确诱发情绪的输入…角色表情按预期变化」——但表情挂的是**角色自己的回应**
///   （用户夸它、它开心才对；用户骂它、它难过才对），所以判定必须落在模型的输出上。
///   ⚠️ 代价如实写在这里：**这只测到"回复的情绪色彩"，测不到"它有没有听懂"**。
/// · 三个信号：**词表**（加权、每条最多计 2 次）、**标点**（感叹/波浪号偏 happy，省略号偏 sleepy）、
///   **长度**（长回复 +0.5 sleepy：说多了犯困，是演出倾向不是语言学结论）。
/// · 最高分 < `minScore` → `neutral`（不硬凑）。同分按 `tieBreakOrder` 固定先后。
/// · **禁随机、禁时间**：不碰 `Date`、不碰 `randomElement`/`Set` 遍历顺序。
///   求和前对词表按 key 排序——Swift 字典的哈希种子**每次进程启动都不同**，
///   不排序的话浮点求和顺序会变，"同一输入同输出"就成了运气。
///
/// 这个分类器**永不返回** `.thinking`：那是"客户端在等模型吐字"的状态，不是情绪。
enum DeterministicMoodClassifier {

    enum Thresholds {
        /// 判为非 neutral 的最低分。低于它一律 neutral——宁可不动表情，也不乱动。
        static let minScore = 1.5
        /// 同一个词最多计几次（防止一句话复读把分数拉爆）
        static let termOccurrenceCap = 2
        /// 感叹号/波浪号：偏 happy（热情的语气）
        static let warmPunctuation: Set<Swift.Character> = ["！", "!", "～", "~"]
        static let warmPunctuationWeight = 0.25
        static let warmPunctuationCap = 1.0
        /// 省略号：偏 sleepy（拖沓、含糊）
        static let ellipsisTokens = ["…", "..."]
        static let ellipsisWeight = 0.25
        static let ellipsisCap = 1.0
        /// 长回复偏 sleepy 的门槛与权重
        static let longReplyThreshold = 90
        static let longReplySleepyWeight = 0.5
        /// 同分时的固定先后（与字典顺序无关 → 可复现）
        static let tieBreakOrder: [EmotionMood] = [.happy, .sad, .sleepy]
    }

    // MARK: - 词表

    /// 词 → 权重。权重只有 1.0 / 1.5 / 2.0 三档：
    /// 1.0 = 有信号，1.5 = 明显，2.0 = 几乎单独就能定性。**没有 0.5 档**——
    /// 半档词等于噪声，会让阈值失去意义。
    static let lexicon: [EmotionMood: [String: Double]] = [
        .happy: [
            "谢谢": 1.5, "太好了": 2.0, "开心": 2.0, "高兴": 2.0, "好棒": 1.5, "真棒": 1.5,
            "厉害": 1.0, "喜欢你": 2.0, "夸": 1.0, "嘿嘿": 1.0, "哈哈": 1.0, "嘻嘻": 1.0,
            "哇": 1.0, "耶": 1.0, "可爱": 1.0, "温柔": 1.0, "荣幸": 1.0,
            // 久别重逢那一路的暖意
            "想你": 1.0, "欢迎": 1.0, "等你": 1.0, "回来": 1.0,
        ],
        .sad: [
            "对不起": 2.0, "抱歉": 1.5, "难过": 2.0, "伤心": 2.0, "失落": 1.5, "遗憾": 1.5,
            "心疼": 1.5, "委屈": 1.5, "呜呜": 1.5, "是我不好": 1.5, "我错了": 1.5,
            "别生气": 1.0, "惹你": 1.0, "唉": 1.0, "可惜": 1.0,
        ],
        .sleepy: [
            "困": 2.0, "打哈欠": 2.0, "瞌睡": 2.0, "犯困": 2.0, "睡": 1.5, "晚安": 1.5,
            "没精神": 1.5, "迷迷糊糊": 1.5, "眼皮": 1.5, "好累": 1.5, "懒": 1.0, "歇会儿": 1.0,
            "zzz": 2.0,
        ],
    ]

    // MARK: - 判定

    static func classify(_ text: String) -> EmotionMood {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .neutral }

        var score: [EmotionMood: Double] = [:]
        for mood in Thresholds.tieBreakOrder {
            var s = 0.0
            // sorted：见类型头的"禁随机"那条——字典顺序不稳定，排序后才谈得上可复现
            for (term, weight) in (lexicon[mood] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let hits = min(Thresholds.termOccurrenceCap, occurrences(of: term, in: t))
                s += Double(hits) * weight
            }
            score[mood] = s
        }

        let warmCount = t.filter { Thresholds.warmPunctuation.contains($0) }.count
        score[.happy, default: 0] += min(Thresholds.warmPunctuationCap,
                                         Double(warmCount) * Thresholds.warmPunctuationWeight)
        score[.sleepy, default: 0] += min(Thresholds.ellipsisCap,
                                          Double(ellipsisCount(t)) * Thresholds.ellipsisWeight)
        if t.count >= Thresholds.longReplyThreshold {
            score[.sleepy, default: 0] += Thresholds.longReplySleepyWeight
        }

        var best: (mood: EmotionMood, score: Double)?
        for mood in Thresholds.tieBreakOrder {
            let s = score[mood] ?? 0
            if best == nil || s > best!.score { best = (mood, s) }
        }
        guard let best, best.score >= Thresholds.minScore else { return .neutral }
        return best.mood
    }

    /// 非重叠出现次数
    static func occurrences(of needle: String, in text: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = text.startIndex
        while let r = text.range(of: needle, range: start..<text.endIndex) {
            count += 1
            start = r.upperBound
        }
        return count
    }

    static func ellipsisCount(_ text: String) -> Int {
        Thresholds.ellipsisTokens.reduce(0) { $0 + occurrences(of: $1, in: text) }
    }
}
