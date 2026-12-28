import Foundation

@main
struct SummaryRankingHarness {
    static func main() throws {
        if CommandLine.arguments.count > 1 {
            MemoryTaxonomy.resourceDirectory = URL(fileURLWithPath: CommandLine.arguments[1],
                                                    isDirectory: true)
        }
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        // LoCoMo conv-26:q126-24ed5e89282b: four unmodified rows from the sealed
        // final DB, the smallest subset retaining its three leading BM25 ranks.
        let store = try MemoryStore(path: ":memory:")
        try insert(store, start: 73, end: 80, at: "2023-07-03 13:36", text: #"73 U:Thanks, Melanie. It really mattered. My own journey and the support I got made a huge diff… 74 A:Wow, Caroline! You've gained so much from your own experience. Your passion and hard work … 75 U:Thanks, Melanie! Your kind words mean a lot. 76 A:Congrats Caroline! Good on you for going after what you really care about. 77 U:Since we last spoke, some big things have happened. Last week I went to an LGBTQ+ pride pa… 78 A:Wow, Caroline, sounds like the parade was an awesome experience! It's great to see the lov… 79 U:Thanks, Mel! It really motivated me for sure. Talking to the community made me want to use… 80 A:Wow, Caroline! That's great! I just signed up for a pottery class yesterday. It's like the…"#)
        try insert(store, start: 193, end: 200, at: "2023-07-20 20:56", text: #"193 A:Hey Caroline! Good to talk to you again. What's up? Anything new since last time? 194 U:Hey Mel! A lot's happened since we last chatted - I just joined a new LGBTQ activist grou… 195 A:That's awesome, Caroline! Glad to hear you found a great group where you can have an impa… 196 U:Thanks, Melanie! It's awesome to have our own platform to be ourselves and support others… 197 A:Wow, Caroline, your group sounds awesome! Supporting each other and making good things ha… 198 U:Last weekend our city held a pride parade! So many people marched through the streets wav… 199 A:Wow, fantastic, Caroline! Bet the atmosphere was incredible. Oh yeah, we went to the beac… 200 U:Sounds fun! What was the best part? Do you do it often with the kids?"#)
        try insert(store, start: 233, end: 240, at: "2023-08-17 13:50", text: #"233 U:Hey Mel! How're ya doin'? Recently, I had a not-so-great experience on a hike. I ran into… 234 A:Hey Caroline, sorry about the hike. It sucks when people are so closed-minded. Strong sup… 235 U:Sure thing, Melanie! Can't wait to see your pottery project.  I'm happy you found somethi… 236 A:Here it is. Pretty proud of it! It was a great experience. Thoughts? 237 U:That bowl is awesome, Mel! What gave you the idea for all the colors and patterns? 238 A:Thanks, Caroline! I'm obsessed with those, so I made something to catch the eye and make … 239 U:That's amazing! You put so much effort and passion into it. Your creativity really shines… 240 A:Thanks, Caroline! Your words really mean a lot. I've always felt a strong connection to a…"#)
        try insert(store, start: 257, end: 264, at: "2023-08-25 13:33", text: #"257 A:Yeah, it's normal to be both excited and nervous with a big decision. And thanks for aski… 258 U:He's so cute! What’s the funniest thing Oliver's done? And sure, check out this pic of hi… 259 A:Oliver's hilarious! He hid his bone in my slipper once! Cute, right? Almost as silly as w… 260 U:That's so funny! I used to go horseback riding with my dad when I was a kid, we'd go thro… 261 A:Wow, that sounds great - I agree, they're awesome. Here's a photo of my horse painting I … 262 U:Wow, Melanie, that's amazing! Love all the details and how you got the horse's grace and … 263 A:Thanks, Caroline! Glad you like it. Yeah, I love to. It's peaceful and special. Horses ha… 264 U:Painting's great for expressing myself. I love creating art! Here's a recent self-portrai…"#)
        let query = "What activity did Caroline used to do with her dad?"
        let retriever = try MemoryRetriever(store: store, taxonomy: nil)
        let pool = try store.searchSummaries(query, limit: MemoryRetriever.Options().overFetch).map(\.sid)
        check(pool == ["s233_240", "s193_200", "s257_264", "s73_80"], "raw FTS pool/order is held fixed: \(pool)")
        let hits = try retriever.retrieveContext(query)
        check(hits.count == 4 && hits.allSatisfy { $0.kind == .episode }, "up to four summary slots")
        let rendered = MemoryPrompt.renderContextContent(hits)
        check(rendered.contains("I used to go horseback riding with my dad"),
              "rank-3 gold quote reaches [检索结果]; got \(hits.map(\.label))")

        // A query containing CJK uses the character n-gram reranker, which also
        // keeps the English content words from a mixed-language question.
        let mixed = query + " 中文"
        let mixedPool = try store.searchSummaries(mixed, limit: 200).map(\.sid)
        let mixedHits = try retriever.retrieveSummaries(mixed, limit: 4)
        check(mixedPool.count == 4 && mixedHits.first?.label == "第257-264轮" &&
              mixedHits.first?.text.contains("horseback riding") == true,
              "mixed-language query ranks the gold horseback-riding summary first")

        // The old trigram path sees both blocks, but neither has the whole word.
        // A non-ASCII letter/mark adjacent to ASCII is not a word boundary.
        let partials = try MemoryStore(path: ":memory:")
        try insert(partials, start: 1, end: 8, at: "", text: "catalogue catalogé catalog\u{301} catalog2 中catalog")
        try insert(partials, start: 9, end: 16, at: "", text: "The uncataloged pieces were collected.")
        let partialQuery = "catalog"
        let partialHits = try MemoryRetriever(store: partials, taxonomy: nil).retrieveSummaries(partialQuery)
        check(partialHits.count == 2 && partialHits.map(\.score) == [0.0, 0.0],
              "trigram-only matches do not get a whole-word bonus")

        // CJK reranker: stopwords/measure words do not drown the content terms,
        // and date tokens match summary metadata even when FTS finds no trigram.
        let zh = try MemoryStore(path: ":memory:")
        try insert(zh, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 U:今天在家读书。 2 A:不错。")
        try insert(zh, start: 9, end: 16, at: "2023-08-14 14:24",
                   text: "9 U:上周去海边看日落。 10 A:真好。")
        let zhRetriever = try MemoryRetriever(store: zh, taxonomy: nil)
        let august = try zhRetriever.retrieveSummaries("8月有什么安排？")
        check(august.count == 2 && august.first?.label == "第9-16轮",
              "CJK reranker uses summary date metadata when FTS has no literal match; adjacent fallback block stays behind")
        let borrowed = try zhRetriever.retrieveSummaries("我借了什么书？")
        check(borrowed.count == 2 && borrowed.first?.label == "第1-8轮",
              "CJK reranker keeps the content-term summary; adjacent fallback block stays behind")

        // Speaker names repeat in nearly every block; remove their characters/bigrams
        // from the rerank terms so addressee noise cannot outvote the topic.
        let namedSummaries = [
            MemoryStore.Summary(sid: "s1_8", at: "", fromTurn: 1, toTurn: 8, coversTurns: "1-8",
                                text: "1 A:嘿，卡罗琳！最近怎么样？ 2 U:我很好。"),
            MemoryStore.Summary(sid: "s9_16", at: "", fromTurn: 9, toTurn: 16, coversTurns: "9-16",
                                text: "9 A:嘿，卡罗琳！好久不见。 10 U:我在准备演出。"),
            MemoryStore.Summary(sid: "s17_24", at: "", fromTurn: 17, toTurn: 24, coversTurns: "17-24",
                                text: "17 A:嘿，卡罗琳！再见。 18 U:再见。"),
            MemoryStore.Summary(sid: "s25_32", at: "", fromTurn: 25, toTurn: 32, coversTurns: "25-32",
                                text: "25 U:跨性别身份让我更勇敢。 26 A:真好。"),
        ]
        let speakerTerms = MemoryRetriever.summarySpeakerTerms(from: namedSummaries)
        check(speakerTerms.contains("卡罗琳") && speakerTerms.contains("卡罗") &&
              speakerTerms.contains("卡") && !speakerTerms.contains("身份"),
              "addressee names expand to their chars/bigrams for rerank filtering")
        check(MemoryRetriever.summarySpeakerTerms(from: Array(namedSummaries.prefix(2))).isEmpty,
              "speaker name detection needs at least three candidate blocks")

        // Two expansion terms clear the fallback anchor; a lone expansion term stays out.
        let expansionStore = try MemoryStore(path: ":memory:")
        try insert(expansionStore, start: 1, end: 8, at: "",
                   text: "1 U:我喜欢弹钢琴，也学吉他。 2 A:真好。")
        let expansionHits = try MemoryRetriever(store: expansionStore, taxonomy: nil)
            .retrieveSummaries("乐器", limit: 2)
        check(expansionHits.count == 1 && expansionHits.first?.label == "第1-8轮",
              "two semantic-expansion matches rescue a fallback summary")
        let loneExpansionStore = try MemoryStore(path: ":memory:")
        try insert(loneExpansionStore, start: 1, end: 8, at: "",
                   text: "1 U:我有一架钢琴。 2 A:真好。")
        let loneExpansionHits = try MemoryRetriever(store: loneExpansionStore, taxonomy: nil)
            .retrieveSummaries("乐器", limit: 2)
        check(loneExpansionHits.isEmpty,
              "a single semantic-expansion match does not rescue a fallback summary")

        // Fallback-only exact score ties prefer the newer summary.
        let tiedStore = try MemoryStore(path: ":memory:")
        try insert(tiedStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 U:我们去露营。 2 A:好。")
        try insert(tiedStore, start: 9, end: 16, at: "2023-08-14 14:24",
                   text: "9 U:我们去露营。 10 A:好。")
        let tiedHits = try MemoryRetriever(store: tiedStore, taxonomy: nil)
            .retrieveSummaries("露营", limit: 2)
        check(tiedHits.map(\.label) == ["第9-16轮", "第1-8轮"],
              "equal-score fallback summaries keep the newer one first")

        // Why-questions prefer a causal summary even over a newer tie on the same terms.
        let whyStore = try MemoryStore(path: ":memory:")
        try insert(whyStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 U:因为热爱，我 想 开 舞 蹈 工 作 室。 2 A:好。")
        try insert(whyStore, start: 9, end: 16, at: "2023-08-14 14:24",
                   text: "9 U:我 想 开 舞 蹈 工 作 室。 10 A:好。")
        let whyHits = try MemoryRetriever(store: whyStore, taxonomy: nil)
            .retrieveSummaries("为什么开舞蹈工作室？", limit: 1)
        check(whyHits.map(\.label) == ["第1-8轮"],
              "why question boosts the summary with a causal clause")

        // Sentence role alignment: an aligned subject/action/object/condition sentence
        // outranks a newer block whose matching sentence belongs to the other speaker.
        let roleStore = try MemoryStore(path: ":memory:")
        try insert(roleStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 U:我参加露营活动。 2 A:真好。")
        try insert(roleStore, start: 9, end: 16, at: "2023-08-14 14:24",
                   text: "9 A:我参加露营活动。 10 U:真好。")
        try insert(roleStore, start: 17, end: 24, at: "2023-07-05 13:36",
                   text: "17 A:嘿，卡罗琳！最近怎么样？ 18 U:嘿，梅尔！我很好。")
        try insert(roleStore, start: 25, end: 32, at: "2023-07-06 13:36",
                   text: "25 A:嘿，卡罗琳！好久不见。 26 U:嘿，梅尔！再见。")
        try insert(roleStore, start: 33, end: 40, at: "2023-07-07 13:36",
                   text: "33 A:嘿，卡罗琳！早上好。 34 U:嘿，梅尔！早上好。")
        let roleHits = try MemoryRetriever(store: roleStore, taxonomy: nil)
            .retrieveSummaries("卡罗琳参加什么活动？", limit: 2)
        check(roleHits.first?.label == "第1-8轮" && roleHits.count == 2,
              "role gate prefers the subject-aligned older block over the misaligned newer block: \(roleHits.map(\.label))")

        let conditionStore = try MemoryStore(path: ":memory:")
        try insert(conditionStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 U:昨天在书房喝咖啡时读了一本书。 2 A:好。")
        try insert(conditionStore, start: 9, end: 16, at: "2023-08-14 14:24",
                   text: "9 U:昨天在书房喝茶。 10 A:我去喝咖啡了。")
        try insert(conditionStore, start: 17, end: 24, at: "2023-07-05 13:36",
                   text: "17 U:今天在公园散步。 18 A:好。")
        let conditionHits = try MemoryRetriever(store: conditionStore, taxonomy: nil)
            .retrieveSummaries("昨天在书房喝咖啡时做了什么？", limit: 2)
        check(conditionHits.first?.label == "第1-8轮",
              "role gate prefers the block whose action/object/condition share one sentence: \(conditionHits.map(\.label))")

        // 句式注意力：客体是问句焦点（“研究了什么”）时，客体权重排第一，空客体的
        // “做些研究了”被压低，带客体信息的“研究收养机构”排到首块。
        let attentionStore = try MemoryStore(path: ":memory:")
        try insert(attentionStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 A:嘿，卡罗琳！最近怎么样？ 2 U:我很好。")
        try insert(attentionStore, start: 9, end: 16, at: "2023-07-04 13:36",
                   text: "9 A:嘿，卡罗琳！好久不见。 10 U:我在准备演出。")
        try insert(attentionStore, start: 17, end: 24, at: "2023-07-05 13:36",
                   text: "17 A:嘿，卡罗琳！放松和表达自我很关键。 18 U:完全同意，梅尔。好了，我要去做些研究了。")
        try insert(attentionStore, start: 25, end: 32, at: "2023-07-06 13:36",
                   text: "25 A:哇，卡罗琳！太棒了。 26 U:我在研究收养机构——给需要的孩子一个充满爱的家，一直是我的梦想。")
        try insert(attentionStore, start: 33, end: 40, at: "2023-07-07 13:36",
                   text: "33 A:嘿，卡罗琳！祝你今天愉快。 34 U:谢谢你，梅尔。")
        let attentionHits = try MemoryRetriever(store: attentionStore, taxonomy: nil)
            .retrieveContext("卡罗琳研究了什么？", compact: true).filter { $0.kind == .episode }
        check(attentionHits.first?.label == "第25-32轮" &&
              attentionHits.first?.selectedText?.contains("收养机构") == true,
              "sentence-attention ranks the summary with object-bearing research first: \(attentionHits.map { ($0.label, $0.selectedText ?? "") })")

        // 同一句式换用新的人名/动作/客体仍成立，不依赖具体词。
        let generalAttentionStore = try MemoryStore(path: ":memory:")
        try insert(generalAttentionStore, start: 1, end: 8, at: "2023-07-03 13:36",
                   text: "1 A:嘿，小林！最近怎么样？ 2 U:我很好。")
        try insert(generalAttentionStore, start: 9, end: 16, at: "2023-07-04 13:36",
                   text: "9 A:嘿，小林！好久不见。 10 U:我在准备演出。")
        try insert(generalAttentionStore, start: 17, end: 24, at: "2023-07-05 13:36",
                   text: "17 A:嘿，小林！先休息一下。 18 U:好了，我要去做些调查了。")
        try insert(generalAttentionStore, start: 25, end: 32, at: "2023-07-06 13:36",
                   text: "25 A:哇，小林！真不错。 26 U:我昨天调查了本地图书馆的开放时间。")
        try insert(generalAttentionStore, start: 33, end: 40, at: "2023-07-08 13:36",
                   text: "33 A:嘿，小林！再见。 34 U:再见。")
        let generalAttentionHits = try MemoryRetriever(store: generalAttentionStore, taxonomy: nil)
            .retrieveContext("小林调查了什么？", compact: true).filter { $0.kind == .episode }
        check(generalAttentionHits.first?.label == "第25-32轮" &&
              generalAttentionHits.first?.selectedText?.contains("本地图书馆") == true,
              "sentence-attention generalizes to unseen names/actions/objects: \(generalAttentionHits.map { ($0.label, $0.selectedText ?? "") })")

        // 摘要片段回答常依赖上一轮问句；选中答复时把同块或上一块紧邻的问句作为「上文」补回，
        // 避免「继续学业，并看看职业选择」脱离「接下来打算做什么？」单独出现。
        let contextStore = try MemoryStore(path: ":memory:")
        try insert(contextStore, start: 1, end: 8, at: "2023-05-08 13:56",
                   text: "1 A:嘿，卡罗琳！最近怎么样？ 2 U:我很好。 7 U:这个互助小组让我感到被接纳。 8 A:真的很棒。你很有勇气。接下来打算做什么？")
        try insert(contextStore, start: 9, end: 16, at: "2023-05-25 13:14",
                   text: "9 U:我打算继续学业，并看看职业选择，这挺令人兴奋的！ 10 A:哇，卡罗琳！你在考虑什么样的工作？有什么特别吸引你的吗？ 11 U:我想做心理咨询或心理健康方面的工作——我很想帮助那些有类似困扰的人。 12 A:你会成为一名很棒的心理咨询师！")
        try insert(contextStore, start: 17, end: 24, at: "2023-06-01 10:00",
                   text: "17 A:嘿，卡罗琳！再见。 18 U:再见。")
        let contextHits = try MemoryRetriever(store: contextStore, taxonomy: nil)
            .retrieveContext("卡罗琳在教育方面可能追求哪些领域？", compact: true)
            .filter { $0.kind == .episode }
        let contextText = contextHits.first?.selectedText ?? ""
        check(contextHits.first?.label == "第9-16轮" &&
              contextText.contains("继续学业") &&
              contextText.contains("接下来打算做什么？") &&
              contextText.contains("你在考虑什么样的工作？"),
              "compact summary restores preceding questions around an answer: \(contextHits.map { ($0.label, $0.selectedText ?? "") })")
        check(contextText.hasPrefix("9 用户：我打算继续学业") && contextText.contains("（上文："),
              "restored context follows the raw answer with speaker and keeps the answer first: \(contextText)")

        // English synonym expansion maps a query concept onto the summary's concrete term.
        let synonymStore = try MemoryStore(path: ":memory:")
        try insert(synonymStore, start: 1, end: 8, at: "2023-07-01 10:00",
                   text: "1 U:I bought a new guitar yesterday. 2 A:Great!")
        try insert(synonymStore, start: 9, end: 16, at: "2023-07-02 10:00",
                   text: "9 U:I bought a new sweater yesterday. 10 A:Nice!")
        let synonymHits = try MemoryRetriever(store: synonymStore, taxonomy: nil)
            .retrieveSummaries("What instrument did I buy?", limit: 2)
        check(synonymHits.count == 2 && synonymHits.first?.label == "第1-8轮" &&
              synonymHits.first?.text.contains("guitar") == true,
              "English query synonym expansion lifts the concrete instrument summary: \(synonymHits.map(\.label))")

        // Default context capacity uses the unchanged character budgets to carry
        // more than the old twelve candidates instead of leaving most of the
        // summary/event budget unused.
        let capacityStore = try MemoryStore(path: ":memory:")
        let activities = ["露营", "徒步", "游泳", "钓鱼"]
        for index in 0..<40 {
            let start = 1 + index * 8
            let activity = activities[index % activities.count]
            try insert(capacityStore, start: start, end: start + 7, at: "",
                       text: "\(start) U:我们去\(activity)。 \(start + 1) A:好。")
        }
        let capacityRetriever = try MemoryRetriever(store: capacityStore, taxonomy: nil)
        let capacityHits = try capacityRetriever.retrieveContext("露营 徒步 游泳 钓鱼")
        let capacitySummaries = capacityHits.filter { $0.kind == .episode }
        check(capacitySummaries.count == 40,
              "default context returns forty summary candidates: \(capacitySummaries.count)")
        let capacityRendered = MemoryPrompt.renderContextContentWithStats(capacityHits)
        check(capacityRendered.memorySummaryLines == 40 &&
              capacityRendered.text.count <= MemoryPrompt.defaultSummaryBudget,
              "short summaries render past twelve lines within the unchanged character budget")
        let compactHits = try capacityRetriever.retrieveContext("露营 徒步 游泳 钓鱼", compact: true)
        let compactSummaries = compactHits.filter { $0.kind == .episode }
        check(compactSummaries.count == 16,
              "adaptive compact context expands to sixteen summary candidates: \(compactSummaries.count)")
        check(compactSummaries.first?.selectedText != nil,
              "compact summary carries selected pieces")
        let compactRendered = MemoryPrompt.renderContextContentWithStats(compactHits)
        check(compactRendered.memorySummaryLines == 16,
              "adaptive compact summary renders sixteen lines: \(compactRendered.memorySummaryLines)")

        let orderStore = try MemoryStore(path: ":memory:")
        try insert(orderStore, start: 1, end: 8, at: "", text: "1 U:陶艺课让我平静。 2 A:真好。")
        try orderStore.upsertEvent(.init(eid: "ev-order", at: "2023-07-01 10:00", actor: "user",
                                         text: "昨天去了陶艺课", sourceTurn: 1, kind: "昨天", embedding: nil))
        let orderHits = try MemoryRetriever(store: orderStore, taxonomy: nil).retrieveContext("陶艺课", compact: true)
        let orderKinds = orderHits.map(\.kind)
        check(orderKinds.first == .episode && orderKinds.contains(.event),
              "compact CJK context renders matching summaries before events: \(orderKinds)")

        let pieceStore = try MemoryStore(path: ":memory:")
        try insert(pieceStore, start: 1, end: 8, at: "",
                   text: "1 U:嗯，挺好的。 2 A:露营 徒步 游泳 钓鱼 真好。")
        let pieceHits = try MemoryRetriever(store: pieceStore, taxonomy: nil)
            .retrieveContext("露营 徒步 游泳 钓鱼", compact: true)
        let selected = pieceHits.first { $0.kind == .episode }?.selectedText ?? ""
        check(selected.hasPrefix("2 助手：露营 徒步 游泳 钓鱼 真好。"),
              "compact episode emits selected raw pieces with speaker by relevance score: \(selected)")

        let eventStore = try MemoryStore(path: ":memory:")
        for index in 0..<20 {
            let day = String(format: "%02d", index + 1)
            try eventStore.upsertEvent(.init(eid: "e\(index)", at: "2023-07-\(day) 10:00",
                                             actor: "user", text: "昨天去露营了 \(index)",
                                             sourceTurn: index + 1, kind: "昨天", embedding: nil))
        }
        let eventRetriever = try MemoryRetriever(store: eventStore, taxonomy: nil)
        let eventHits = try eventRetriever.retrieveContext("去露营")
        let eventContext = eventHits.filter { $0.kind == .event }
        check(eventContext.count == 20,
              "default context returns all twenty stored event candidates: \(eventContext.count)")
        let eventRendered = MemoryPrompt.renderContextContentWithStats(eventHits)
        check(eventRendered.eventLines == 20 &&
              eventRendered.text.count <= 800,
              "event renderer keeps the unchanged 800-character budget")

        let markerStore = try MemoryStore(path: ":memory:")
        try insert(markerStore, start: 1, end: 8, at: "",
                   text: "1 U:陶艺课让我平静。 2 A:真好。")
        let markerHits = try MemoryRetriever(store: markerStore, taxonomy: nil).retrieveContext("陶艺课")
        let markerRendered = MemoryPrompt.renderContextContent(markerHits)
        check(markerRendered.contains("陶艺课让我平静。") && markerRendered.contains("1 用户：")
              && markerRendered.contains("2 助手：") && !markerRendered.contains("1 U:")
              && !markerRendered.contains("2 A:"),
              "episode renderer replaces turn markers with speakers without losing content; got \(markerRendered)")

        // Production two-sided digests number both sides; stripping must keep a user
        // turn that ends in digits instead of swallowing them as a turn marker.
        let twoSidedDigest = MemorySummarizer.buildEpisode(
            [MemorySummarizer.Draft(round: 21, user: "I moved in 2023",
                                    assistant: "Congratulations")])
        let twoSidedRendered = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第21-21轮", text: twoSidedDigest,
                                       at: nil, score: 1.0),
        ]).text
        check(twoSidedDigest.contains("21 U:") && twoSidedDigest.contains("21 A:") &&
              twoSidedRendered.contains("I moved in 2023") &&
              twoSidedRendered.contains("Congratulations") &&
              twoSidedRendered.contains("21 用户：") && twoSidedRendered.contains("21 助手：") &&
              !twoSidedRendered.contains("21 U:") && !twoSidedRendered.contains("21 A:"),
              "two-sided episode numbers both markers and renders both speakers without truncation; got \(twoSidedRendered)")

        // Pre-pack2 stored two-sided summaries used a bare assistant marker. Keep
        // that speaker marker (and content) instead of guessing where user text ends.
        let legacyDigest = "21 U:hello A:world 22 U:next A:reply"
        let legacyRendered = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第21-22轮", text: legacyDigest,
                                       at: nil, score: 1.0),
        ]).text
        check(legacyRendered.contains("hello A:world") && legacyRendered.contains("next A:reply") &&
              !legacyRendered.contains("21 U:") && !legacyRendered.contains("22 U:"),
              "legacy bare-A episode keeps its content while replacing numbered markers; got \(legacyRendered)")

        let multiDigest = MemorySummarizer.buildEpisode([
            MemorySummarizer.Draft(round: 21, user: "我养了一只猫", assistant: "太棒了"),
            MemorySummarizer.Draft(round: 22, user: "它叫小白", assistant: "真可爱"),
        ])
        let multiRendered = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第21-22轮", text: multiDigest,
                                       at: nil, score: 1.0),
        ]).text
        check(multiRendered.contains("我养了一只猫") && multiRendered.contains("太棒了") &&
              multiRendered.contains("它叫小白") && multiRendered.contains("真可爱") &&
              multiRendered.contains("21 用户：") && multiRendered.contains("21 助手：") &&
              multiRendered.contains("22 用户：") && multiRendered.contains("22 助手：") &&
              !multiRendered.contains("21 U:") && !multiRendered.contains("21 A:") &&
              !multiRendered.contains("22 U:") && !multiRendered.contains("22 A:"),
              "all numbered U/A markers in a two-sided episode are replaced by speakers; got \(multiRendered)")

        // Lookalikes inside content are not markers: only the expected turn sequence
        // and boundary tokens are removed.
        let lookalikeText = "1 U:I have 3 U: turns and visited Chapter 12 A: the beginning. " +
            "2 A:Route 66 U: west. 3 U:We met at gate 12A: and 10 A:00 meeting; " +
            "第3 U：你好; ３ U：全角数字。"
        let lookalikeRendered = MemoryPrompt.renderContextContentWithStats([
            MemoryRetriever.ContextHit(kind: .episode, label: "第1-3轮", text: lookalikeText,
                                       at: nil, score: 1.0),
        ]).text
        check(lookalikeRendered.contains("I have 3 U: turns") &&
              lookalikeRendered.contains("Chapter 12 A: the beginning") &&
              lookalikeRendered.contains("Route 66 U: west.") &&
              lookalikeRendered.contains("gate 12A:") && lookalikeRendered.contains("10 A:00 meeting") &&
              lookalikeRendered.contains("第3 U：你好") && lookalikeRendered.contains("３ U：全角数字") &&
              lookalikeRendered.contains("1 用户：") && lookalikeRendered.contains("2 助手：")
              && lookalikeRendered.contains("3 用户：") &&
              !lookalikeRendered.contains("1 U:I have") &&
              !lookalikeRendered.contains("2 A:Route") &&
              !lookalikeRendered.contains("3 U:We met"),
              "episode marker conversion preserves numeric/U-A lookalikes in content; got \(lookalikeRendered)")

        // Density packing: with 80 chars, rank-1 long (cost 70) and rank-2 short
        // (cost 30) do not both fit; density picks the short one even though it
        // ranks second. When both fit, output stays in original rank order.
        let longSummary = String(repeating: "甲", count: 61)
        let shortSummary = String(repeating: "乙", count: 21)
        let densityHits = [
            MemoryRetriever.ContextHit(kind: .episode, label: "第一轮", text: longSummary,
                                       at: nil, score: 1.0),
            MemoryRetriever.ContextHit(kind: .episode, label: "第二轮", text: shortSummary,
                                       at: nil, score: 0.9),
        ]
        let densityPacked = MemoryPrompt.renderContextContentWithStats(
            densityHits, tokenBudget: 200, eventBudget: 80, summaryBudget: 80)
        check(densityPacked.memorySummaryLines == 1 &&
              densityPacked.text.contains("第二轮") && !densityPacked.text.contains("第一轮"),
              "density packing selects the second-ranked short summary when both do not fit; got \(densityPacked.text)")
        let densityOrdered = MemoryPrompt.renderContextContentWithStats(
            densityHits, tokenBudget: 200, eventBudget: 80, summaryBudget: 110)
        let firstRange = densityOrdered.text.range(of: "第一轮")
        let secondRange = densityOrdered.text.range(of: "第二轮")
        check(densityOrdered.memorySummaryLines == 2 && firstRange != nil && secondRange != nil &&
              firstRange!.lowerBound < secondRange!.lowerBound,
              "selected summaries render in their original rank order; got \(densityOrdered.text)")

        // "哪一年" asks for a year: the dated summary gets the time bonus and
        // outranks a newer equal-content block that only says "每年". The neutral
        // token 甲 keeps both blocks out of the FTS/expansion pool, so their base
        // scores are equal; without 哪一年 the newer block wins the tie.
        let yearStore = try MemoryStore(path: ":memory:")
        try insert(yearStore, start: 1, end: 8, at: "",
                   text: "1 U:2021年甲。 2 A:好。")
        try insert(yearStore, start: 9, end: 16, at: "",
                   text: "9 U:每年甲。 10 A:好。")
        let yearHits = try MemoryRetriever(store: yearStore, taxonomy: nil)
            .retrieveSummaries("哪一年甲？", limit: 2)
        check(yearHits.count == 2 && yearHits.first?.label == "第1-8轮",
              "哪一年 time question boosts the dated summary over a newer lexical tie; got \(yearHits.map(\.label))")

        // Adjacent summaries recycle the conversation context: a weak direct match in the
        // block right after a strong match outranks an equally weak, newer far-away block.
        let neighborStore = try MemoryStore(path: ":memory:")
        try insert(neighborStore, start: 1, end: 8, at: "2023-07-01 10:00",
                   text: "1 U:我喜欢海边。 2 A:好。")
        try insert(neighborStore, start: 9, end: 16, at: "2023-07-02 10:00",
                   text: "9 U:我们在屋里闲聊。 10 A:好。")
        try insert(neighborStore, start: 17, end: 24, at: "2023-07-03 10:00",
                   text: "17 U:我们在屋里聊天。 18 A:好。")
        try insert(neighborStore, start: 25, end: 32, at: "2023-07-04 10:00",
                   text: "25 U:我们去海边看日落。 26 A:好。")
        try insert(neighborStore, start: 33, end: 40, at: "2023-07-05 10:00",
                   text: "33 U:我喜欢海边。 34 A:好。")
        let neighborHits = try MemoryRetriever(store: neighborStore, taxonomy: nil)
            .retrieveSummaries("海边日落", limit: 3)
        check(neighborHits.map(\.label) == ["第25-32轮", "第33-40轮", "第1-8轮"],
              "adjacent block inherits strong-match strength over a newer distant tie: \(neighborHits.map(\.label))")

        // Two-hop propagation follows contiguous blocks regardless of block length, so a
        // strong first block lifts the third block over an equally weak newer fourth block.
        let variableStore = try MemoryStore(path: ":memory:")
        try insert(variableStore, start: 1, end: 4, at: "2023-07-01 10:00",
                   text: "1 U:我们去海边看日落。 2 A:好。")
        try insert(variableStore, start: 5, end: 12, at: "2023-07-02 10:00",
                   text: "5 U:我们在屋里闲聊。 6 A:好。")
        try insert(variableStore, start: 13, end: 24, at: "2023-07-03 10:00",
                   text: "13 U:我喜欢海边。 14 A:好。")
        try insert(variableStore, start: 25, end: 40, at: "2023-07-04 10:00",
                   text: "25 U:我喜欢海边。 26 A:好。")
        let variableHits = try MemoryRetriever(store: variableStore, taxonomy: nil)
            .retrieveSummaries("海边日落", limit: 3)
        check(variableHits.map(\.label) == ["第1-4轮", "第13-24轮", "第25-40轮"],
              "second-hop boost spans variable-length contiguous blocks: \(variableHits.map(\.label))")

        // 分项计分：慈善 / 篮球 / 比赛 独立成项，再按词面覆盖排序。
        let causal = CausalLexicon.load(directory: MemoryTaxonomy.resourceDirectory)
        let facetComponents = MemoryRetriever.rerankComponents(query: "慈善篮球比赛有哪些？", lexicon: causal)
        check(facetComponents.map(\.text) == ["慈善", "篮球", "比赛"],
              "facet query splits into independent components; got \(facetComponents.map(\.text))")
        let facetStore = try MemoryStore(path: ":memory:")
        try insert(facetStore, start: 1, end: 8, at: "2023-07-01 10:00",
                   text: "1 U:我参加了一场慈善活动。 2 A:好。")
        try insert(facetStore, start: 9, end: 16, at: "2023-07-02 10:00",
                   text: "9 U:我去看了篮球比赛。 10 A:好。")
        try insert(facetStore, start: 17, end: 24, at: "2023-07-03 10:00",
                   text: "17 U:我参加了慈善篮球赛。 18 A:好。")
        let facetRetriever = try MemoryRetriever(store: facetStore, taxonomy: nil)
        let facetHits = try facetRetriever.retrieveSummaries("慈善篮球比赛", limit: 3)
        check(facetHits.first?.label == "第17-24轮",
              "component scoring ranks the charity basketball match first; got \(facetHits.map(\.label))")

        let facetEventStore = try MemoryStore(path: ":memory:")
        try facetEventStore.upsertEvent(.init(eid: "e1", at: "2023-07-01 10:00", actor: "user",
                                         text: "用户：昨天我参加了一场慈善活动。", sourceTurn: 1, kind: "昨天", embedding: nil))
        try facetEventStore.upsertEvent(.init(eid: "e2", at: "2023-07-02 10:00", actor: "user",
                                         text: "用户：昨天我参加了一场篮球比赛。", sourceTurn: 2, kind: "昨天", embedding: nil))
        try facetEventStore.upsertEvent(.init(eid: "e3", at: "2023-07-03 10:00", actor: "user",
                                         text: "用户：昨天我参加了慈善篮球比赛。", sourceTurn: 3, kind: "昨天", embedding: nil))
        let facetEventRetriever = try MemoryRetriever(store: facetEventStore, taxonomy: nil)
        let facetEventHits = try facetEventRetriever.retrieveEvents("慈善篮球比赛", limit: 3)
        check(facetEventHits.first?.text.contains("慈善篮球比赛") == true,
              "component scoring ranks the event covering all facets first; got \(facetEventHits.map(\.text))")

        // 等待窗口端到端：窗口内补全入库，过期丢弃。
        let pendingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mineside-pending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        let previousRoot = MemoryContext.rootOverride
        MemoryContext.rootOverride = pendingDir
        defer {
            MemoryContext.rootOverride = previousRoot
            try? FileManager.default.removeItem(at: pendingDir)
        }
        let resolvedCtx = try MemoryContext(dbPath: pendingDir.appendingPathComponent("resolved.db").path)
        _ = try resolvedCtx.remember(userText: "最近发生了一件让我很兴奋的事。", replyText: "嗯。", turn: 1)
        check((try resolvedCtx.store.eventCount()) == 0,
              "低信息量事件在等待窗口内不落库")
        _ = try resolvedCtx.remember(userText: "是慈善篮球比赛。", replyText: "嗯。", turn: 2)
        let resolvedEvents = try resolvedCtx.store.events()
        check(resolvedEvents.count == 1 && resolvedEvents.first?.text.contains("慈善篮球比赛") == true
              && resolvedEvents.first?.kind == "最近",
              "等待窗口内的后续信息补全事件并入库; got \(resolvedEvents.map(\.text))")
        let expiredCtx = try MemoryContext(dbPath: pendingDir.appendingPathComponent("expired.db").path)
        _ = try expiredCtx.remember(userText: "最近发生了一件让我很兴奋的事。", replyText: "嗯。", turn: 1)
        for turn in 2...4 {
            _ = try expiredCtx.remember(userText: "嗯。", replyText: "好。", turn: turn)
        }
        _ = try expiredCtx.remember(userText: "是慈善篮球比赛。", replyText: "嗯。", turn: 5)
        check((try expiredCtx.store.eventCount()) == 0,
              "等待窗口过期后低信息量事件丢弃; events=\(try expiredCtx.store.events().map(\.text))")

        if !failures.isEmpty {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("SUMMARY_RANKING_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
        print("SUMMARY_RANKING_PASS checks=\(checks)")
    }

    private static func insert(_ store: MemoryStore, start: Int, end: Int, at: String, text: String) throws {
        try store.upsertSummary(.init(sid: "s\(start)_\(end)", at: at, fromTurn: start, toTurn: end,
                                     coversTurns: "\(start)-\(end)", text: text))
    }

    private static func label(_ sid: String) -> String {
        "第\(sid.dropFirst().replacingOccurrences(of: "_", with: "-"))轮"
    }
}
