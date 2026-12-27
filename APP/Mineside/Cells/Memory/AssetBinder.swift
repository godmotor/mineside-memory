import Foundation

/// 图片↔文字绑定（`DevelopTools/rag/memory/asset_binding.py` 的 Swift 镜像）。
///
/// 唯一职责：把「消息 + N 个附件」变成**结构化检索键**，供落库与检索使用。
///
///     检索键 = entity（谁的） + topic（关于什么） + modality（什么形态）
///     「看看我的狗怎么样【图】」→ 用户的狗【图片】
///
/// 两条铁律（与 Python 参考实现一致，改动必须两边同步，`eval/binding_scenarios.py` 会同时测）：
///   1. **灌入侧与检索侧同构**——同一条主体解析规则，否则「小林的狗的照片」搜不到自己灌的图；
///   2. **不确定就追问**（`needsClarify`）——不猜主体写进记忆，与召回域「不许编造」同一原则。
enum AssetBinder {

    static let defaultPets = ["咪咪", "豆豆", "团子"]
    static let defaultPersons = ["妈妈", "爸爸", "姐姐", "弟弟", "外婆", "小林", "阿哲", "老周", "果果", "玖玖"]

    static let topicLexicon: [String: [String]] = [
        "宠物": ["狗", "狗狗", "小狗", "汪", "猫", "猫咪", "主子", "宠物", "毛孩子", "崽"],
        "人物": ["自拍", "合照", "照片里的我", "长什么样", "样子", "本人", "你长什么样"],
        "风景": ["风景", "景色", "天空", "云", "海", "山", "日落", "晚霞", "街景",
                 "天气", "晴天", "蓝天", "阳光", "下雨", "下雪"],
        "食物": ["饭", "菜", "吃的", "外卖", "火锅", "蛋糕", "面", "早饭", "午饭", "晚饭", "夜宵"],
        "屏幕截图": ["截图", "界面", "报错", "代码", "聊天记录"],
        "手作": ["画的", "涂鸦", "手写", "手工", "笔记"],
        "穿搭": ["穿搭", "衣服", "鞋子", "包包", "今天穿"],
        "日常": ["日常", "随手拍", "记录"],
    ]
    static let modalityMarkers: [(String, [String])] = [
        ("图片", ["【图片】", "[图片]", "【图】", "图片", "照片", "拍了张", "发张图"]),
        ("语音", ["【语音】", "[语音]", "语音", "发条语音"]),
        ("视频", ["【视频】", "[视频]", "视频", "录了段"]),
    ]
    static let hypothetical = ["要是", "如果", "假如", "我也想", "我也想有", "羡慕"]
    static let negation = ["不是我", "不是我家", "别人家的", "网图", "网上的图", "表情包", "不是我的"]
    static let selfRefHe = ["它", "他", "她", "这只", "那只", "这小家伙", "这家伙"]
    /// 用户把图指向 Selen 本人（第二人称自指）：这是你吗 / 你的照片 / 你自己
    static let selfYou = ["你自己", "你的照片", "你的图", "你的样子", "这是你", "你吗", "你长什么样", "本人"]
    static let assistantSpeakers: Set<String> = ["selen", "assistant", "助手"]
    static let kinshipAlias: [String: String] = ["姐": "姐姐", "妈": "妈妈", "爸": "爸爸", "哥": "哥哥",
                                                 "弟": "弟弟", "妹": "妹妹", "姨": "小姨", "舅": "舅舅",
                                                 "姥": "姥姥", "爷": "爷爷"]

    struct Turn { var speaker: String; var text: String = ""; var entity: String? = nil }

    struct Binding {
        var entity: String
        var entityLabel: String
        var topic: String
        var topicTerms: [String]
        var modality: String
        var assetIndex: Int
        var confidence: Double
        var needsClarify: Bool = false
        var clarifyQuestion: String = ""
        var bindFact: String? = nil
        var keys: [String] = []

        var key: String { "\(entityLabel)【\(modality)】" }
        var indexLine: String {
            (["", entityLabel, entity, topic] + topicTerms.prefix(4) + ["【\(modality)】"]).joined(separator: " ")
        }
    }

    // MARK: - 解析辅助

    private static func findEntity(_ text: String, pets: [String], persons: [String]) -> (String, String, String)? {
        for p in persons where text.contains(p) { return ("person:\(p)", p, "person") }
        for p in pets where text.contains(p) { return ("pet:\(p)", p, "pet") }
        return nil
    }

    /// 领属结构：我朋友小林的狗 / 我姐的猫 / 我家的狗
    private static func possessiveEntity(_ text: String, persons: [String]) -> (String, String, String)? {
        let pattern = "我(?:朋友|同事|同学|表弟|表妹|闺蜜)?([\\u4e00-\\u9fa5]{1,4}?)(?:家|养的)?的(狗|狗狗|猫|猫咪|宠物|毛孩子)"
        if let re = try? NSRegularExpression(pattern: pattern),
           let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text), let r2 = Range(m.range(at: 2), in: text) {
            let raw = String(text[r1])
            let who = kinshipAlias[raw] ?? raw
            if persons.contains(who) || kinshipAlias[raw] != nil {
                let animal = String(text[r2])
                return ("person:\(who)家的\(animal)", "\(who)家的\(animal)", "person_pet")
            }
        }
        if text.range(of: "我(家|养的|自己的)?的?(狗|狗狗|猫|猫咪|宠物|毛孩子)", options: .regularExpression) != nil {
            return ("", "", "self_pet")
        }
        return nil
    }

    /// 固定遍历顺序（Swift Dictionary 顺序随机，多主题命中时会不确定）
    static let topicOrder = ["宠物", "人物", "风景", "食物", "屏幕截图", "手作", "穿搭", "日常"]

    private static func topicOf(_ text: String) -> (String, [String]) {
        for topic in topicOrder {
            guard let words = topicLexicon[topic] else { continue }
            let hit = words.filter { text.contains($0) }
            if !hit.isEmpty { return (topic, hit + Array(words.prefix(3))) }
        }
        return ("", [])
    }

    private static func modalityOf(_ text: String, nImages: Int) -> String {
        if nImages > 0 {
            for (mod, marks) in modalityMarkers where mod == "图片" || marks.contains(where: { text.contains($0) }) {
                return "图片"
            }
        }
        for (mod, marks) in modalityMarkers where marks.contains(where: { text.contains($0) }) { return mod }
        return nImages > 0 ? "图片" : "文本"
    }

    /// 按出现顺序收集主体名（多图与多主体一一对应）
    private static func orderedEntities(_ text: String, pets: [String], persons: [String]) -> [(String, String)] {
        var out: [(Int, String, String)] = []
        for p in pets {
            var search = text.startIndex
            while let r = text.range(of: p, range: search..<text.endIndex) {
                out.append((text.distance(from: text.startIndex, to: r.lowerBound), "pet:\(p)", p))
                search = r.upperBound
            }
        }
        for p in persons {
            var search = text.startIndex
            while let r = text.range(of: p, range: search..<text.endIndex) {
                out.append((text.distance(from: text.startIndex, to: r.lowerBound),
                            "person:\(p)家的宠物", "\(p)家的宠物"))
                search = r.upperBound
            }
        }
        return out.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
    }

    // MARK: - 绑定

    static func bind(text: String, nImages: Int, context: [Turn] = [],
                     speakers: [String]? = nil, pets: [String]? = nil,
                     persons: [String]? = nil) -> [Binding] {
        guard nImages > 0 else { return [] }
        let pets = pets ?? defaultPets
        let persons = persons ?? defaultPersons
        let spk = speakers ?? Array(repeating: "user", count: nImages)

        let modality = modalityOf(text, nImages: nImages)
        var (topic, terms) = topicOf(text)
        var ordered: [(String, String)] = nImages > 1 ? orderedEntities(text, pets: pets, persons: persons) : []
        var explicit = findEntity(text, pets: pets, persons: persons)
        let poss = possessiveEntity(text, persons: persons)
        if let p = poss, p.2 == "person_pet" { explicit = nil }   // 领属他人宠物优先

        let hypotheticalHit = hypothetical.contains { text.contains($0) }
        let negatedHit = negation.contains { text.contains($0) }

        var out: [Binding] = []
        for i in 0..<nImages {
            let speaker = i < spk.count ? spk[i] : "user"
            var entity = "", label = "", conf = 0.6, clarify = false, clarifyQ = ""
            var bindFact: String? = nil

            if selfYou.contains(where: { text.contains($0) }), !assistantSpeakers.contains(speaker) {
                entity = "selen"; label = "Selen"; conf = 0.85
            } else if assistantSpeakers.contains(speaker) {
                entity = "selen"; label = "Selen"; conf = 0.9
                if text.contains("画的") && topic.isEmpty { topic = "手作" }
            } else if nImages > 1 && ordered.count > i {
                entity = ordered[i].0; label = ordered[i].1; conf = 0.85
            } else if let p = poss, p.2 == "person_pet" {
                entity = p.0; label = p.1; conf = 0.85
            } else if let e = explicit, e.2 == "pet" {
                entity = e.0; label = e.1; conf = 0.95
            } else if let e = explicit, e.2 == "person" {
                entity = "person:\(e.1)"; label = e.1; conf = 0.75
            } else if let p = poss, p.2 == "self_pet" {
                entity = "pet:用户家的狗"; label = "用户的狗"; conf = 0.8
                clarify = true; clarifyQ = "这只狗叫什么名字？我记下来以后就好找了。"
            } else {
                let last = context.reversed().compactMap { $0.entity }.first
                if let last, selfRefHe.contains(where: { text.contains($0) }) {
                    entity = last; label = String(last.split(separator: ":").last ?? ""); conf = 0.7
                } else {
                    entity = "user"; label = "用户"; conf = 0.5
                }
            }

            // 防误绑：假设 / 否定 / 网图
            if (hypotheticalHit || negatedHit), entity.hasPrefix("pet:") || (entity == "user" && text.contains("狗")) {
                entity = "user"; label = "用户"; conf = min(conf, 0.35)
                clarify = true; clarifyQ = "这张是网图/别人家的吧？我就不记成你家的宠物了。"
            }

            // 主题继承
            if topic.isEmpty || topic == "日常" {
                if entity.hasPrefix("pet:") { topic = "宠物" }
                else if entity.hasPrefix("person:") && entity.contains("宠物") { topic = "宠物" }
                else if entity == "selen" && text.contains("画") { topic = "手作" }
                else if entity == "selen" { topic = "人物" }
            }
            let finalTopic = topic.isEmpty ? "日常" : topic
            let finalTerms = terms.isEmpty ? Array((topicLexicon[finalTopic] ?? []).prefix(3)) : terms

            // 事实双绑
            if entity.hasPrefix("pet:") {
                if text.range(of: "(吃|喝|睡|玩|乖|闹|洗澡|剪指甲)", options: .regularExpression) != nil {
                    bindFact = "\(entity).行为"
                } else if text.range(of: "(几岁|多大|生日)", options: .regularExpression) != nil {
                    bindFact = "\(entity).年龄"
                }
            }

            var b = Binding(entity: entity, entityLabel: label, topic: finalTopic,
                            topicTerms: finalTerms, modality: modality, assetIndex: i,
                            confidence: (conf * 100).rounded() / 100,
                            needsClarify: clarify, clarifyQuestion: clarifyQ, bindFact: bindFact)
            b.keys = [b.key]
            out.append(b)
        }
        return out
    }

    // MARK: - 检索侧解析（与灌入侧同构）

    struct ParsedQuery {
        var entity: String?
        var topic: String
        var topicTerms: [String]
        var modality: String?
        var temporal: String?
    }

    static func resolveQuery(_ query: String, context: [Turn] = [],
                             pets: [String]? = nil, persons: [String]? = nil) -> ParsedQuery {
        let pets = pets ?? defaultPets
        let persons = persons ?? defaultPersons
        let explicit = findEntity(query, pets: pets, persons: persons)
        let (topic, terms) = topicOf(query)
        let modality = query.range(of: "照片|图片|图|拍的", options: .regularExpression) != nil ? "图片" : nil
        var entity: String? = nil

        let pattern = "([\\u4e00-\\u9fa5]{2,4})(?:家)?的(狗|狗狗|猫|猫咪|宠物|毛孩子)"
        if let re = try? NSRegularExpression(pattern: pattern),
           let m = re.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
           let r1 = Range(m.range(at: 1), in: query), let r2 = Range(m.range(at: 2), in: query) {
            let raw = String(query[r1])
            let who = kinshipAlias[raw] ?? raw
            if persons.contains(who) { entity = "person:\(who)家的\(String(query[r2]))" }
        }
        if entity == nil, let e = explicit { entity = e.0 }
        if entity == nil, query.range(of: "我(家|养的)?的?(狗|猫|宠物|毛孩子)", options: .regularExpression) != nil {
            entity = "pet:用户家的狗"
        }
        if entity == nil, query.contains("我家") || query.contains("我的") { entity = "user" }
        if entity == nil, query.range(of: "你自己|你的照片|你的图|你的样子|这是你|你长什么样", options: .regularExpression) != nil {
            entity = "selen"
        }
        if entity == nil, query.range(of: "你(画|做|发)的", options: .regularExpression) != nil { entity = "selen" }

        // 兜底：问「（某人）的照片」但没给主题时，主题按「人物」计
        var topicFinal = topic
        if topicFinal.isEmpty, modality == "图片", let e = entity,
           e == "selen" || e == "user" || e.hasPrefix("person:") { topicFinal = "人物" }
        var temporal: String? = nil
        if query.contains("昨天") || query.contains("昨晚") { temporal = "yesterday" }
        else if query.contains("上次") || query.contains("那天") || query.contains("之前") { temporal = "recent_past" }

        return ParsedQuery(entity: entity, topic: topicFinal, topicTerms: terms,
                           modality: modality, temporal: temporal)
    }
}
