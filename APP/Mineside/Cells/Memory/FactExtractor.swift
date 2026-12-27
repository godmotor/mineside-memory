import Foundation

// MARK: - 槽位消解

/// 自然语句 → 闭集内的 sid（拿不到就**弃权**，绝不编造）。
///
/// 移植自 `DevelopTools/rag/ingest/resolve.py`，两条路径按分取高：
///   1. `exact`   —— 闭集标签原样出现在文本里（最长匹配），置信度最高；
///   2. `compose` —— 同一小句里「属性词 × 客体词」组合成 `aid.oid@base` 再**回闭集查表**，
///                   查不到 = 该组合在闭集里非法 → 弃权。
///
/// 组合式消解存在的意义：用户说话几乎不会点名槽位标签。
/// 「我打死不碰苦瓜」全句没有「蔬菜」二字——只做原样匹配的抽取器在这类句子上必然空转。
/// 客体词缺失时还可以靠**值 → 客体**反查（`MemoryTaxonomy.object(ofValue:)`，苦瓜→蔬菜），
/// 这条是本端侧实现相对 Python 参考实现多出来的兜底（Python 侧的值抽取只交给 resolve）。
enum SlotResolver {

    struct Resolution {
        var sid: String?
        var method: String       // exact | compose | none
        var phrase: String       // 命中的原文片段
        var confidence: Double
        var matchedAid: String = ""
        var matchedOid: String = ""
    }

    /// 属性词表：aid → 触发词。由 `taxonomy.ATTRS` 的标签模板泛化而来，只收能唯一定位的说法。
    /// **与 `ingest/resolve.py:ATTR_KEYWORDS` 同源**，增删必须两处同步。
    static let attrKeywords: [(aid: String, keywords: [String])] = [
        ("like_most", ["最喜欢", "最爱吃", "最爱喝", "最爱", "最中意", "首选",
                       "本命", "最馋", "最想吃"]),
        ("like", ["喜欢", "喜爱", "钟爱", "爱吃", "爱喝", "偏好", "爱", "like", "好き"]),
        ("hate_most", ["最讨厌", "最烦", "最恨", "最受不了", "最不喜欢", "最厌恶", "最反感"]),
        ("dislike", ["不太喜欢", "不太爱吃", "不太爱喝", "不喜欢", "不爱吃", "不爱喝", "不爱", "讨厌", "嫌弃", "受不了", "下不了嘴", "厌恶", "反感"]),
        ("often_keep", ["常备", "常驻", "常年囤", "常年", "总囤", "囤", "冰箱里", "冰箱最下层"]),
        ("often_go", ["常去", "常逛", "一般去", "都去"]),
        ("often_listen", ["常听"]),
        ("often_play", ["常玩"]),
        ("often_eat", ["常吃"]),
        ("recent", ["最近喜欢", "最近迷上"]),
        ("childhood", ["小时候", "童年"]),
        ("want", ["一直想要", "想要"]),
        ("recommend", ["最想推荐", "推荐给"]),
        ("regret_buy", ["后悔买"]),
        ("using_now", ["最近在用", "在用"]),
        ("gift_received", ["收到过", "收到的", "收到"]),
        ("gift_give", ["送出去", "送过的", "送过"]),
        ("good_at", ["最擅长", "擅长", "在行", "拿手"]),
        ("bad_at", ["不擅长"]),
        ("ideal", ["理想"]),
        ("new_change", ["最近换"]),
        ("weekend", ["周末"]),
        ("weekday", ["工作日"]),
        ("friend_like", ["朋友喜欢", "朋友爱"]),
        ("family_like", ["家里人喜欢", "爸妈喜欢", "家人喜欢", "家里人", "爸妈", "家人"]),
        ("first_time", ["第一次"]),
        ("memorable", ["最难忘", "难忘", "印象最深", "印象最深刻"]),
        ("pricey", ["最贵"]),
        ("cheap", ["最便宜"]),
        ("secret", ["不想让人知道"]),
        ("proud", ["最拿得出手"]),
        ("daily", ["每天都用", "每天用"]),
        ("rare", ["很少碰", "很少吃"]),
    ]

    /// 客体同义词：常用说法 → oid。**与 `ingest/resolve.py:OBJECT_SYNONYMS` 同源**。
    /// 歧义说法（「皮肤」= 输入法皮肤 / 游戏皮肤）一律不收——收进来会让两条槽位悄悄塌成一条。
    static let objectSynonyms: [String: String] = [
        "蔬菜": "vegetable", "菜": "vegetable", "水果": "fruit", "饮料": "drink",
        "咖啡": "coffee", "奶茶": "milk_tea", "茶": "tea", "酒": "liquor", "果汁": "juice",
        "啤酒": "liquor", "红酒": "liquor", "白酒": "liquor", "鸡尾酒": "liquor",
        "汽水": "soda", "酸奶": "yogurt", "小吃": "snack", "主食": "staple", "汤": "soup",
        "甜点": "dessert", "零食": "snack_food", "泡面": "instant_noodle", "蘸料": "condiment",
        "炖汤料": "soup_ingredient", "早餐": "breakfast", "早饭": "breakfast",
        "夜宵": "late_night", "烧烤": "bbq", "外卖": "takeout", "家常菜": "home_dish",
        "海鲜": "seafood", "乳制品": "dairy", "面包": "bakery",
        // 显式值→客体词见 Python `VALUE_OBJECT_OVERRIDES`，值回查本身由 value_align 承担。
        "苹果": "fruit", "apple": "fruit", "apples": "fruit",
        "りんご": "fruit", "リンゴ": "fruit", "林檎": "fruit",
        "苦瓜": "vegetable", "榴莲": "fruit",
        "街边小吃": "street_food", "餐馆": "restaurant", "饭店": "restaurant",
        "下馆子": "restaurant", "菜系": "cuisine", "干果": "nut", "冰淇淋": "ice_cream",
        "冰品": "ice_cream", "便当": "bento", "下酒菜": "drinking_snack", "粥": "porridge",
        "饺子": "dumpling", "面食": "noodle", "面条": "noodle", "调味料": "spice",
        "蜜饯": "fruit_dry", "火锅底料": "hotpot_base",
        "颜色": "color", "图案": "pattern", "手机壳": "phone_case", "铃声": "ringtone",
        "壁纸": "wallpaper", "输入法皮肤": "app_skin", "枕头": "pillow", "床品": "bedding",
        "台灯": "lamp", "椅子": "chair", "沙发": "sofa", "书桌": "desk", "收纳": "storage",
        "水杯": "cup", "杯子": "cup", "餐具": "tableware", "锅具": "cookware",
        "洗衣液": "laundry_scent", "沐浴露": "body_wash", "洗发水": "shampoo",
        "牙膏": "toothpaste", "毛巾": "towel", "香水": "perfume", "护肤品": "skincare",
        "化妆品": "makeup", "衣服": "clothing", "鞋子": "shoes", "帽子": "hat",
        "袜子": "socks", "眼镜": "glasses", "背包": "backpack", "钱包": "wallet",
        "手表": "watch", "配饰": "accessory", "钥匙挂件": "keychain", "玩偶": "plush",
        "桌面摆件": "desk_decor", "挂画": "wall_art", "雨伞": "umbrella", "文具": "stationery",
        "笔记本": "notebook", "绿植": "plant", "宠物用品": "pet_supply",
        "猫": "pet", "狗": "pet", "猫咪": "pet", "狗狗": "pet",
        "睡前仪式": "ritual", "爱好": "hobby", "收藏品": "collectible", "季节": "season",
        "篮球": "sport", "足球": "sport", "羽毛球": "sport", "乒乓球": "sport", "网球": "sport",
        "排球": "sport", "游泳": "sport", "跑步": "sport", "瑜伽": "sport", "徒步": "sport",
        "爬山": "sport", "骑行": "sport",
        "陶艺": "hobby", "绘画": "hobby", "画画": "hobby", "书法": "hobby", "摄影": "hobby",
        "烘焙": "hobby", "园艺": "hobby", "手工": "hobby", "跳舞": "hobby", "舞蹈": "hobby",
        "健身": "exercise", "钢琴": "instrument", "吉他": "instrument", "小提琴": "instrument",
        "架子鼓": "instrument", "尤克里里": "instrument", "音乐": "genre",
        "电视剧": "tv", "小说": "book", "动画片": "anime",
        "天气": "weather",
        "起床时间": "wake_time", "入睡时间": "sleep_time", "睡觉时间": "sleep_time",
        "午睡": "nap", "通勤方式": "commute", "通勤时长": "commute_duration",
        "锻炼": "exercise", "喝水": "water", "打扫": "cleaning_habit", "清洁": "cleaning_habit",
        "购物": "shopping_habit", "笔记": "note_habit", "记笔记": "note_habit",
        "周末安排": "weekend_plan", "熬夜": "stay_up_reason", "早起": "morning_hack",
        "专注": "focus_way", "手机使用习惯": "phone_habit", "饮食习惯": "diet_habit",
        "随身必带": "pocket_item", "放松": "break_item",
        "家庭成员": "family_member", "家人": "family_member", "亲戚": "relative",
        "老家": "hometown", "家乡": "hometown", "宠物": "pet", "宠物名字": "pet_name",
        "宠物零食": "pet_snack", "童年玩具": "childhood_toy", "家庭传统": "family_tradition",
        "家庭活动": "family_activity",
        "游戏": "game", "游戏模式": "game_mode", "本命角色": "game_char",
        "游戏道具": "game_item", "道具": "game_item", "游戏平台": "game_platform",
        "联机伙伴": "game_buddy", "桌游": "board_game", "游戏配乐": "game_bgm",
        "旅行": "trip", "生日": "birthday", "礼物": "gift", "初次见面": "first_meet",
        "糗事": "embarrassing", "成就": "achievement", "想做的事": "wish",
        "遗憾": "regret", "小确幸": "small_joy", "纪念日": "anniversary",
        "电影": "movie", "剧": "tv", "番剧": "anime", "动漫": "anime", "书": "book", "播客": "podcast",
        "综艺": "variety", "纪录片": "documentary", "歌手": "artist", "歌": "song",
        "音乐类型": "genre", "曲风": "genre", "乐器": "instrument", "漫画": "comic",
        "偶像": "idol", "作家": "writer",
        "城市": "city", "咖啡馆": "cafe", "景点": "scenic", "商场": "mall", "公园": "park",
        "书店": "bookstore", "菜市场": "market", "健身房": "gym", "家附近": "landmark",
        "手机型号": "phone_model", "电脑型号": "laptop_model", "耳机": "headphone",
        "键盘": "keyboard", "鼠标": "mouse", "显示器": "monitor", "品牌": "brand",
        "输入法": "input_method", "常用网站": "website",
    ]

    private static let singleCharSynonyms: Set<String> = Set(objectSynonyms.keys.filter { $0.count == 1 })

    /// 注意：本模块内有同名类型 `Mineside.Character`（角色模型），凡涉及 Swift 的 Character
    /// 一律绕开——索引键统一用**单字 String**，避免被模块内的 `Character` 抢占名字。
    private static let punctMap: [String: String] = [
        "，": ",", "。": ".", "？": "?", "！": "!", "：": ":", "；": ";",
        "（": "(", "）": ")", "、": ",", "“": "\"", "”": "\"", "‘": "'", "’": "'",
    ]

    /// 归一化：去空白、转小写、全角标点转半角（与 Python `resolve.normalize` 同口径）。
    static func normalize(_ text: String) -> String {
        var out = ""
        for ch in text.lowercased() where !ch.isWhitespace {
            out += punctMap[String(ch)] ?? String(ch)
        }
        return out
    }

    /// 按标点切小句。整段搜索会把跨句的成分拼到一起
    /// （「奶茶我只喝桂花乌龙」的「茶」+ 另一小句的「常备」），切句挡掉这种假证据。
    static func clauses(_ text: String) -> [String] {
        text.split(whereSeparator: { ",.;:!?~()[]\"'—".contains($0) }).map(String.init)
    }

    /// 同一小句的否定框架与 Python `resolve.is_negated` 同口径。
    /// 「不喜欢」是 dislike 断言；「不是不喜欢」无法确定态度，保守弃权。
    static func isNegated(_ text: String) -> Bool {
        let markers = ["不", "没", "别", "并不", "从来没", "不太"]
        let polarityWords = ["喜欢", "讨厌", "爱"]
        for clause in clauses(normalize(text)) {
            for word in polarityWords {
                guard let range = clause.range(of: word) else { continue }
                let head = String(clause[..<range.lowerBound])
                let tail = String(clause[range.upperBound...])
                if ["喜欢", "爱"].contains(word),
                   (head.hasSuffix("不") || head.hasSuffix("不太")),
                   !head.hasSuffix("不是不") {
                    continue
                }
                if head.hasSuffix("不"), (tail.hasPrefix("吃") || tail.hasPrefix("喝")) {
                    continue
                }
                if markers.contains(where: { head.contains($0) }) { return true }
            }
        }
        return false
    }

    private static let familyMentions: Set<String> = ["家人", "家里人", "爸妈"]
    private static let familyPreferenceSuffixes = ["喜欢", "偏好", "爱吃", "爱喝", "爱"]

    static func isCJKIdeograph(_ ch: Swift.Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            (0x3400...0x9FFF).contains(Int(scalar.value)) || (0xF900...0xFAFF).contains(Int(scalar.value))
        }
    }

    private static func firstAllowedOccurrence(of keyword: String, in text: String, aid: String) -> Range<String.Index>? {
        var start = text.startIndex
        while let range = text.range(of: keyword, range: start..<text.endIndex) {
            if attrOccurrenceAllowed(text: text, range: range, keyword: keyword, aid: aid) { return range }
            start = range.upperBound
        }
        return nil
    }

    private static func attrOccurrenceAllowed(text: String, range: Range<String.Index>,
                                              keyword: String, aid: String) -> Bool {
        if aid == "family_like", familyMentions.contains(keyword) {
            var tail = text[range.upperBound...]
            for modifier in ["都", "通常"] where tail.hasPrefix(modifier) {
                tail = tail.dropFirst(modifier.count)
                break
            }
            if familyPreferenceSuffixes.contains(where: { tail.hasPrefix($0) }) { return true }
            if tail.hasPrefix("的") {
                let rest = tail.dropFirst()
                return objectSynonyms.keys.contains { rest.hasPrefix($0) }
            }
            return false
        }
        if aid == "friend_like", range.lowerBound > text.startIndex {
            let prev = text[text.index(before: range.lowerBound)]
            if prev == "女" || prev == "男" { return false }
        }
        if aid == "weekend", keyword == "周末" {
            let prefix = String(text[..<range.lowerBound])
            if ["上", "下", "上上", "下下", "这个", "那个"].contains(where: { prefix.hasSuffix($0) }) {
                return false
            }
        }
        if keyword == "爱" {
            if range.lowerBound > text.startIndex {
                let prev = text[text.index(before: range.lowerBound)]
                if "可热关亲恩相恋疼钟慈喜友母父兄姐弟妹情仁博偏宠真深厚".contains(prev) { return false }
            }
            guard range.upperBound < text.endIndex else { return false }
            let next = text[range.upperBound]
            if "心护惜好人情意恋慕戴美丽尔家国民犬猫车钱和与及跟的了呢吧啊吗呀哦是，。,.!?？".contains(next) {
                return false
            }
        }
        return true
    }

    static func attrHits(_ text: String, includeEnglishQueryCue: Bool = true)
        -> [(score: Double, surface: String, aid: String)] {
        var hits: [(Double, String, String)] = []
        for entry in attrKeywords {
            for kw in entry.keywords {
                // The legacy retrieval cue is not a write-side assertion.
                if kw == "like", !includeEnglishQueryCue { continue }
                guard firstAllowedOccurrence(of: kw, in: text, aid: entry.aid) != nil else { continue }
                hits.append((Double(kw.count), kw, entry.aid))
            }
        }
        // 最高级偏好已经在场时，「小时候/童年」是时间限定词，不占属性词名额。
        if hits.contains(where: { $0.2 == "like_most" || $0.2 == "hate_most" }) {
            hits.removeAll { $0.2 == "childhood" }
        }
        return hits
    }

    /// 最长命中的属性词（同长度取先出现者）。
    static func longestAttr(_ text: String, includeEnglishQueryCue: Bool = true)
        -> (surface: String, aid: String)? {
        attrHits(text, includeEnglishQueryCue: includeEnglishQueryCue)
            .max { $0.score < $1.score }.map { ($0.surface, $0.aid) }
    }

    // Match only direct first-person assertions with an exact known value; `love` is ordinary, not superlative.
    private static let englishPreference = try! NSRegularExpression(
        pattern: #"^\s*i[ \t]+(like|love|don['’]t[ \t]+like|do[ \t]+not[ \t]+like)[ \t]+([^.!。！;；\r\n]+)(?:[.!。！;；\r\n]|$)"#,
        options: .caseInsensitive)

    static func englishPreferenceFact(_ text: String, tax: MemoryTaxonomy?)
        -> (slot: MemoryTaxonomy.Slot, verb: String, value: String)? {
        guard let tax, !text.contains("?"), !text.contains("？"),
              let match = englishPreference.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let verbRange = Range(match.range(at: 1), in: text),
              let valueRange = Range(match.range(at: 2), in: text) else { return nil }
        let verb = String(text[verbRange]).lowercased()
        let value = text[valueRange].trimmingCharacters(in: .whitespaces)
        let aid = verb == "like" || verb == "love" ? "like" : "dislike"
        guard let oid = tax.object(ofValue: value) ?? tax.object(ofValue: value.lowercased()),
              let sid = tax.lookup(aid: aid, oid: oid), let slot = tax.slot(sid) else { return nil }
        return (slot, verb, value)
    }

    private static let singleCharNextAllowed: Set<Swift.Character> =
        Set("是和与跟也都还不最很太比或及了的吧呢啊吗呀哦并但就才之集")
    private static let singleCharPrevAllowed: Set<Swift.Character> =
        Set("吃喝看读听玩买穿养去在到学做逛打写画拍唱弹练囤选送收找用带借租煮烤炒尝试想爱喜本首部张个只份杯碗盘些点件套支条颗袋瓶盒罐双副台辆架把顿道场次门节堂口串群种款位名支鲜视戏话喜唱首的了着过")

    private static let singleCharNextBlocked: [String: Set<Swift.Character>] = [
        "书": Set("签房架籍包桌法记信皮店院馆局画本"),
        "剧": Set("情烈场院本透"),
        "歌": Set("手舞剧词迷声曲"),
        "茶": Set("馆店楼具叶"),
        "酒": Set("店吧馆席精"),
        "菜": Set("单谱园市场系品肴"),
        "汤": Set("圆匙勺"),
        "花": Set("瓶园丛灯卷盆生米甲椒茶钱朵"),
        "笔": Set("记电试袋筒"),
    ]
    private static let singleCharPrevBlocked: [String: Set<Swift.Character>] = [
        "书": Set("新老旧好坏本该书些一几多秘证天图板评遗著"),
        "酒": Set("啤红白葡萄鸡尾"),
        "菜": Set("饭"),
    ]
    private static let objectNextBlocked: [String: Set<Swift.Character>] = [
        "舞蹈": Set("课班团队室风回练工"),
        "音乐": Set("课厅人会节家类"),
        "电影": Set("院节"),
        "咖啡": Set("店馆"),
        "游戏": Set("迷"),
        "瑜伽": Set("课馆室垫空练"),
    ]
    private static let objectPrevBlocked: [String: Set<Swift.Character>] = [
        "音乐": Set("的"),
    ]

    static func objectOccurrenceAllowed(text: String, range: Range<String.Index>,
                                               surface: String, oid: String) -> Bool {
        let prev = range.lowerBound > text.startIndex
            ? text[text.index(before: range.lowerBound)] : nil
        let next = range.upperBound < text.endIndex ? text[range.upperBound] : nil
        let prefix = text[..<range.lowerBound]
        if prefix.hasSuffix("无") || prefix.hasSuffix("没有") || prefix.hasSuffix("不含") || prefix.hasSuffix("非") {
            return false
        }
        if next == "者" || next == "感" { return false }
        if surface.count > 1, let prev, let blocked = objectPrevBlocked[surface], blocked.contains(prev) {
            return false
        }
        if surface.count > 1, let next, let blocked = objectNextBlocked[surface], blocked.contains(next) {
            return false
        }
        if let prev, "和跟与同陪".contains(prev),
           ["family_member", "best_friend", "relative", "friend_trait"].contains(oid) {
            return false
        }
        guard surface.count == 1 else { return true }
        if let prev, let blocked = singleCharPrevBlocked[surface], blocked.contains(prev) { return false }
        if let next, let blocked = singleCharNextBlocked[surface], blocked.contains(next) { return false }
        if let next, isCJKIdeograph(next), !singleCharNextAllowed.contains(next) { return false }
        if let prev, isCJKIdeograph(prev), !singleCharPrevAllowed.contains(prev),
           !attrKeywords.contains(where: { entry in
               entry.keywords.contains { text[..<range.lowerBound].hasSuffix($0) }
           }) {
            return false
        }
        return true
    }

    private static func firstAllowedObjectOccurrence(of surface: String, in text: String, oid: String) -> Range<String.Index>? {
        var start = text.startIndex
        while let range = text.range(of: surface, range: start..<text.endIndex) {
            if objectOccurrenceAllowed(text: text, range: range, surface: surface, oid: oid) { return range }
            start = range.upperBound
        }
        return nil
    }

    static func objectHits(_ text: String, tax: MemoryTaxonomy?) -> [(score: Double, surface: String, oid: String)] {
        var hits: [(Double, String, String)] = []
        if let tax {
            // 闭集客体标签 +1 分（比同义词可信），只在标签唯一时采信，避免歧义塌键
            for (label, oids) in tax.objectsByLabel where oids.count == 1 {
                guard firstAllowedObjectOccurrence(of: label, in: text, oid: oids[0]) != nil else { continue }
                hits.append((Double(label.count) + 1.0, label, oids[0]))
            }
        }
        for (surface, oid) in objectSynonyms {
            guard firstAllowedObjectOccurrence(of: surface, in: text, oid: oid) != nil else { continue }
            hits.append((Double(surface.count), surface, oid))
        }
        return hits
    }

    /// 限定词标签（与 Python `factlib.taxonomy.QUALIFIERS` 同口径；「童年」是「小时候」的同义限定）。
    private static let qualifierLabels: [(qid: String, label: String)] = [
        ("childhood_q", "小时候"), ("childhood_q", "童年"),
        ("recent_q", "最近"), ("trip_q", "出差时"), ("weekend_q", "周末"),
        ("holiday_q", "过节时"), ("broke_q", "手头紧的时候"), ("busy_q", "特别忙的时候"),
        ("student_q", "上学时"), ("rain_q", "下雨天"), ("sick_q", "生病的时候"),
        ("move_q", "刚搬家那阵"), ("job_q", "换工作以后"), ("alone_q", "一个人待着的时候"),
        ("happy_q", "心情好的时候"), ("tired_q", "累的时候"),
    ].sorted { $0.label.count > $1.label.count }

    /// 文本里的最长限定词 → qid；没有则 nil。
    static func longestQualifier(_ text: String) -> String? {
        let t = normalize(text)
        return qualifierLabels.first { t.contains($0.label) }?.qid
    }

    /// 先按文本限定词查闭集；该组合不存在时退回 @base（与 Python 参考实现一致）。
    static func qualifiedLookup(_ tax: MemoryTaxonomy?, aid: String, oid: String, text: String) -> String? {
        guard let tax else { return nil }
        if let qid = longestQualifier(text),
           let sid = tax.lookup(aid: aid, oid: oid, qualifier: qid) {
            return sid
        }
        return tax.lookup(aid: aid, oid: oid)
    }

    /// 同一小句内的最佳 (属性词, 客体词) 组合。
    static func bestCompose(_ text: String, tax: MemoryTaxonomy?)
        -> (score: Double, attr: (String, String), obj: (String, String))? {
        var best: (Double, (String, String), (String, String))? = nil
        for cl in clauses(text) {
            let objs = objectHits(cl, tax: tax)
            let attrs = attrHits(cl, includeEnglishQueryCue: false)
            guard !objs.isEmpty, !attrs.isEmpty else { continue }
            for o in objs {
                for a in attrs {
                    let score = o.score + a.score
                    if best == nil || score > best!.0 {
                        best = (score, (a.surface, a.aid), (o.surface, o.oid))
                    }
                }
            }
        }
        return best.map { (score: $0.0, attr: $0.1, obj: $0.2) }
    }

    /// 完整消解（exact 与 compose 同时算分，分高者胜；平手 exact 胜）。
    static func resolve(_ text: String, tax: MemoryTaxonomy?) -> Resolution {
        let t = normalize(text)
        guard !isNegated(t) else {
            return Resolution(sid: nil, method: "none", phrase: String(t.prefix(16)), confidence: 0.0)
        }
        if let hit = englishPreferenceFact(text, tax: tax) {
            return Resolution(sid: hit.slot.sid, method: "compose",
                              phrase: "\(hit.verb)…\(hit.value)", confidence: 0.6,
                              matchedAid: hit.slot.aid, matchedOid: hit.slot.oid)
        }
        var exact: Resolution?
        if let tax, let label = tax.longestLabel(in: t), let sid = tax.labelOf[label] {
            exact = Resolution(sid: sid, method: "exact", phrase: label, confidence: 1.0,
                               matchedAid: tax.slot(sid)?.aid ?? "", matchedOid: tax.slot(sid)?.oid ?? "")
        }
        var comp: Resolution?
        var compScore = 0.0
        if let tax, let best = bestCompose(t, tax: tax),
           let sid = qualifiedLookup(tax, aid: best.attr.1, oid: best.obj.1, text: t) {
            compScore = best.score
            comp = Resolution(sid: sid, method: "compose",
                              phrase: "\(best.attr.0)…\(best.obj.0)", confidence: 0.6,
                              matchedAid: best.attr.1, matchedOid: best.obj.1)
        }
        switch (exact, comp) {
        case let (e?, c?): return compScore > Double(e.phrase.count) ? c : e
        case let (e?, nil): return e
        case let (nil, c?): return c
        default:
            return Resolution(sid: nil, method: "none", phrase: String(t.prefix(16)), confidence: 0.0)
        }
    }
}

// MARK: - 抽取器

/// 写入路径 v1：**规则抽取**（D-3：先把代码可解的部分做完，不把 4B 的抽取能力当 RAG 前置依赖）。
///
/// 抽取口径（保守优先，宁缺毋滥）：
///   1. **弃权条件**：疑问句、否定句框架、假设句、超长文本直接丢弃；
///   2. **槽位**：闭集标签原样命中（最长）优先；否则组合式消解（属性词 × 客体词 / 值→客体），
///      组合结果必须回闭集查表，查不到不写；
///   3. **值**：槽位标签之后紧跟 `是X` / `——X` 的片段，或属性词之后、客体词之前的名词片段；
///      X 长度 2~12 且不含标点；
///   4. **实体**：说话人是助手 → selen；句中 `我` → user；人名/宠物名紧邻槽位 → 该实体；
///   5. 抽取结果交给 `MemoryStore.upsert`，由库层保证「同槽+实体唯一 / 旧值转历史」。
///
/// 「拿不到就弃权」是设计，不是缺陷：编一个槽位会把键空间污染，代价远大于少记一条。
final class FactExtractor {

    struct Extracted {
        var entity: String
        var entityType: String
        var domain: String
        var slot: String
        var slotLabel: String
        var value: String
        var confidence: Double
        var method: String = "exact"
    }

    enum Speaker: String { case user, assistant }

    private let slots: [(sid: String, label: String, domain: String)]
    private let names: [(name: String, entity: String, type: String)]
    private let taxonomy: MemoryTaxonomy?
    /// 标签首字分桶：34,854 条标签逐条 `contains` 太慢，只测文本里出现过的首字。
    private let slotsByFirstChar: [String: [(sid: String, label: String, domain: String)]]
    private let sentenceEnders = CharacterSet(charactersIn: "。！？!?；;\n\r")
    private let valueStops = CharacterSet(charactersIn: "。！？!?；;，,、\n\r（(）)「」\"'")

    /// 值片段前要剥掉的虚词 / 动词 / 残留属性词。
    private static let particles = "的了是就也还而，,. "
    private static let leadVerbs = ["读", "叫", "喝", "吃", "玩", "听", "看", "去", "用", "买", "囤",
                                    "穿", "戴", "养", "学", "做", "打", "练", "逛", "靠", "通过",
                                    "尝试", "一起", "经常", "常常", "总是", "平时", "通常", "捧",
                                    "弹", "唱", "画", "写", "拍", "种", "追", "刷", "煮", "烤", "收集", "放", "摆"]
    private static let leadDeterminers: [String] = [
        "那只", "这只", "那本", "这本", "那部", "这部", "那条", "这条", "那个", "这个",
        "所有", "任何", "各种", "每种", "一切",
        "那些", "这些", "一种", "一款", "一张", "一首", "一部", "一本", "一位", "一个", "一些", "一点",
        "你的", "我的", "他的", "她的", "它的", "你们的", "我们的", "你做的", "我做的",
        "他做的", "她做的", "你写的", "我写的", "他写的", "她写的", "你买的", "我买的",
    ]

    /// 无显式客体词时的动词→客体线索：只收对象明确的及物动词，避免把「看/听/玩」等歧义动词乱归类。
    private static let verbObjectCues: [(verb: String, surface: String, oid: String)] = [
        ("阅读", "书", "book"),
        ("读", "书", "book"),
        ("追剧", "剧", "tv"),
        ("追番", "番", "anime"),
        ("看番", "番", "anime"),
    ]

    private static func inferredObjectHits(in clause: String)
        -> [(score: Double, surface: String, oid: String)] {
        var seen = Set<String>()
        var out: [(score: Double, surface: String, oid: String)] = []
        for cue in verbObjectCues where clause.contains(cue.verb) {
            guard seen.insert(cue.oid).inserted else { continue }
            out.append((Double(cue.surface.count), cue.surface, cue.oid))
        }
        return out
    }

    init(slots: [(sid: String, label: String, domain: String)],
         names: [(name: String, entity: String, type: String)],
         taxonomy: MemoryTaxonomy? = MemoryTaxonomy.shared) {
        // 长标签优先，避免「蔬菜」抢走「最讨厌的蔬菜」
        let sorted = slots.sorted { $0.label.count > $1.label.count }
        self.slots = sorted
        self.names = names.sorted { $0.name.count > $1.name.count }
        self.taxonomy = taxonomy
        var buckets: [String: [(sid: String, label: String, domain: String)]] = [:]
        for s in sorted where !s.label.isEmpty {
            buckets[String(s.label.prefix(1)), default: []].append(s)
        }
        self.slotsByFirstChar = buckets
    }

    /// 疑问句的**尾巴**：用户问句常常不带问号（「我最讨厌的水果是什么」）。
    /// 不挡掉的话，抽取器会把「最讨厌的水果——什么」当成一条事实写进库——
    /// 下一次任何人问到这个词，库里就多了一条由**问题本身**造出来的"记忆"。
    private static let questionTails = ["什么", "啥", "哪", "哪个", "哪些", "多少", "几", "吗", "呢",
                                        "是谁", "在哪", "咋样", "怎样", "怎么样"]
    private static let questionPhrases = ["是什么", "是哪", "叫什么", "是多少", "什么时候",
                                          "在哪里", "有没有", "还记得"]

    func shouldSkip(_ text: String) -> Bool {
        candidateSentences(text).isEmpty
    }

    private func shouldSkipForm(_ t: String) -> Bool {
        if t.isEmpty { return true }
        if t.contains("？") || t.contains("?") { return true }          // 疑问句
        if t.contains("吗") && !t.contains("是") { return true }
        // 无问号但明显是问句：以疑问词收尾（「…是什么」），或含固定疑问短语
        let tail = t.trimmingCharacters(in: CharacterSet(charactersIn: "。！!～~"))
        if Self.questionTails.contains(where: { tail.hasSuffix($0) }) { return true }
        if Self.questionPhrases.contains(where: { t.contains($0) }) { return true }
        return ["不记得", "没说过", "不知道", "如果", "要是", "假设", "可能吧"].contains { t.contains($0) }
    }

    /// Only the length gate is local to a sentence. Keep the whole-turn form gate
    /// so a question or hypothesis cannot become an assertion by losing punctuation.
    private func candidateSentences(_ text: String) -> [String] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }

        var candidates: [String] = []
        var start = t.startIndex
        func append(upTo end: String.Index) {
            let sentence = t[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty, sentence.count <= 120, !shouldSkipForm(sentence) {
                candidates.append(sentence)
            }
        }
        for i in t.indices {
            let ch = t[i]
            let next = t.index(after: i)
            let endsSentence = ch.unicodeScalars.allSatisfy { sentenceEnders.contains($0) }
                || (ch == "." && (next == t.endIndex || t[next].isWhitespace))
            if endsSentence {
                let after = t.index(after: i)
                append(upTo: after)
                start = after
            }
        }
        append(upTo: t.endIndex)
        return candidates
    }

    func extract(_ text: String, speaker: Speaker) -> [Extracted] {
        let candidates = candidateSentences(text)
        guard !candidates.isEmpty else { return [] }
        for sentence in candidates {
            guard !SlotResolver.isNegated(sentence) else { continue }
            if let hit = SlotResolver.englishPreferenceFact(sentence, tax: taxonomy) {
                let (entity, etype) = entityFor(sentence, head: "", speaker: speaker)
                return [Extracted(entity: entity, entityType: etype, domain: hit.slot.domain,
                                  slot: hit.slot.sid, slotLabel: hit.slot.label, value: hit.value,
                                  confidence: 0.6, method: "compose")]
            }
            if let e = extractByLabel(sentence, speaker: speaker) { return [e] }
            if let e = extractByCompose(sentence, speaker: speaker) { return [e] }
        }
        return []
    }

    // MARK: 路径 1：闭集标签原样命中

    private func extractByLabel(_ text: String, speaker: Speaker) -> Extracted? {
        guard let slot = longestSlot(in: text) else { return nil }
        var searchStart = text.startIndex
        while let range = text.range(of: slot.label, range: searchStart..<text.endIndex) {
            let tail = String(text[range.upperBound...])
            if let v = valueAfterLabel(tail), isPlausibleValue(v, slot: slot.sid, objectSurface: nil) {
                let (entity, etype) = entityFor(text, head: String(text[..<range.lowerBound]), speaker: speaker)
                let confidence = tail.trimmingCharacters(in: .whitespaces).hasPrefix("——") ? 0.6 : 0.8
                return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                                 slot: slot.sid, slotLabel: slot.label, value: v, confidence: confidence,
                                 method: "exact")
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private func longestSlot(in text: String) -> (sid: String, label: String, domain: String)? {
        // 词典可用 → 走首字索引，不必物化 3.5 万条槽位（App 内的常态路径）
        if let tax = taxonomy, let label = tax.longestLabel(in: SlotResolver.normalize(text)),
           let sid = tax.labelOf[label], let s = tax.slot(sid) {
            return (sid: s.sid, label: s.label, domain: s.domain)
        }
        if taxonomy != nil { return nil }
        var seen = Set<String>()
        var best: (sid: String, label: String, domain: String)?
        var bestLen = 0
        for ch in text where seen.insert(String(ch)).inserted {
            for s in slotsByFirstChar[String(ch)] ?? []
            where s.label.count > bestLen && text.contains(s.label) {
                best = s
                bestLen = s.label.count
            }
        }
        return best
    }

    // MARK: 路径 2：组合式消解（属性词 × 客体词 / 值→客体）

    private func extractByCompose(_ text: String, speaker: Speaker) -> Extracted? {
        guard let tax = taxonomy else { return nil }
        let clauses = SlotResolver.clauses(SlotResolver.normalize(text))

        // (0) 书名号/引号里的作品名：属性词 + 作品提示词（读/写/电影/剧/歌/游戏）→ 作品槽位
        for cl in clauses {
            if let e = extractQuotedWork(cl, source: text, tax: tax, speaker: speaker) { return e }
        }

        // (a) 属性词与客体词**同一小句**内共现 → 该槽位（跨句拼接是假证据的重灾区）
        var best: (score: Double, clause: String, attr: (String, String), obj: (String, String))?
        for cl in clauses {
            let explicitObjs = SlotResolver.objectHits(cl, tax: tax)
            let objs = explicitObjs.isEmpty ? Self.inferredObjectHits(in: cl) : explicitObjs
            for a in SlotResolver.attrHits(cl, includeEnglishQueryCue: false) {
                guard let aRange = cl.range(of: a.surface),
                      hasSpeakerSubject(in: cl, attrRange: aRange, aid: a.aid) else { continue }
                for o in objs {
                    let s = a.score + o.score
                    if best == nil || s > best!.score { best = (s, cl, (a.surface, a.aid), (o.surface, o.oid)) }
                }
            }
        }
        if let b = best, let attrRange = b.clause.range(of: b.attr.0),
           let sid = SlotResolver.qualifiedLookup(tax, aid: b.attr.1, oid: b.obj.1, text: text),
           let slot = tax.slot(sid) {
            if let valueRange = b.clause.range(of: b.obj.0),
               valueRange.upperBound <= attrRange.lowerBound,
               !String(b.clause[valueRange.upperBound..<attrRange.lowerBound]).contains("时"),
               tax.object(ofValue: b.obj.0) == b.obj.1,
               isPlausibleValue(b.obj.0, slot: sid, objectSurface: b.obj.0, allowObjectValue: true) {
                let (entity, etype) = entityFor(text, head: String(b.clause[..<attrRange.lowerBound]),
                                                speaker: speaker)
                return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                                 slot: sid, slotLabel: slot.label, value: b.obj.0,
                                 confidence: 0.6, method: "compose")
            }
            if let v = subjectValueBeforeAttr(in: b.clause, attrRange: attrRange),
               !v.contains(b.obj.0),
               isPlausibleValue(v, slot: sid, objectSurface: b.obj.0) {
                let (entity, etype) = entityFor(text, head: String(b.clause[..<attrRange.lowerBound]),
                                                speaker: speaker)
                return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                                 slot: sid, slotLabel: slot.label, value: v, confidence: 0.6,
                                 method: "compose")
            }
            let span = String(b.clause[attrRange.upperBound...])
            if let v = valueNear(objectWord: b.obj.0, in: span),
               isPlausibleValue(v, slot: sid, objectSurface: b.obj.0) {
                let (entity, etype) = entityFor(text, head: String(b.clause[..<attrRange.lowerBound]),
                                                speaker: speaker)
                return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                                 slot: sid, slotLabel: slot.label, value: v, confidence: 0.6,
                                 method: "compose")
            }
            // 偏好断言里客体词本身就是值（「我喜欢咖啡 / 喜欢读书」）；
            // 最高级只允许动词宾语（「最喜欢喝咖啡」），不允许「最喜欢的游戏」这种空泛指代。
            // 习惯/地点类（「常去咖啡馆」）仍弃权，因为那没有可记的细节。
            let bareAllowed = ["like", "dislike"].contains(b.attr.1)
                || (["like_most", "hate_most"].contains(b.attr.1) && hasLeadVerbBeforeObject(span, objectWord: b.obj.0))
            if bareAllowed,
               isBareObjectSpan(span, objectWord: b.obj.0),
               isPlausibleValue(b.obj.0, slot: sid, objectSurface: b.obj.0, allowObjectValue: true) {
                let (entity, etype) = entityFor(text, head: String(b.clause[..<attrRange.lowerBound]),
                                                speaker: speaker)
                return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                                 slot: sid, slotLabel: slot.label, value: b.obj.0, confidence: 0.55,
                                 method: "compose")
            }
            // 值就是客体词本身（「我周末常去咖啡馆」）→ 没有可记的细节，弃权
        }

        // (b) 兜底：句中有属性词、没有客体词 → 值本身可能是客体（「我最讨厌苦瓜」→ 苦瓜→蔬菜）
        for cl in clauses {
            guard let a = SlotResolver.longestAttr(cl, includeEnglishQueryCue: false),
                  let attrRange = cl.range(of: a.surface),
                  hasSpeakerSubject(in: cl, attrRange: attrRange, aid: a.aid) else { continue }
            let rawAfter = String(cl[attrRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let v = cleanHead(rawAfter),
                  let oid = tax.object(ofValue: v),
                  let sid = SlotResolver.qualifiedLookup(tax, aid: a.aid, oid: oid, text: text),
                  let slot = tax.slot(sid),
                  isPlausibleValue(v, slot: sid, objectSurface: nil) else { continue }
            let startsWithAction = ["看", "听", "玩", "去", "吃", "喝", "打", "读", "写", "画",
                                    "拍", "做", "穿", "戴", "买"].contains(where: { rawAfter.hasPrefix($0) })
            // 「喜欢看日落」「喜欢那个设计」：行为/指示语后的具体词不是槽位值，除非它本身是已知客体词。
            if startsWithAction, SlotResolver.objectSynonyms[v] == nil { continue }
            if ["那", "这"].contains(where: { rawAfter.hasPrefix($0) }) { continue }
            let (entity, etype) = entityFor(text, head: String(cl[..<attrRange.lowerBound]), speaker: speaker)
            return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                             slot: sid, slotLabel: slot.label, value: v, confidence: 0.5,
                             method: "compose")
        }
        return nil
    }

    private func residualAfterFunctionWords(_ raw: String) -> String {
        var probe = raw.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed, !probe.isEmpty {
            changed = false
            if Self.particles.contains(String(probe.prefix(1))) { probe.removeFirst(); changed = true }
            if ["吧", "呢", "啊", "呀", "吗", "嘛", "哦", "啦", "啦"].contains(String(probe.prefix(1))) {
                probe.removeFirst(); changed = true
            }
            for d in Self.leadDeterminers where probe.hasPrefix(d) { probe.removeFirst(d.count); changed = true }
            for v in Self.leadVerbs where probe.hasPrefix(v) { probe.removeFirst(v.count); changed = true }
            for (_, kws) in SlotResolver.attrKeywords {
                for kw in kws where probe.hasPrefix(kw) { probe.removeFirst(kw.count); changed = true }
            }
        }
        return probe
    }

    private func hasLeadVerbBeforeObject(_ span: String, objectWord: String) -> Bool {
        guard let r = span.range(of: objectWord) else { return false }
        var probe = String(span[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed, !probe.isEmpty {
            changed = false
            if Self.particles.contains(String(probe.prefix(1))) { probe.removeFirst(); changed = true }
            for d in Self.leadDeterminers where probe.hasPrefix(d) { probe.removeFirst(d.count); changed = true }
        }
        return Self.leadVerbs.contains(where: { probe.hasPrefix($0) })
    }

    /// 属性词到客体词之间只有虚词/动词/限定语（「喜欢吃苹果」的「吃」）→ 客体本身就是值。
    /// 客体词后不能再跟名词性成分（「喜欢游戏的人」是关系从句，不是偏好事实）。
    private func isBareObjectSpan(_ span: String, objectWord: String) -> Bool {
        let before: String
        let after: String
        if let r = span.range(of: objectWord) {
            before = String(span[..<r.lowerBound])
            after = String(span[r.upperBound...])
        } else {
            before = span
            after = ""
        }
        return residualAfterFunctionWords(before).isEmpty && residualAfterFunctionWords(after).isEmpty
    }

    /// 中文偏好断言的施事必须是说话人（我/我们）；「你喜欢…」「它们喜欢…」「他的最爱」不算本人事实。
    private func hasSpeakerSubject(in clause: String, attrRange: Range<String.Index>, aid: String) -> Bool {
        let prefix = String(clause[..<attrRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        if ["family_like", "friend_like"].contains(aid) { return true }
        let badSubjects = ["你", "你们", "他", "她", "它", "他们", "她们", "它们", "大家", "人们",
                           "孩子们", "孩子", "顾客们", "顾客", "狗", "猫", "宠物"]
        if badSubjects.contains(where: { prefix.hasSuffix($0) }) { return false }
        let badPossessives = ["我的狗", "我的猫", "我的宠物", "我的孩子", "我的宝宝",
                              "我的朋友", "我的家人", "我的爸妈", "我的男朋友", "我的女朋友",
                              "我的老板", "我的同事"]
        if badPossessives.contains(where: { prefix.contains($0) }) { return false }
        let cognitionCues = ["我打赌", "我觉得", "我认为", "我知道", "我希望", "我猜", "我看到", "我发现", "我听说"]
        for cue in cognitionCues {
            if let r = prefix.range(of: cue), !prefix[r.upperBound...].contains("我") { return false }
        }
        return ["我", "咱", "私", "僕", "俺", "わたし"].contains(where: { prefix.contains($0) })
    }

    /// 客体词前后的名词片段：优先取客体词之前（「美式咖啡」→「美式」），
    /// 其次取之后（「咖啡是美式」→「美式」），都不够长则整段去掉客体词。
    private func valueNear(objectWord: String, in span: String) -> String? {
        if let r = span.range(of: objectWord, options: .backwards) {
            let after = String(span[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            let afterObjectTail = ["之一就是", "之一是有", "之一是", "之一有", "之一：", "之一:", "之一"]
            if let p = afterObjectTail.first(where: { after.hasPrefix($0) }),
               let v = cleanHead(String(after.dropFirst(p.count))) {
                return v
            }
            let rawHead = String(span[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            if ["和", "与", "及", "跟", "、"].contains(where: { rawHead.hasSuffix($0) }) { return nil }
            if let head = cleanHead(rawHead) {
                let combined = head + objectWord
                if !head.contains(objectWord), combined.count <= 12 { return combined }
                return head
            }
            if !after.hasPrefix("的"), let tail = cleanHead(after) { return tail }
        }
        guard let all = cleanHead(span) else { return nil }
        let stripped = all.replacingOccurrences(of: objectWord, with: "").trimmingCharacters(in: .whitespaces)
        return stripped.count >= 2 ? stripped : nil
    }

    /// 书名号/引号作品名与作品类别提示词共现时，直接给出作品槽位与标题值。
    private func extractQuotedWork(_ clause: String, source: String,
                                   tax: MemoryTaxonomy, speaker: Speaker) -> Extracted? {
        guard let titleRange = quotedWorkRange(in: clause) else { return nil }
        let value = String(clause[titleRange])
        let cueGroups: [(oid: String, cues: [String])] = [
            ("book", ["书", "读", "写", "小说", "故事", "作者"]),
            ("movie", ["电影", "影片"]),
            ("tv", ["剧", "番剧", "电视剧"]),
            ("song", ["歌", "音乐", "曲子"]),
            ("game", ["游戏"]),
        ]
        let matched = cueGroups.filter { group in group.cues.contains(where: { clause.contains($0) }) }
        guard matched.count == 1, let oid = matched.first?.oid else { return nil }
        guard let a = SlotResolver.attrHits(clause, includeEnglishQueryCue: false)
            .sorted(by: { $0.score > $1.score }).first,
              let attrRange = clause.range(of: a.surface),
              hasSpeakerSubject(in: clause, attrRange: attrRange, aid: a.aid),
              let sid = SlotResolver.qualifiedLookup(tax, aid: a.aid, oid: oid, text: source),
              let slot = tax.slot(sid),
              isPlausibleValue(value, slot: sid, objectSurface: nil) else { return nil }
        let (entity, etype) = entityFor(source, head: String(clause[..<attrRange.lowerBound]), speaker: speaker)
        return Extracted(entity: entity, entityType: etype, domain: slot.domain,
                         slot: sid, slotLabel: slot.label, value: value, confidence: 0.6,
                         method: "compose")
    }

    private func quotedWorkRange(in text: String) -> Range<String.Index>? {
        let delimiters: [(String, String)] = [("《", "》"), ("“", "”"), ("「", "」"), ("\"", "\"")]
        for (open, close) in delimiters {
            guard let start = text.range(of: open) else { continue }
            let searchStart = start.upperBound
            for _ in 0..<3 {
                guard let end = text.range(of: close, range: searchStart..<text.endIndex) else { break }
                if end.lowerBound > searchStart {
                    return start.lowerBound..<end.upperBound
                }
                break
            }
        }
        return nil
    }

    /// `X 是/也是 我最喜欢的 Y（之一）` 这类主系表句：值在属性词之前。
    private func subjectValueBeforeAttr(in clause: String, attrRange: Range<String.Index>) -> String? {
        let prefix = String(clause[..<attrRange.lowerBound])
        guard let copula = prefix.range(of: "是", options: .backwards) else { return nil }
        var subject = String(prefix[..<copula.lowerBound]).trimmingCharacters(in: .whitespaces)
        while let last = subject.last, "也真都就还而，,. 的".contains(last) { subject.removeLast() }
        for adverb in ["几乎", "真的", "确实", "简直", "绝对", "当然", "其实", "总是", "一直", "可能"] where subject.hasSuffix(adverb) {
            subject.removeLast(adverb.count)
        }
        while let last = subject.last, "也真都就还而，,. 的".contains(last) { subject.removeLast() }
        let v = subject.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty,
              !["这", "那", "它", "他", "她", "我", "你", "这个", "那个", "绝对", "真的", "简直", "确实", "当然", "其实", "说实话"].contains(v)
        else { return nil }
        return v
    }

    /// 槽位标签后必须紧跟断言分隔（`是` / `就是` / `——` / 冒号）；不能跨小句找后面任意一个 `是`。
    private func valueAfterLabel(_ tail: String) -> String? {
        let t = tail.trimmingCharacters(in: .whitespaces)
        let separators = ["——", "：", ":", "其实就是", "其实是", "就是", "是"]
        guard let sep = separators.first(where: { t.hasPrefix($0) }) else { return nil }
        let after = String(t.dropFirst(sep.count))
        let raw = after.prefix { ch in !ch.unicodeScalars.allSatisfy { valueStops.contains($0) } }
        var v = String(raw).trimmingCharacters(in: .whitespaces)
        while v.count > 2, ["的", "了", "吗", "呢", "吧", "啊"].contains(String(v.suffix(1))) {
            v.removeLast()
        }
        return v.isEmpty ? nil : v
    }

    /// 值必须像具体名词/短语：拒绝指示代词、代词残留、程度/评价性填充词和句子碎片。
    private func isPlausibleValue(_ v: String, slot: String, objectSurface: String?,
                                   allowObjectValue: Bool = false) -> Bool {
        let quoted = v.hasPrefix("《") || v.hasPrefix("“") || v.hasPrefix("\"") || v.hasPrefix("'") || v.hasPrefix("「")
        let range = quoted ? (1...24) : (allowObjectValue ? (1...12) : (2...12))
        guard range.contains(v.count) else { return false }
        guard v != slot else { return false }
        if let o = objectSurface, v == o, !allowObjectValue { return false }
        if quoted { return true }
        if Self.valueFillers.contains(v) { return false }
        if v.contains("之一") || v.contains("——") || v.contains("是") { return false }
        if Self.valueBadPrefixes.contains(where: { v.hasPrefix($0) }) { return false }
        if Self.valueBadSuffixes.contains(where: { v.hasSuffix($0) }) { return false }
        if let first = v.first, "这那它他她我你咱俺的了着和与及并而但".contains(first) { return false }
        if v.hasPrefix("第"), v.contains(where: { "部本季集个次名".contains($0) }) { return false }
        if v.hasPrefix("一"), v.count >= 2, "本首部张个只份杯碗盘些点件套支条颗袋瓶盒罐双副台辆架把顿道场次门节堂口串群种款位名".contains(v[v.index(after: v.startIndex)]) {
            return false
        }
        if v.contains("我") || v.contains("你") || v.contains("他") || v.contains("她") || v.contains("它") || v.contains("们") {
            return false
        }
        if v.hasPrefix("之") { return false }
        if ["很", "太", "真", "非常", "特别", "好", "可", "挺"].contains(where: { v.hasPrefix($0) }) {
            return false
        }
        if v.count == 2, v.first == v.last, v.allSatisfy({ SlotResolver.isCJKIdeograph($0) }) { return false }
        return true
    }

    private static let valueFillers: Set<String> = [
        "之一", "一种", "一个", "一些", "这个", "那个", "这些", "那些", "我的", "你的",
        "他的", "她的", "它的", "关键", "重点", "这样", "那样", "好的", "很多", "什么",
        "怎么", "如何", "这种感觉", "那种感觉", "太棒了", "太好了", "真有趣", "很有成就感",
        "样子", "感觉", "时候", "时光", "东西", "事情", "一切", "方式", "方法", "过程",
        "明智之举", "不错的选择", "好方法", "所有", "任何", "各种", "活动", "细节",
        "身心", "在附近",
    ]
    private static let valueBadPrefixes: [String] = [
        "并", "而且", "但", "而", "且", "不过", "所以", "因为", "如果", "虽然", "至少", "甚至",
        "几乎", "大概", "也许", "可能", "已经", "正在", "将要", "准备", "打算", "开始", "继续",
        "和", "与", "及", "跟", "才", "都", "也", "还", "就",
    ]
    private static let valueBadSuffixes: [String] = [
        "在", "到", "于", "着", "了", "的", "和", "与", "及", "跟", "给", "让", "被", "把",
    ]

    /// 去掉前导虚词 / 动词 / 残留属性词（「的是喝美式」→「美式」），长度不足 2 视为没抽到。
    private func cleanHead(_ s: String) -> String? {
        var t = clean(s) ?? ""
        var strippedStem = false
        var changed = true
        while changed, !t.isEmpty {
            changed = false
            if Self.particles.contains(String(t.prefix(1))) {
                t.removeFirst(); changed = true
            }
            for d in Self.leadDeterminers where t.hasPrefix(d) {
                t.removeFirst(d.count); changed = true
            }
            for v in Self.leadVerbs where t.hasPrefix(v) {
                t.removeFirst(v.count); changed = true; strippedStem = true
            }
            // 属性词可能落在值片段头部（「小时候喜欢看书」里 小时候 是最长命中，喜欢 被留在片段里）
            for (_, kws) in SlotResolver.attrKeywords {
                for kw in kws where t.hasPrefix(kw) {
                    t.removeFirst(kw.count); changed = true; strippedStem = true
                }
            }
            if strippedStem, ["和", "与", "及", "跟"].contains(String(t.prefix(1))) {
                t.removeFirst(); changed = true; strippedStem = false
            }
        }
        while t.count > 2, ["的", "了", "和", "与", "及", "跟"].contains(String(t.suffix(1))) {
            t.removeLast()
        }
        return t.count >= 2 ? t : nil
    }

    /// 截到标点、去首尾空白。
    private func clean(_ s: String) -> String? {
        let raw = s.prefix { ch in !ch.unicodeScalars.allSatisfy { valueStops.contains($0) } }
        let v = String(raw).trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    /// 实体：人名紧邻槽位 > 说话人推断。
    private func entityFor(_ text: String, head: String, speaker: Speaker) -> (String, String) {
        var entity = speaker == .assistant ? "selen" : "user"
        var entityType = speaker == .assistant ? "selen" : "user"
        for (name, eid, etype) in names where head.contains(name) {
            entity = eid; entityType = etype; break
        }
        return (entity, entityType)
    }
}
