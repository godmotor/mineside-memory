import Foundation

/// 分类路由：一轮对话抽出来的东西该进哪一层。
///
/// 需求 §4.3「分类路由」的落点。三层的分工是**互斥**的（同一段话不许同时落两层），
/// 所以路由必须是一个**纯函数**：输入决定输出，没有库、没有时间、没有随机——
/// 这样「不串层」才是可判定的，而不是「跑起来看着对」。
///
/// 优先级（自上而下，第一条命中即止）：
///   1. **资产**：这一项绑定了附件（图片/文件）→ 资产层。附件是唯一能把「一句话」和
///      「一份二进制」绑起来的东西，别的层存不了它。
///   2. **事实**：闭集槽位对上了值（`FactExtractor` 抽得出）→ 事实层。
///      「事实」的定义就是**能对齐到闭集槽位**的断言；对不上槽位的不许写成事实。
///   3. **事件**：带时间锚的经历叙述（`昨天/上次/那天…`）→ 事件层。
///   4. 都不满足 → **不入库**（宁缺毋滥；编一条出去比少记一条贵得多）。
///
/// 分类器**可注入**：`Classifier` 非 nil 时它的判定**优先于**上面四条。
/// 注入点存在的唯一理由是反例自检——把路由故意接错，看「不串层」判据会不会红。
/// 生产路径永远传 nil，走确定性规则。
enum MemoryRouter {

    /// 三层。**只有这三个**——新增一层必须改这里 + `MemoryInspector` + UI，不许偷偷加。
    enum Layer: String, CaseIterable {
        case fact
        case event
        case asset

        var label: String {
            switch self {
            case .fact: return "事实"
            case .event: return "事件"
            case .asset: return "资产"
            }
        }
    }

    /// 一条待路由的候选（**纯数据**，可构造可断言）。
    struct Input {
        /// 待判的文本（一个小句或一整句）。
        var text: String
        var speaker: FactExtractor.Speaker = .user
        /// 这一项是否绑定附件。
        var attachment: Bool = false
        /// 抽取器是否在闭集里对上了槽位（事实层的充分条件）。
        var slotAligned: Bool = false
        /// 命中的时间锚（nil = 不是经历）。由 `EventExtractor.timeAnchor(in:)` 给出。
        var timeAnchor: String?

        init(text: String, speaker: FactExtractor.Speaker = .user, attachment: Bool = false,
             slotAligned: Bool = false, timeAnchor: String? = nil) {
            self.text = text
            self.speaker = speaker
            self.attachment = attachment
            self.slotAligned = slotAligned
            self.timeAnchor = timeAnchor
        }
    }

    /// 路由为什么这么判——写进日志/断言里，免得判错时只能猜。
    enum Reason: String {
        case attachmentBound = "绑定了附件 → 资产层"
        case slotAligned = "闭集槽位命中 → 事实层"
        case experience = "时间锚 + 叙述 → 事件层"
        case notMemorable = "既不绑附件、也对不上槽位、也没有时间锚 → 不入库"

        /// 这一条理由对应的层；`notMemorable` 没有层。
        var layer: Layer? {
            switch self {
            case .attachmentBound: return .asset
            case .slotAligned: return .fact
            case .experience: return .event
            case .notMemorable: return nil
            }
        }
    }

    struct Decision {
        var reason: Reason
        /// 落库的层；nil = 不入库。
        var layer: Layer? { reason.layer }
        /// 注入的分类器是否覆盖了确定性规则（诊断用）。
        var injected: Bool = false
    }

    /// 可注入的分类器：返回 nil 表示「不发表意见，交给确定性规则」。
    protocol Classifier {
        func classify(_ input: Input) -> Layer?
    }

    /// 纯函数：候选 → 层。无副作用、无 IO、无随机。
    static func route(_ input: Input, classifier: Classifier? = nil) -> Decision {
        if let layer = classifier?.classify(input) {
            return Decision(reason: reason(for: layer), injected: true)
        }
        if input.attachment { return Decision(reason: .attachmentBound) }
        if input.slotAligned { return Decision(reason: .slotAligned) }
        if input.timeAnchor != nil { return Decision(reason: .experience) }
        return Decision(reason: .notMemorable)
    }

    /// 层 → 它的「确定性理由」。注入的分类器返回层时用它还原理由串。
    static func reason(for layer: Layer) -> Reason {
        switch layer {
        case .asset: return .attachmentBound
        case .fact: return .slotAligned
        case .event: return .experience
        }
    }
}

/// 经历抽取：把「时间锚 + 叙述」的那句话挑出来，作为事件层的候选。
///
/// 与事实抽取器**同一保守哲学**：拿不准就弃权。区别在**判据不同**——
/// 事实看的是「对不对得上闭集槽位」，经历看的是「有没有时间锚 + 是不是在讲事」。
/// 一个句子可以两边都不满足（闲聊），那时它谁也不进——这就是「不入库」那条分支。
enum EventExtractor {

    /// 时间锚：出现即认为这句话锚在一个具体时间上。
    /// **只收不会大量误触发的说法**——「今天天气挺好」里「今天」是寒暄不是经历，
    /// 所以「今天」单独不算锚，必须与叙述动词同现（见 `extract`）。
    static let anchors: [String] = [
        "昨天", "前天晚上", "昨天晚上", "前天", "今天早上", "今天下午", "今天中午",
        "上周", "上个星期", "上个月", "去年冬天", "去年", "小时候", "前几天", "那天",
        "上次", "第一次", "刚才", "刚刚", "前阵子", "这周末", "上周末", "周一", "周二",
        "周三", "周四", "周五", "周六", "周日",
        "day before yesterday", "yesterday", "last week", "last month", "last year",
        "when i was a child", "a few days ago", "the other day", "last time", "for the first time",
        "just now", "this weekend", "last weekend", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday",
        "一昨日", "おととい", "昨日", "先週", "先月", "去年", "子どもの頃", "数日前",
        "この前", "あの日", "前回", "初めて", "さっき", "先日", "先週末",
        "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日", "日曜日",
    ]

    /// 「弱锚」：单独出现不算经历，要和叙述动词同现才算（天气/心情寒暄里全是这些）。
    static let weakAnchors: [String] = [
        "今天", "最近", "早上", "中午", "晚上", "周末", "today", "recently", "this morning",
        "this afternoon", "tonight", "this evening", "weekend", "今日", "最近", "朝", "昼", "夜",
    ]

    /// 叙述动词：讲「发生了什么」而不是「是什么」。支持中文、英文、日文表层形式。
    static let narrationVerbs: [String] = [
        "去", "去了", "到", "到了", "遇见", "遇到", "碰上", "碰到", "聊", "聊了", "聊过",
        "说", "说过", "讲", "看到", "看见", "吃", "吃了", "买", "买了", "淘", "淘到",
        "找", "找到", "做", "做了", "玩", "玩了", "参加", "发生", "经历", "试了",
        "见了", "跑到", "逛", "逛了", "听", "听了", "读", "读了",
        "visit", "visited", "go", "went", "travel", "traveled", "arrive", "arrived", "meet", "met",
        "see", "saw", "eat", "ate", "buy", "bought", "find", "found", "talk", "talked", "speak", "spoke",
        "read", "watch", "watched", "attend", "attended", "join", "joined", "play", "played", "try", "tried",
        "行った", "行きました", "行く", "行き", "訪れた", "訪問した", "会った", "会いました",
        "話した", "食べた", "食べました", "買った", "買いました", "見た", "見ました", "参加した",
        "読んだ", "聞いた", "遊んだ", "泊まった", "帰った", "見つけた", "拾った",
    ]

    /// 命中的时间锚（强锚直接算，弱锚要求同句有叙述动词）。
    static func timeAnchor(in text: String) -> String? {
        let compact = SlotResolver.normalize(text)
        // 中日语可用原有连续字匹配；英语保留词界，否则 last week 永远不中，go 会误中 good。
        let words = " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        func matches(_ cue: String) -> Bool {
            if cue.first?.isASCII == true { return words.contains(" \(cue) ") }
            return compact.contains(cue)
        }
        if let strong = anchors.first(where: matches) { return strong }
        guard (narrationVerbs + extraActions).contains(where: matches) else { return nil }
        return weakAnchors.first(where: matches)
    }

    /// 额外动作词：补足口语经历里常见的具体动作（组织/举办/洗完澡/跑步/路过等）。
    /// 只参与「动作」槽位与弱锚共现判断，不改变强锚的命中口径。
    static let extraActions: [String] = [
        "组织", "举办", "主办", "主持", "参与", "表演", "演奏", "弹了", "弹", "唱了", "唱",
        "跳了", "跳舞", "画了", "画", "写了", "写", "拍了", "拍", "拍照", "学了", "学习", "教了",
        "帮助", "帮了", "送了", "送给", "收到", "卖了", "卖", "搬了", "搬家", "装修", "毕业",
        "结婚", "订婚", "离婚", "旅游", "度假", "参观", "拜访", "训练", "练习", "锻炼", "健身",
        "跑步", "跑了", "散步", "走路", "走了走", "走了", "游泳", "游了", "爬山", "露营", "徒步",
        "钓鱼", "做饭", "烤", "烘焙", "照顾", "收养", "领养", "养了", "种了", "修了", "打扫",
        "整理", "庆祝", "换了", "换", "升职", "面试", "完成", "结束", "开始", "路过", "看了",
        "住在", "居住", "来自", "属于", "名叫", "叫做",
        "看过", "听了", "读过", "洗了", "洗", "洗澡", "洗完澡", "洗了澡", "冲澡", "泡澡",
        "睡觉", "睡了", "睡醒", "醒来", "睡着", "起床", "起身", "洗漱", "刷牙", "洗脸",
        "上班", "下班", "上学", "放学", "回家", "回来", "出去", "出门", "休息", "生病", "感冒",
        "康复", "痊愈", "长大", "变老", "聊天", "聊了天", "赢了", "输了", "赢了比赛", "获得",
        "拿到", "发现", "捡到", "到了", "到达", "到家", "开了会", "开会",
        "organized", "organised", "hosted", "held", "joined", "attended", "played", "watched",
        "participated", "volunteered", "ran", "walked", "hiked", "cooked", "baked", "painted",
        "wrote", "sold", "moved", "graduated", "married", "adopted", "rescued", "traveled",
        "travelled", "talked", "spoke", "finished", "started", "won", "got", "received", "lost",
        "made", "built", "fixed", "cleaned", "celebrated", "performed", "sang", "danced", "swam",
        "jogged", "exercised", "showered", "worked", "rested", "arrived", "returned", "woke",
        "left", "lived", "studied", "learned", "learnt", "practiced", "practised", "helped",
        "donated", "raised", "coached", "trained", "took", "gave", "drove", "rode", "flew",
        "grew", "knew", "threw", "wore", "broke", "chose", "forgot", "sent", "kept", "told",
        "brought", "caught", "taught", "drank", "slept",
    ]

    /// 事件四要素：主体 / 动作 / 客体 / 条件。默认四槽齐备才允许写入事件层。
    ///
    /// 两类例外（用户口径）：
    /// - 永恒/习惯性事件（永远、每天、住在…）不需要显式时间条件；
    /// - 不及物/自足动作（洗完澡、睡觉、跑步…）不需要客体。
    ///
    /// 信息量不足的候选不直接入库，而是进等待窗口（`Pending`），等后续轮次补全。
    struct Frame: Equatable {
        let subject: String
        let action: String
        let object: String
        let condition: String
    }

    struct Pending: Equatable {
        let body: String
        let anchor: String
        let actor: String
        let sourceTurn: Int
        let missing: [String]
    }

    enum Extraction {
        case event(MemoryStore.Event)
        case pending(Pending)
        case none
    }

    /// 等待窗口（轮数）：超过这个跨度仍未补全就丢弃。
    static let pendingWindowTurns = 3

    struct ConditionEvidence: Equatable {
        let text: String
        let timeless: Bool
        let permanent: Bool
        let aspect: Bool
    }

    struct WordToken {
        let lower: String
        let raw: String
        let range: Range<String.Index>
    }

    static let lightChineseActions: [String] = ["发生", "出现", "变得", "成为", "感到", "觉得", "是", "有"]
    static let lightEnglishActions: Set<String> = [
        "happen", "happened", "happens", "occur", "occurred", "occurs", "become", "became",
        "feel", "felt", "seem", "seemed", "be", "am", "is", "are", "was", "were",
        "have", "has", "had", "do", "does", "did",
    ]
    static let chineseAgentiveSorted: [String] = {
        var seen = Set<String>()
        var out: [String] = []
        for v in narrationVerbs + extraActions {
            if v.first?.isASCII == true { continue }
            if lightChineseActions.contains(v) { continue }
            if seen.insert(v).inserted { out.append(v) }
        }
        return out.sorted { $0.count > $1.count }
    }()
    static let englishAgentiveSet: Set<String> = {
        var out = Set<String>()
        for v in narrationVerbs + extraActions where v.first?.isASCII == true {
            if lightEnglishActions.contains(v) { continue }
            out.insert(v.lowercased())
        }
        return out
    }()

    static let timelessCues: [String] = [
        "永远", "总是", "每天", "每周", "每月", "每年", "经常", "通常", "向来", "一向",
        "从来", "从不", "老是", "常常", "终生", "一辈子", "天生", "平时", "一般", "一向",
        "always", "every day", "every week", "every month", "every year", "usually", "often",
        "forever", "never", "constantly", "regularly", "normally",
    ]
    static let permanentCues: [String] = [
        "住在", "居住", "来自", "属于", "名叫", "叫做", "工作是", "职业是", "国籍是",
        "live in", "lives in", "lived in", "come from", "comes from", "am from", "is from",
        "work as", "works as", "work at", "works at", "belong to", "is called",
    ]
    static let irregularPast: Set<String> = [
        "went", "ate", "bought", "saw", "found", "met", "spoke", "took", "made", "got", "wrote",
        "ran", "swam", "sang", "won", "built", "held", "sent", "kept", "left", "told", "brought",
        "caught", "taught", "drank", "slept", "woke", "stood", "sat", "came", "felt", "gave",
        "drove", "rode", "flew", "grew", "knew", "threw", "wore", "broke", "chose", "forgot",
    ]
    static let subjectMarkers: [String] = [
        "我们", "咱们", "自己", "大家", "别人", "朋友们", "家人", "有人", "我", "俺", "咱",
        "你", "你们", "他们", "她们", "他", "她",
    ]
    static let chineseTimeWords: [String] = (anchors + weakAnchors + [
        "上午", "下午", "昨晚", "今晚", "明早", "明天", "后天", "刚才", "刚", "刚刚", "最近",
        "平时", "一般", "从前", "以前", "如今", "现在", "这天", "那天", "当晚", "当天",
    ]).sorted { $0.count > $1.count }
    static let chinesePrefixNoise: [String] = [
        "准备", "打算", "想要", "想", "决定", "计划", "本来", "原本", "一直", "经常", "通常",
        "平时", "一般", "常常", "偶尔", "有时", "有时候", "又", "也", "还", "都", "就", "才",
        "已经", "正在", "刚", "刚刚", "最近",
    ].sorted { $0.count > $1.count }

    static let chineseObjectNoiseRaw: [String] = [
        "什么的", "有一天", "一会儿", "一下", "有点儿", "有点", "很多", "许多", "一些", "一切",
        "什么", "这个", "那个", "这种", "那种", "这样", "那样", "这些", "那些", "这里", "那里",
        "这儿", "那儿", "一件", "一个", "一次", "一场", "一种", "一顿", "一家", "一间", "一本",
        "一部", "一首", "一辆", "几位", "几个", "两个", "三个", "一杯", "一碗", "一份", "一条",
        "一张", "一只", "一头", "一群", "一趟", "一回",
        "让我", "让人觉得", "令人", "使我", "叫我", "感到", "觉得", "发现", "东西", "事情",
        "事儿", "事", "活动", "经历", "体验", "感受", "感觉", "心情", "想法", "时刻", "一天",
        "日子", "时光", "地方", "比赛", "赛事", "赛", "会",
        "我们", "你们", "他们", "她们", "咱们", "自己", "我", "你", "他", "她", "它", "大家",
        "有人", "别人", "朋友", "家人",
        "和", "跟", "与", "同", "一起", "在", "到", "去", "了", "着", "过", "的", "地", "得",
        "很", "非常", "特别", "真的", "真", "太", "挺", "蛮", "好", "超级", "十分", "比较",
        "还", "也", "都", "又", "就", "才", "已经", "正在", "最近", "昨天", "前天", "上周",
        "上个月", "去年", "今天", "那天", "上次", "第一次", "刚才", "刚刚", "前阵子", "这周末",
        "上周末", "周末", "早上", "中午", "晚上", "上午", "下午", "今晚", "昨晚",
        "是", "有", "做", "弄", "搞", "玩", "参加", "举办", "发生", "出现", "变成", "成为",
        "显得", "好像", "似乎", "兴奋", "开心", "高兴", "激动", "难过", "伤心", "紧张", "舒服",
        "好玩", "有趣", "意思", "惊喜", "意外", "感动", "生气", "失望", "担心", "害怕", "放松",
        "累", "忙", "不错", "美好", "精彩", "难忘", "幸福", "快乐", "充实", "丰富", "棒",
        "挺好的", "还行", "不知道", "没事", "没什么", "样子", "那样", "这样", "够酷", "很酷", "好酷", "太酷", "炫酷", "棒极了", "漂亮", "好看", "好听", "好吃", "可爱",
    ]
    static let chineseObjectNoise: [String] = chineseObjectNoiseRaw.sorted { $0.count > $1.count }
    static let chineseResidualStop: Set<Swift.Character> = Set(
        "的了着过很太都也又还就才刚已经正在将要会能可却但而并和跟与同及把被让给对向从到在得地是我你他她它们个件场次些点天年月日时分钟秒人赛会事样子儿头们么".map { $0 })
    static let chineseObjectlessPhrases: [String] = [
        "洗澡", "洗完澡", "洗了澡", "冲澡", "泡澡", "睡觉", "睡了觉", "睡午觉", "起床", "起身",
        "洗漱", "刷牙", "洗脸", "洗手", "上厕所", "跑步", "跑了", "散步", "走了走", "走路",
        "游泳", "游了", "锻炼", "健身", "运动", "跳舞", "唱歌", "工作", "上班", "下班", "上学",
        "放学", "回家", "回来", "出去", "出门", "旅行", "旅游", "度假", "毕业", "结婚", "订婚",
        "离婚", "休息", "醒来", "睡着", "生病", "感冒", "康复", "痊愈", "长大", "变老", "聊天",
        "聊了天", "拍照", "弹琴", "演奏", "演出", "表演", "露营", "徒步", "赢了", "输了", "升职",
        "面试", "到了", "到达", "到家", "走了", "睡了", "洗了", "醒来",
    ]
    static let englishObjectlessVerbs: Set<String> = [
        "shower", "showered", "sleep", "slept", "wake", "woke", "exercise", "exercised", "work",
        "worked", "graduate", "graduated", "marry", "married", "travel", "traveled", "travelled",
        "swim", "swam", "run", "ran", "jog", "jogged", "walk", "walked", "dance", "danced", "sing",
        "sang", "arrive", "arrived", "return", "returned", "rest", "rested", "recover", "recovered",
        "volunteer", "volunteered", "participate", "participated", "hike", "hiked", "camp", "camped",
        "woke", "laugh", "laughed", "cry", "cried", "leave", "left",
    ]
    static let englishStopWords: Set<String> = [
        "the", "a", "an", "my", "your", "his", "her", "our", "their", "its", "some", "any", "many",
        "much", "few", "several", "one", "two", "three", "four", "five", "this", "that", "these",
        "those", "another", "other", "very", "really", "quite", "just", "also", "too", "only",
        "even", "still", "already", "then", "back", "again", "all", "both", "each", "every", "no",
        "not", "so", "such", "of", "in", "on", "at", "to", "for", "with", "from", "by", "about",
        "as", "into", "onto", "over", "under", "near", "off", "out", "up", "down", "through",
        "during", "after", "before", "around", "across", "along", "behind", "beside", "between",
        "inside", "outside", "toward", "towards", "without", "within", "against", "among", "beyond",
        "and", "but", "or", "because", "when", "while", "which", "who", "that", "then", "although",
        "though", "if", "i", "we", "you", "he", "she", "they", "it", "me", "us", "him", "them",
        "myself", "ourselves", "himself", "herself", "themselves", "am", "is", "are", "was",
        "were", "be", "been", "being", "have", "has", "had", "do", "does", "did", "will", "would",
        "can", "could", "should", "may", "might", "must", "shall",
    ]
    static let englishPrepositions: Set<String> = [
        "to", "at", "in", "on", "with", "for", "from", "by", "about", "as", "into", "onto", "over",
        "under", "near", "of", "off", "out", "up", "down", "through", "during", "after", "before",
        "around", "across", "along", "behind", "beside", "between", "inside", "outside", "toward",
        "towards", "without", "within", "against", "among", "beyond",
    ]
    static let englishGenericObjects: Set<String> = [
        "thing", "things", "something", "anything", "everything", "nothing", "stuff", "event",
        "events", "experience", "experiences", "day", "days", "time", "times", "moment", "moments",
        "feeling", "feelings", "idea", "ideas", "lot", "lots", "bit", "kind", "sort", "way", "ways",
        "place", "places", "person", "people", "someone", "somebody", "anyone", "anybody", "fun",
        "great", "good", "nice", "amazing", "awesome", "cool", "happy", "sad", "excited", "exciting",
        "interesting", "wonderful", "busy", "okay", "ok", "fine", "bad", "terrible", "tired",
        "stressful", "perfect", "special", "new", "old", "big", "small", "nice",
    ]
    static let englishSubjectWords: Set<String> = [
        "i", "we", "you", "he", "she", "they", "everyone", "someone", "somebody", "people",
        "mother", "mom", "father", "dad", "sister", "brother", "friend", "friends", "wife",
        "husband", "partner", "son", "daughter", "family", "boss", "teacher", "parents", "kids",
        "children",
    ]
    static let englishTimeWords: Set<String> = [
        "yesterday", "today", "recently", "last", "week", "month", "year", "night", "morning",
        "afternoon", "evening", "weekend", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday", "this", "the", "a", "an", "just", "now", "ago", "before",
    ]

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
    }

    static func wordTokens(_ sentence: String) -> [WordToken] {
        var out: [WordToken] = []
        var i = sentence.startIndex
        while i < sentence.endIndex {
            let ch = sentence[i]
            if ch.isASCII && (ch.isLetter || ch == "'") {
                let start = i
                var j = sentence.index(after: i)
                while j < sentence.endIndex {
                    let c = sentence[j]
                    if c.isASCII && (c.isLetter || c == "'") {
                        j = sentence.index(after: j)
                    } else { break }
                }
                let raw = String(sentence[start..<j])
                out.append(WordToken(lower: raw.lowercased(), raw: raw, range: start..<j))
                i = j
            } else {
                i = sentence.index(after: i)
            }
        }
        return out
    }

    static func wordContains(_ lowerSentence: String, word: String) -> Bool {
        let padded = " " + lowerSentence.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        return padded.contains(" \(word) ")
    }

    static func strip(_ text: String, tokens: [String]) -> String {
        var s = text
        for t in tokens where !t.isEmpty && s.contains(t) {
            s = s.replacingOccurrences(of: t, with: "")
        }
        return s
    }

    static func conditionEvidence(in sentence: String, anchor: String?, action: String,
                                  post: String, isCJK: Bool) -> ConditionEvidence {
        var parts: [String] = []
        if let anchor, !anchor.isEmpty { parts.append(anchor) }
        let lower = sentence.lowercased()
        let timelessHit = timelessCues.first { cue in
            if isCJK { return sentence.contains(cue) }
            if cue.contains(" ") { return lower.contains(cue) }
            return wordContains(lower, word: cue)
        }
        if let t = timelessHit { parts.append(t) }
        let permanentHit = permanentCues.first { cue in
            if isCJK { return sentence.contains(cue) }
            if cue.contains(" ") { return lower.contains(cue) }
            return wordContains(lower, word: cue)
        }
        if let p = permanentHit { parts.append(p) }
        var aspectHit: String?
        if isCJK {
            let actionHasAspect = action.contains(where: { "了完过好到".contains($0) })
            let postHasAspect = post.contains("了") || post.contains("过") || post.contains("完")
                || post.contains("起来") || post.contains("下来")
            if actionHasAspect || postHasAspect { aspectHit = "完成态" }
        } else {
            let a = action.lowercased()
            if a.hasSuffix("ed") || irregularPast.contains(a) { aspectHit = "past" }
        }
        if let ah = aspectHit { parts.append(ah) }
        return ConditionEvidence(text: parts.joined(separator: " "),
                                 timeless: timelessHit != nil,
                                 permanent: permanentHit != nil,
                                 aspect: aspectHit != nil)
    }

    static func chineseSubject(prefix: String, actor: String, allowImplicit: Bool) -> String? {
        for marker in subjectMarkers where prefix.contains(marker) { return marker }
        let stripped = strip(prefix, tokens: chineseTimeWords + chinesePrefixNoise)
        let raw = String(stripped.filter { !$0.isWhitespace && !$0.isPunctuation })
        if raw.isEmpty { return allowImplicit ? actor : nil }
        // 寒暄/应答语气词不能冒充主语（「是啊，看到…」）。
        if raw.contains(where: { "啊呀吧呢哦嘛哈嗯诶唉哎喂".contains($0) }) { return nil }
        // 只剩连接词/介词说明主语被省略或缺失（「和来自…」）。
        if raw.allSatisfy({ "和跟与同及并而但且或把被让给对向从到在是有".contains($0) }) { return nil }
        let cleaned = String(raw.filter { ch in
            "很太都也又还就才刚已经正在将要会能可却但而并和跟与同及把被让给对向从到在了着的地得".contains(ch) == false
        })
        if cleaned.isEmpty { return nil }
        return cleaned
    }

    static func concreteChineseObject(in raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cleaned = strip(trimmed, tokens: chineseObjectNoise).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var run = ""
        func evaluate(_ chunk: String) -> String? {
            let t = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            if t.allSatisfy({ !$0.isLetter && !$0.isNumber }) { return nil }
            if t.allSatisfy({ $0.isNumber }) { return nil }
            if t.allSatisfy({ chineseResidualStop.contains($0) || "年月日号时分秒零一二三四五六七八九十百千万两".contains($0) }) {
                return nil
            }
            if t.count == 1, let ch = t.first, chineseResidualStop.contains(ch) { return nil }
            return t
        }
        for ch in cleaned {
            if ch.isWhitespace || ch.isPunctuation {
                if let ev = evaluate(run) { return ev }
                run = ""
            } else {
                run.append(ch)
            }
        }
        return evaluate(run)
    }

    static func firstChineseObject(in post: String) -> String? {
        let cut = post.firstIndex(where: { "，,；;。！!？?、".contains($0) })
        let seg = cut.map { String(post[..<$0]) } ?? post
        return concreteChineseObject(in: seg)
    }

    static let blockedActionNouns: [String] = [
        "演唱会", "音乐会", "音乐节", "画展", "比赛", "锦标赛", "运动会", "游戏", "电影", "演出",
        "图书馆", "咖啡馆", "餐厅", "去年", "过去",
    ]

    static func blockedActionOccurrence(_ sentence: String, _ r: Range<String.Index>,
                                        _ verb: String) -> Bool {
        if verb.hasPrefix("到") {
            let pre = sentence[..<r.lowerBound]
            if let last = pre.last {
                let pair = String(last) + "到"
                if ["收到", "想到", "遇到", "感到", "看到", "听到", "梦到", "料到", "提到",
                    "得到", "做到", "办到", "等到", "受到", "察到", "会到", "悟到", "触到",
                    "及到"].contains(pair) { return true }
            }
            if pre.hasSuffix("注意") || pre.hasSuffix("意识") { return true }
        }
        return false
    }

    static func chineseActionCandidates(in sentence: String) -> [(verb: String, range: Range<String.Index>)] {
        var blocked: [Range<String.Index>] = []
        for noun in blockedActionNouns {
            var start = sentence.startIndex
            while let r = sentence.range(of: noun, range: start..<sentence.endIndex) {
                blocked.append(r)
                start = r.upperBound
            }
        }
        var out: [(verb: String, range: Range<String.Index>)] = []
        for verb in chineseAgentiveSorted {
            guard let r = sentence.range(of: verb) else { continue }
            if blocked.contains(where: { r.lowerBound < $0.upperBound && $0.lowerBound < r.upperBound }) {
                continue
            }
            if blockedActionOccurrence(sentence, r, verb) { continue }
            if let existing = out.first(where: { $0.range.lowerBound == r.lowerBound }) {
                if verb.count > existing.verb.count { out.removeAll { $0.range.lowerBound == r.lowerBound } }
                else { continue }
            }
            out.append((verb, r))
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    static func earliestChineseLight(in sentence: String) -> (verb: String, range: Range<String.Index>)? {
        var best: (String, Range<String.Index>)?
        for verb in lightChineseActions.sorted(by: { $0.count > $1.count }) {
            guard let r = sentence.range(of: verb) else { continue }
            if let b = best {
                if r.lowerBound < b.1.lowerBound || (r.lowerBound == b.1.lowerBound && verb.count > b.0.count) {
                    best = (verb, r)
                }
            } else { best = (verb, r) }
        }
        return best
    }

    static func isObjectless(sentence: String, action: String) -> Bool {
        let lowerAction = action.lowercased()
        if englishObjectlessVerbs.contains(lowerAction) { return true }
        if chineseObjectlessPhrases.contains(action) { return true }
        if containsCJK(action) {
            return chineseObjectlessPhrases.contains { phrase in
                sentence.contains(phrase) && (phrase.contains(action) || action.contains(phrase))
            }
        }
        let lower = sentence.lowercased()
        let phrases = ["took a shower", "take a shower", "takes a shower", "go to bed", "went to bed",
                       "get up", "got up", "wake up", "woke up", "go home", "went home",
                       "come home", "came home"]
        return phrases.contains { lower.contains($0) }
    }

    static func englishSubject(tokens: [WordToken], before verbIndex: Int) -> String? {
        for tok in tokens[..<verbIndex] {
            let w = tok.lower
            if englishTimeWords.contains(w) { continue }
            if englishSubjectWords.contains(w) { return tok.raw }
            if let first = tok.raw.first, first.isUppercase,
               !["yesterday", "today", "recently", "last", "this", "the", "and", "but", "when",
                    "while", "after", "before", "a", "an"].contains(w) {
                return tok.raw
            }
        }
        return nil
    }

    static func englishObject(after verbIndex: Int, tokens: [WordToken], sentence: String) -> String? {
        var content: [String] = []
        var prevEnd = tokens[verbIndex].range.upperBound
        guard verbIndex + 1 < tokens.count else { return nil }
        for k in (verbIndex + 1)..<tokens.count {
            let tok = tokens[k]
            let gap = sentence[prevEnd..<tok.range.lowerBound]
            if gap.contains(",") || gap.contains(";") || gap.contains(".") || gap.contains("!")
                || gap.contains("?") { break }
            prevEnd = tok.range.upperBound
            let w = tok.lower
            if englishPrepositions.contains(w) {
                if content.isEmpty { continue }
                break
            }
            if ["and", "but", "or", "so", "because", "when", "while", "which", "who", "that",
                "then", "although", "though", "if"].contains(w) { break }
            if englishStopWords.contains(w) || englishGenericObjects.contains(w) { continue }
            if w.count <= 1 { continue }
            content.append(tok.raw)
            if content.count >= 4 { break }
        }
        return content.isEmpty ? nil : content.joined(separator: " ")
    }

    static let evaluationCues: [String] = [
        "太棒", "很棒", "真好", "太好了", "不错", "好棒", "真棒", "太赞", "太酷", "好酷", "厉害",
        "开心", "高兴", "难过", "伤心", "兴奋", "激动", "舒服", "很累", "好累", "挺累", "糟糕", "太糟",
        "遗憾", "可惜", "吓人", "可怕", "搞笑", "有趣", "无聊", "完美", "精彩", "难忘", "美极了",
        "够酷", "很酷", "好酷", "太酷", "酷", "棒极了", "很棒", "好棒", "真棒", "厉害", "炫酷",
        "漂亮", "好看", "好听", "好吃", "可爱", "帅", "牛",
        "great", "awesome", "amazing", "wonderful", "perfect", "terrible", "excited",
        "boring", "funny",
    ]

    static func firstPostSegment(_ post: String) -> String {
        let cut = post.firstIndex(where: { "，,；;。！!？?、".contains($0) })
        return cut.map { String(post[..<$0]) } ?? post
    }

    static func containsEvaluation(_ text: String) -> Bool {
        let lower = text.lowercased()
        return evaluationCues.contains { cue in
            if cue.first?.isASCII == true { return wordContains(lower, word: cue) }
            return text.contains(cue)
        }
    }

    static func chineseFrame(in sentence: String, speaker: FactExtractor.Speaker,
                             anchor: String?) -> (Frame?, [String], Bool) {
        let actor = speaker == .assistant ? "Selen" : "用户"
        let candidates = chineseActionCandidates(in: sentence)
        var bestMissing: [String]?
        for cand in candidates {
            let prefix = String(sentence[..<cand.range.lowerBound])
            let post = String(sentence[cand.range.upperBound...])
            guard let subject = chineseSubject(prefix: prefix, actor: actor, allowImplicit: true) else {
                if bestMissing == nil { bestMissing = ["subject"] }
                continue
            }
            let object = firstChineseObject(in: post)
            let objectless = isObjectless(sentence: sentence, action: cand.verb)
            let evaluative = containsEvaluation(firstPostSegment(post))
            let objectOK = object != nil || (objectless && !evaluative)
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: cand.verb,
                                             post: post, isCJK: true)
            var missing: [String] = []
            if !objectOK { missing.append("object") }
            if evidence.text.isEmpty { missing.append("condition") }
            if missing.isEmpty {
                let objectlessFinal = isObjectless(sentence: sentence, action: cand.verb)
                let unanchoredAllowed = evidence.timeless || evidence.permanent
                    || (evidence.aspect && objectlessFinal)
                return (Frame(subject: subject, action: cand.verb, object: object ?? "（无）",
                              condition: evidence.text), [], unanchoredAllowed)
            }
            if bestMissing == nil || missing.count < (bestMissing?.count ?? 99) { bestMissing = missing }
        }
        if !candidates.isEmpty { return (nil, bestMissing ?? ["object"], false) }
        var missing = ["action"]
        if let light = earliestChineseLight(in: sentence) {
            let prefix = String(sentence[..<light.range.lowerBound])
            let post = String(sentence[light.range.upperBound...])
            if chineseSubject(prefix: prefix, actor: actor, allowImplicit: false) == nil {
                missing.insert("subject", at: 0)
            }
            if firstChineseObject(in: post) == nil && !isObjectless(sentence: sentence, action: light.verb) {
                missing.append("object")
            }
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: light.verb,
                                             post: post, isCJK: true)
            if evidence.text.isEmpty { missing.append("condition") }
        } else {
            missing.append("object")
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: "", post: sentence,
                                             isCJK: true)
            if evidence.text.isEmpty { missing.append("condition") }
        }
        return (nil, missing, false)
    }

    static func englishFrame(in sentence: String, speaker: FactExtractor.Speaker,
                             anchor: String?) -> (Frame?, [String], Bool) {
        let tokens = wordTokens(sentence)
        for (idx, tok) in tokens.enumerated() where englishAgentiveSet.contains(tok.lower) {
            let post = String(sentence[tok.range.upperBound...])
            let subject = englishSubject(tokens: tokens, before: idx)
            let object = englishObject(after: idx, tokens: tokens, sentence: sentence)
            let objectless = isObjectless(sentence: sentence, action: tok.lower)
            let evaluative = containsEvaluation(firstPostSegment(post))
            let objectOK = object != nil || (objectless && !evaluative)
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: tok.lower,
                                             post: post, isCJK: false)
            var missing: [String] = []
            if subject == nil { missing.append("subject") }
            if !objectOK { missing.append("object") }
            if evidence.text.isEmpty { missing.append("condition") }
            if missing.isEmpty {
                let objectlessFinal = isObjectless(sentence: sentence, action: tok.lower)
                let unanchoredAllowed = evidence.timeless || evidence.permanent
                    || (evidence.aspect && objectlessFinal)
                return (Frame(subject: subject ?? "", action: tok.lower,
                              object: object ?? "（无）", condition: evidence.text), [],
                        unanchoredAllowed)
            }
        }
        var missing: [String] = []
        if let lightIdx = tokens.firstIndex(where: { lightEnglishActions.contains($0.lower) }) {
            let light = tokens[lightIdx]
            if englishSubject(tokens: tokens, before: lightIdx) == nil { missing.append("subject") }
            missing.append("action")
            let post = String(sentence[light.range.upperBound...])
            let object = englishObject(after: lightIdx, tokens: tokens, sentence: sentence)
            if object == nil && !isObjectless(sentence: sentence, action: light.lower) {
                missing.append("object")
            }
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: light.lower,
                                             post: post, isCJK: false)
            if evidence.text.isEmpty { missing.append("condition") }
        } else {
            missing.append("action")
            if tokens.isEmpty { missing.append("subject") }
            missing.append("object")
            let evidence = conditionEvidence(in: sentence, anchor: anchor, action: "", post: sentence,
                                             isCJK: false)
            if evidence.text.isEmpty { missing.append("condition") }
        }
        return (nil, missing, false)
    }

    /// 语法四要素校验（主体/动作/客体/条件 + 两类例外）。
    /// `unanchoredAllowed` 只对「永恒/习惯」「永久状态」「自足动作 + 完成态」放行无时间锚句。
    static func grammarFrame(in sentence: String, speaker: FactExtractor.Speaker,
                             anchor: String? = nil) -> (frame: Frame?, missing: [String],
                                                        unanchoredAllowed: Bool) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, ["subject", "action", "object", "condition"], false)
        }
        let resolvedAnchor = anchor ?? timeAnchor(in: trimmed)
        let hasCJK = containsCJK(trimmed)
        if hasCJK {
            return chineseFrame(in: trimmed, speaker: speaker, anchor: resolvedAnchor)
        }
        return englishFrame(in: trimmed, speaker: speaker, anchor: resolvedAnchor)
    }

    private static func makeEvent(body: String, anchor: String?, speaker: FactExtractor.Speaker,
                                  at: String, sourceTurn: Int, eid: String?) -> MemoryStore.Event {
        let actor = speaker == .assistant ? "selen" : "user"
        let line = (actor == "selen" ? "Selen：" : "用户：") + body
        let id = eid ?? {
            var hasher = Hasher()
            hasher.combine(actor); hasher.combine(body); hasher.combine(sourceTurn)
            return "e" + String(format: "%016llx", UInt64(bitPattern: Int64(hasher.finalize())))
        }()
        return MemoryStore.Event(eid: id, at: at, actor: actor, text: line,
                                 sourceTurn: sourceTurn, kind: anchor ?? "", embedding: nil)
    }

    /// 一段话 → 事件候选。
    ///
    /// 四要素齐备 → 事件；命中时间锚但信息量不足 → 等待窗口候选；都不是 → nil。
    /// 242 字上限按小句判断，不按整轮截断；长轮里的短经历仍可独立入事件层。
    static func extractWithStatus(_ text: String, speaker: FactExtractor.Speaker,
                                  at: String, sourceTurn: Int, eid: String? = nil) -> Extraction {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        var pendingCandidate: Pending?
        for sentence in declarativeClauses(trimmed) where sentence.count <= 240 {
            guard sentence.count >= 4 else { continue }
            let anchor = timeAnchor(in: sentence)
            let result = grammarFrame(in: sentence, speaker: speaker, anchor: anchor)
            if result.frame != nil, anchor != nil || result.unanchoredAllowed {
                let ev = makeEvent(body: sentence, anchor: anchor, speaker: speaker,
                                   at: at, sourceTurn: sourceTurn, eid: eid)
                return .event(ev)
            }
            if let anchor, pendingCandidate == nil {
                let actor = speaker == .assistant ? "selen" : "user"
                pendingCandidate = Pending(body: sentence, anchor: anchor, actor: actor,
                                           sourceTurn: sourceTurn, missing: result.missing)
            }
        }
        return pendingCandidate.map { .pending($0) } ?? .none
    }

    /// 兼容旧调用：只返回已经四要素齐备的事件；等待窗口候选不进库。
    static func extract(_ text: String, speaker: FactExtractor.Speaker,
                        at: String, sourceTurn: Int, eid: String? = nil) -> MemoryStore.Event? {
        if case let .event(ev) = extractWithStatus(text, speaker: speaker, at: at,
                                                   sourceTurn: sourceTurn, eid: eid) {
            return ev
        }
        return nil
    }

    private static func clarificationObject(in clause: String) -> String? {
        var s = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixCues = ["具体是", "其实是", "内容是", "主题是", "就是", "比如", "例如", "像是",
                          "关于", "叫做", "叫", "是"]
        for cue in prefixCues {
            if s.hasPrefix(cue) {
                s = String(s.dropFirst(cue.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        guard !s.isEmpty else { return nil }
        if containsCJK(s) {
            if let obj = concreteChineseObject(in: s) { return obj }
            return nil
        }
        let tokens = wordTokens(s)
        let content = tokens.filter { tok in
            let w = tok.lower
            return !englishStopWords.contains(w) && !englishGenericObjects.contains(w) && w.count > 1
        }.map(\.raw)
        return content.isEmpty ? nil : content.joined(separator: " ")
    }

    private static func mergedBody(_ pendingBody: String, _ clause: String) -> String {
        let combined = pendingBody + "，" + clause
        return combined.count <= 240 ? combined : String(combined.prefix(240))
    }

    /// 后续轮次补全等待窗口里的候选；只接受能补出具体客体/动作的句子。
    static func completePending(_ pending: Pending, with text: String, speaker: FactExtractor.Speaker,
                                at: String, sourceTurn: Int, eid: String? = nil) -> MemoryStore.Event? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clauses = declarativeClauses(trimmed).filter { $0.count <= 240 && timeAnchor(in: $0) == nil }
        guard !clauses.isEmpty else { return nil }
        let coreMissing = pending.missing.contains("action") || pending.missing.contains("subject")
        if coreMissing, sourceTurn - pending.sourceTurn <= 1 {
            for clause in clauses where !containsEvaluation(clause) {
                let result = grammarFrame(in: clause, speaker: speaker, anchor: pending.anchor)
                if result.frame != nil {
                    return makeEvent(body: mergedBody(pending.body, clause), anchor: pending.anchor,
                                     speaker: speaker, at: at, sourceTurn: sourceTurn, eid: eid)
                }
            }
        }
        if pending.missing.contains("object") {
            let cuePrefixes = ["其实是", "具体是", "也就是", "就是说", "主题是", "内容是", "比如", "例如",
                               "像是", "就是", "叫做", "叫", "是"]
            let ackPrefixes = ["是啊", "是的", "是呀", "对的", "对了", "好吧", "好的", "好啊", "好呀",
                               "嗯", "哦", "哈哈", "谢谢", "没错", "当然", "真的", "太", "很", "真",
                               "不", "没", "别", "可以", "应该", "可能", "好像", "感觉", "我觉"]
            for clause in clauses {
                let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count <= 28,
                      !trimmed.contains("，"), !trimmed.contains(","), !trimmed.contains("；"),
                      !trimmed.contains(";") else { continue }
                if ackPrefixes.contains(where: { trimmed.hasPrefix($0) }) { continue }
                let hasVague = ["天气", "心情", "感觉", "不知道", "算了", "没事", "挺好的", "还行",
                                "谢谢", "哈哈"]
                    .contains { trimmed.contains($0) }
                if hasVague { continue }
                guard cuePrefixes.contains(where: { trimmed.hasPrefix($0) }) else { continue }
                if let obj = clarificationObject(in: trimmed), obj.count >= 2 {
                    return makeEvent(body: mergedBody(pending.body, clause), anchor: pending.anchor,
                                     speaker: speaker, at: at, sourceTurn: sourceTurn, eid: eid)
                }
            }
        }
        return nil
    }

    /// 保留句末标点直到判完问句（包括 `!?`）。只丢这一句，不丢同轮的独立叙述。
    /// 不在逗号处切，保留「昨天我去旧书店，淘到一本画册」的完整来源。
    private static func declarativeClauses(_ text: String) -> [String] {
        let enders = "。！？!?；;"
        var out: [String] = []
        var start = text.startIndex
        var i = start
        func append(upTo end: String.Index) {
            let body = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { out.append(body) }
        }
        while i < text.endIndex {
            let ch = text[i]
            let next = text.index(after: i)
            if ch.isNewline {
                append(upTo: i)
                start = next
                i = next
                continue
            }
            let periodAtEnd = ch == "." && (next == text.endIndex || text[next].isWhitespace
                                             || enders.contains(text[next]))
            guard enders.contains(ch) || periodAtEnd else { i = next; continue }

            var end = next
            var question = ch == "?" || ch == "？"
            while end < text.endIndex, enders.contains(text[end]) {
                let mark = text[end]
                if mark == "?" || mark == "？" { question = true }
                end = text.index(after: end)
            }
            if !question { append(upTo: i) }
            start = end
            i = end
        }
        append(upTo: text.endIndex)
        return out
    }
}
