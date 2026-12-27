import Foundation

/// 把 `[[mood:…]]` 标注从**流式分片**里剥出来：吐给调用方的永远是可见文本。
///
/// ## 为什么不是"拼完了再 replace"
///
/// 字幕是**逐片**画到屏幕上的（`ChatViewModel` 每收到一个 chunk 就写进 messages），
/// 所以剥离必须发生在**写进去之前**。而 token 会被网络分片切开
/// （`"[[moo"` / `"d:ha"` / `"ppy]]"` 是常态），所以剥离器必须能**挂起**——
/// 一片里如果只有半截 token，那半截既不能吐出去（会闪一下 `[[moo`），也不能丢
/// （丢了就永远拼不回来）。本类型的 `pending` 缓冲就是干这个的。
///
/// ## 剥离 vs 采信是两件事
///
/// · **剥离**：任何位置、任何分片里成形的 `[[mood:…]]` 一律不展示（正文里再出现也不给用户看，
///   免得模型把协议写进回复就漏到字幕上）。
/// · **采信**：只有**开头**那一个有效值才算"模型标注的情绪"（`MoodContract.headOnly`）。
///   正文里的、值非法的（`[[mood:angry]]`）、形状坏掉的（`[[moods:…]]`、半截）一律只剥不采信，
///   由 `EmotionPipeline` 交给确定性分类器兜底。
///
/// ⚠️ 下面一律写 `Swift.Character`：本模块里有一个自己的 `Character` 模型类型
/// （`AppModels/Character.swift`），它会盖住标准库的 `Character`——裸写 `[Character]`
/// 会悄悄变成"角色数组"。这不是风格问题，是编不编得过的问题。
struct MoodAnnotationStripper {

    /// 还没决定去留的尾巴（可能是半个 token，也可能是"像 token 的开头"）
    private var pending: [Swift.Character] = []
    /// 已经吐出去的可见文本（判"还在不在开头"用）
    private var emitted: String = ""
    /// 开头那个位置是不是已经被一个 mood 形态的片段占掉了（无论它合法与否）
    private var headClaimed = false

    /// 采信到的首行标注；nil = 没有 / 非法 / 还没到
    private(set) var annotatedMood: EmotionMood?

    /// 喂一个流式分片，返回**此刻就能安全展示**的可见文本（可能为空）。
    mutating func ingest(_ chunk: String) -> String {
        pending.append(contentsOf: chunk)
        return drain(final: false)
    }

    /// 流结束：把 `pending` 里压着的尾巴全部交出来（不再有后续分片来补全了）。
    mutating func finish() -> String {
        drain(final: true)
    }

    // MARK: - 扫描

    private enum Scan {
        /// 这个 `[` 不是标注，按普通字符出去
        case notMoodLike
        /// 吃到一个 mood 形态的片段：`end` 是消费到的位置，`value` 是解析出的值（nil = 非法/没解析出来）
        case consumed(end: Int, value: String?)
        /// 缓冲区不够，等下一片再决定
        case needMore
    }

    private mutating func drain(final: Bool) -> String {
        var out: [Swift.Character] = []
        /// 到目前为止"可见正文"的样子（含本次已决定要吐的部分）——判开头用
        var visible = emitted
        var i = 0
        let chars = pending

        while i < chars.count {
            guard chars[i] == "[" else {
                out.append(chars[i]); visible.append(chars[i]); i += 1; continue
            }
            switch scan(chars, from: i, final: final) {
            case .notMoodLike:
                out.append(chars[i]); visible.append(chars[i]); i += 1
            case .needMore:
                pending = Array(chars[i...])
                emitted = visible
                return String(out)
            case let .consumed(end, value):
                // 开头被"占位"：一个非法标注也算占位——「首行写了但写错了」不该再往正文里找补。
                let atHead = !headClaimed && Self.headIsOpen(visible)
                if atHead { headClaimed = true }
                if atHead || !MoodContract.headOnly,
                   let mood = value.flatMap(MoodContract.mood(fromValue:)) {
                    annotatedMood = annotatedMood ?? mood
                }
                // 首行标注后面跟的那个换行也一并吃掉，否则字幕第一行会空一格
                var e = end
                if atHead {
                    while e < chars.count, chars[e] == " " || chars[e] == "\t" { e += 1 }
                    if e < chars.count, chars[e] == "\n" { e += 1 }
                }
                i = e
            }
        }

        pending = []
        emitted = visible
        return String(out)
    }

    /// 从 `i` 开始看：这里是不是一个 `[[mood:…]]` 片段？
    private func scan(_ chars: [Swift.Character], from i: Int, final: Bool) -> Scan {
        // `[[`
        guard i + 1 < chars.count else {
            // 孤零零一个 `[`：流结束了就是个普通字符；没结束可能是 `[[` 的前半 → 等
            return final ? .notMoodLike : .needMore
        }
        guard chars[i] == "[", chars[i + 1] == "[" else { return .notMoodLike }

        var j = i + 2
        // `[[` 与键名之间允许空格/制表符（但不允许换行——换行了就不是标注）
        j = skipSpaces(chars, j)

        // 键名 `mood`：逐字匹配；只匹配到一半 → 等下一片
        let key: [Swift.Character] = ["m", "o", "o", "d"]
        for k in key {
            guard j < chars.count else { return final ? .consumed(end: chars.count, value: nil) : .needMore }
            guard lower(chars[j]) == k else { return .notMoodLike }
            j += 1
        }

        // 键名之后先吃掉可能的续写字母（`[[moods:…]]`、`[[moodness]]` 这类拼错的）
        var keyWordEnd = j
        while keyWordEnd < chars.count, isLetter(chars[keyWordEnd]) { keyWordEnd += 1 }
        if keyWordEnd >= chars.count, !final { return .needMore }
        let keyIsExact = keyWordEnd == j
        j = skipSpaces(chars, keyWordEnd)

        // 值
        var valueStart: Int? = nil
        if j < chars.count, chars[j] == ":" {
            j = skipSpaces(chars, j + 1)
            valueStart = j
            while j < chars.count, isLetter(chars[j]) || chars[j] == "_" { j += 1 }
        } else if j >= chars.count, !final {
            return .needMore
        }

        // 尾巴：空格 + `]]`
        j = skipSpaces(chars, j)
        if j >= chars.count, !final { return .needMore }

        var end = j
        var closed = false
        if j + 1 < chars.count, chars[j] == "]", chars[j + 1] == "]" {
            end = j + 2
            closed = true
        } else if j < chars.count, chars[j] == "]" {
            end = j + 1                 // 半截（只有一个 `]`）→ 剥掉，但不采信
        } else if j >= chars.count, !final {
            return .needMore
        }

        // 形状坏了（比如 `[[mood happy]]` 少了冒号）：只要**同一行里**还有 `]]`，
        // 就一路剥到它——坏标注的残余（`happy]]`）同样是用户不该看见的噪声。
        // 行内没有 `]]` 时不越界吞后续正文（那可能真的是用户在聊的句子）。
        if !closed, let close = closingBrackets(chars, from: end) {
            end = close
        }

        // 键名不完整（`[[moods:…]]`）或没闭合 → 只剥不采信
        var value: String? = nil
        if closed, keyIsExact, let vs = valueStart {
            var raw: [Swift.Character] = []
            var k = vs
            while k < chars.count, isLetter(chars[k]) || chars[k] == "_" { raw.append(chars[k]); k += 1 }
            value = raw.isEmpty ? nil : String(raw)
        }
        return .consumed(end: end, value: value)
    }

    // MARK: - 小工具

    /// 「还没吐出过任何可见正文」= 标注可以算在开头。
    /// 记忆路径的输出外面裹着 `<reply>`（部署格式，见 `MemoryPrompt.renderInput`），
    /// 那个标签不算正文——不然标注永远落在"第二个位置"，白白丢掉采信资格。
    static func headIsOpen(_ visible: String) -> Bool {
        var s = Substring(visible)
        s = s.drop { $0.isWhitespace }
        for tag in MoodContract.leadingIgnorableTags where s.hasPrefix(tag) {
            s = s.dropFirst(tag.count)
            s = s.drop { $0.isWhitespace }
        }
        return s.isEmpty
    }

    /// 从 `from` 起、在**同一行内**找 `]]`，返回闭合之后的位置；找不到/还没到 → nil。
    /// 只在收尾（final）时也允许找不到（那就剥到这儿为止）。
    private func closingBrackets(_ chars: [Swift.Character], from: Int) -> Int? {
        var k = from
        while k + 1 < chars.count {
            if chars[k] == "\n" { return nil }
            if chars[k] == "]", chars[k + 1] == "]" { return k + 2 }
            k += 1
        }
        return nil
    }

    /// 跳过空格/制表符。宽容量由 `MoodContract.allowsSpaceAroundColon` 决定（写成常量是为了
    /// 让验收台能断言"解析到底放宽到什么程度"，而不是靠读代码猜）。
    private func skipSpaces(_ chars: [Swift.Character], _ from: Int) -> Int {
        guard MoodContract.allowsSpaceAroundColon else { return from }
        var k = from
        while k < chars.count, chars[k] == " " || chars[k] == "\t" { k += 1 }
        return k
    }

    private func lower(_ c: Swift.Character) -> Swift.Character {
        let s = String(c).lowercased()
        return s.count == 1 ? s.first! : c
    }

    /// 只认 ASCII 字母（键名与值都是 ASCII 契约）。用 scalar 判，避免 `Character` 与字符串字面量
    /// 比较时落到 `StringProtocol` 的重载上（那边要求 Character 自己符合 StringProtocol，编不过）。
    private func isLetter(_ c: Swift.Character) -> Bool {
        guard c.unicodeScalars.count == 1, let s = c.unicodeScalars.first else { return false }
        return (s.value >= 97 && s.value <= 122) || (s.value >= 65 && s.value <= 90)
    }
}
