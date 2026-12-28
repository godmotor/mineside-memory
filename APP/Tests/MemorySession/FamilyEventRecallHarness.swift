import Foundation

@main
struct FamilyEventRecallHarness {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            fputs("usage: family-event-recall <memory-resources> <scratch-directory>\n", stderr)
            exit(2)
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        MemoryTaxonomy.resourceDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let tax = MemoryTaxonomy.shared else {
            fputs("TAXONOMY_LOAD_FAILED: \(MemoryTaxonomy.loadFailure ?? "unknown")\n", stderr)
            exit(2)
        }
        MemoryContext.rootOverride = root
        let ctx = try MemoryContext(dbPath: root.appendingPathComponent("fixture.db").path)
        var checks = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        func retrieval(_ question: String) throws -> String {
            let prompt = try ctx.preparePrompt(rounds: [], question: question)
            guard let start = prompt.range(of: "\n[检索结果]\n"),
                  let end = prompt.range(of: "\n\n[问题]\n", range: start.upperBound..<prompt.endIndex)
            else { throw HarnessError.invalidPrompt }
            return String(prompt[start.upperBound..<end.lowerBound])
        }

        // Exact public v4 question and frozen event (conv-41:q024-964f9650e8af, turn 251).
        let question = "约翰是什么时候和家人开始参加训练营的？"
        let quote = "用户：我上个月开始和家人一起参加训练营了"
        let at = "2023-05-04 15:18"
        try ctx.store.upsertEvent(.init(eid: "family-camp", at: at, actor: "user", text: quote,
                                        sourceTurn: 251, kind: "上个月", embedding: nil))
        let pool = try ctx.store.searchEvents(question, limit: MemoryRetriever.Options().overFetch)
        check(pool.first?.eid == "family-camp", "control: original quote is present in the real FTS pool")
        let observed = try retrieval(question)
        check(observed == "（经历）\(at) \(quote)", "camp question must render the original event; got \(observed)")
        let membership = try ctx.retriever.membershipVeto(question)
        check(membership == nil, "camp question must not be logged as an out-of-dictionary preference; got \(membership ?? "nil")")

        // A relative's mention is not preference intent, through either recall
        // route. 家里人 is long enough to match the fact label in trigram FTS.
        let familyFruit = "family_like.fruit@base"
        guard let fruitSlot = tax.slot(familyFruit) else { throw HarnessError.missingSlot }
        try ctx.store.upsert(entity: "user", entityType: "user", domain: fruitSlot.domain,
                             slot: familyFruit, slotLabel: fruitSlot.label, value: "柚子")
        for who in ["家人", "家里人", "爸妈"] {
            let bare = "我\(who)什么时候买水果的？"
            let lexical = try ctx.store.search(bare, limit: MemoryRetriever.Options().overFetch)
            check(lexical.count == (who == "家里人" ? 1 : 0),
                  "control: only bare 家里人 produces a lexical fact candidate; \(who) got \(lexical.count)")
            check(!ctx.retriever.plan(bare).sids.contains(familyFruit), "bare \(who) must not plan a preference fact")
            let block = try retrieval(bare)
            check(block == MemoryPrompt.emptyRetrieval, "bare \(who) must not render a preference or recent event; got \(block)")
        }
        check(!ctx.retriever.plan("我最喜欢和家里人吃水果的哪一点？").sids.contains(familyFruit),
              "a preference elsewhere in the question must not turn a family mention into the preference subject")

        // These queries DO ask for a preference. The unguarded event/summary
        // routes both have lexical bait, so keeping their gate is observable.
        let distractor = "用户：昨天聊了聊家里人喜欢的水果市场的营业时间，也聊了家里人喜欢的饮料的包装"
        try ctx.store.upsertEvent(.init(eid: "fruit-distractor", at: at, actor: "user", text: distractor,
                                        sourceTurn: 252, kind: "昨天", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s1_8", at: at, fromTurn: 1, toTurn: 8,
                                          coversTurns: "1-8", text: "1 U:\(distractor)"))
        for who in ["家人", "家里人", "爸妈"] {
            let explicit = "我\(who)喜欢的水果是什么？"
            let events = try ctx.retriever.retrieveEvents(explicit)
            let summaries = try ctx.retriever.retrieveSummaries(explicit)
            check(!events.isEmpty && !summaries.isEmpty, "control: explicit \(who) question has cross-layer bait")
            check(ctx.retriever.slotConstraint(explicit) == .slot(familyFruit), "explicit \(who) preference keeps its slot")
            let block = try retrieval(explicit)
            check(block == "用户：\(fruitSlot.label)——柚子", "explicit \(who) preference renders only its fact; got \(block)")
        }

        for cue in ["爱吃", "偏好"] {
            let colloquial = try retrieval("我家里人\(cue)什么水果？")
            check(colloquial == "用户：\(fruitSlot.label)——柚子", "explicit \(cue) preference still renders only its fact; got \(colloquial)")
        }
        let missingPreference = "我家里人喜欢的饮料是什么？"
        let drinkEvents = try ctx.retriever.retrieveEvents(missingPreference)
        let drinkSummaries = try ctx.retriever.retrieveSummaries(missingPreference)
        check(!drinkEvents.isEmpty && !drinkSummaries.isEmpty, "control: missing explicit preference has cross-layer bait")
        let missingBlock = try retrieval(missingPreference)
        check(missingBlock == MemoryPrompt.emptyRetrieval, "missing explicit preference must not render adjacent facts or anecdotes; got \(missingBlock)")

        // Resolve whose preference is being asked, including short subjects and
        // modifiers before the verb. A personal fact makes a wrong slot visible.
        guard let personalFruit = tax.slot("like.fruit@base") else { throw HarnessError.missingSlot }
        try ctx.store.upsert(entity: "user", entityType: "user", domain: personalFruit.domain,
                             slot: personalFruit.sid, slotLabel: personalFruit.label, value: "榴莲")
        for phrase in ["家里人都喜欢", "家里人通常偏好", "家人爱吃", "爸妈偏好"] {
            let block = try retrieval("我\(phrase)什么水果？")
            check(block == "用户：\(fruitSlot.label)——柚子", "explicit family preference with \(phrase) must not become a personal preference; got \(block)")
        }

        // Sparse fact table: a requested slot with no exact fact and no conflicting
        // neighbour fact must fall back to event/summary layers instead of returning
        // empty. like.sport@base differs in domain from the stored like.fruit fact.
        let sportQuestion = "我喜欢什么运动？"
        guard let sportSlot = tax.slot("like.sport@base") else { throw HarnessError.missingSlot }
        let sportQuote = "用户：我昨天做运动去跑步了"
        try ctx.store.upsertEvent(.init(eid: "sport-fallback", at: at, actor: "user", text: sportQuote,
                                        sourceTurn: 253, kind: "昨天", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s2_9", at: at, fromTurn: 1, toTurn: 9,
                                          coversTurns: "1-9", text: "1 U:\(sportQuote)"))
        let sportEvents = try ctx.retriever.retrieveEvents(sportQuestion)
        let sportSummaries = try ctx.retriever.retrieveSummaries(sportQuestion)
        check(!sportEvents.isEmpty, "control: sparse-slot event has lexical bait")
        check(!sportSummaries.isEmpty, "control: sparse-slot summary has lexical bait")
        check(ctx.retriever.slotConstraint(sportQuestion) == .slot(sportSlot.sid),
              "sparse-slot question resolves to like.sport; got \(ctx.retriever.slotConstraint(sportQuestion))")
        let sportBlock = try retrieval(sportQuestion)
        check(sportBlock.contains("（经历）") && sportBlock.contains("（原文）"),
              "sparse-slot question must fall back to event and summary layers; got \(sportBlock)")

        // A 在…的 modifier stays attached to the object slot; a 在-adjunct does not.
        let topCafe = "like_most.cafe@base"
        guard let cafeSlot = tax.slot(topCafe) else { throw HarnessError.missingSlot }
        try ctx.store.upsert(entity: "user", entityType: "user", domain: cafeSlot.domain,
                             slot: topCafe, slotLabel: cafeSlot.label, value: "巴黎咖啡馆")
        let cafeQuote = "用户：周末我喜欢去巴黎的那家咖啡馆"
        try ctx.store.upsertEvent(.init(eid: "cafe-bait", at: at, actor: "user", text: cafeQuote,
                                        sourceTurn: 254, kind: "周末", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s3_10", at: at, fromTurn: 1, toTurn: 10,
                                          coversTurns: "1-10", text: "1 U:\(cafeQuote)"))
        let prenominal = "你最喜欢在巴黎的那家咖啡馆是哪家"
        check(ctx.retriever.slotConstraint(prenominal) == .slot(topCafe),
              "在…的 modifier keeps the preference object; got \(ctx.retriever.slotConstraint(prenominal))")
        let prenominalBlock = try retrieval(prenominal)
        check(prenominalBlock == "用户：\(cafeSlot.label)——巴黎咖啡馆",
              "prenominal 在…的 question renders only its fact; got \(prenominalBlock)")
        let adjunct = "我喜欢在周末去咖啡馆"
        check(ctx.retriever.slotConstraint(adjunct) == .none,
              "在-adjunct after 喜欢 is not an object slot; got \(ctx.retriever.slotConstraint(adjunct))")
        let adjunctBlock = try retrieval(adjunct)
        check(adjunctBlock.contains("（经历）"), "在-adjunct question must not be hard-blocked; got \(adjunctBlock)")

        // A dated report question (提到/观看/玩过) with an exact slot fact and a
        // same-month matching summary/event may fall back to narrative layers. Direct
        // dated preference questions, conflicting-neighbor slots, invalid/quoted dates,
        // and dates with no matching stored narration keep the facts-only gate.
        let datedReport = "我在2023年5月4日提到喜欢的水果是什么？"
        check(ctx.retriever.slotConstraint(datedReport) == .slot(personalFruit.sid),
              "dated report still resolves its slot; got \(ctx.retriever.slotConstraint(datedReport))")
        let datedBlock = try retrieval(datedReport)
        check(datedBlock.contains("用户：") &&
              (datedBlock.contains("（经历）") || datedBlock.contains("（原文）")),
              "dated report falls back to dated event/summary layers; got \(datedBlock)")
        let personalFactLine = "用户：\(personalFruit.label)——榴莲"
        let directDated = try retrieval("我2023年5月4日喜欢的水果是什么？")
        check(directDated == personalFactLine,
              "dated preference without report cue renders only its exact fact; got \(directDated)")
        let datedHardNegative = try retrieval("我2023年5月4日最讨厌的水果是什么？")
        check(datedHardNegative == MemoryPrompt.emptyRetrieval,
              "dated hard negative must still block conflicting-neighbor narratives; got \(datedHardNegative)")
        let invalidDated = try retrieval("我2023年99月99日提到喜欢的水果是什么？")
        check(invalidDated == personalFactLine,
              "invalid calendar date must not open the gate; got \(invalidDated)")
        let quotedDated = try retrieval("我在《2023年5月4日》提到喜欢的水果是什么？")
        check(quotedDated == personalFactLine,
              "a date inside a title quote must not open the gate; got \(quotedDated)")
        let unmatchedDated = try retrieval("我在2020年1月1日提到喜欢的水果是什么？")
        check(unmatchedDated == personalFactLine,
              "dated report with no same-month matching narration stays facts-only; got \(unmatchedDated)")
        let isoDated = try retrieval("我在2023-05-04提到喜欢的水果是什么？")
        check(isoDated.contains("用户：") &&
              (isoDated.contains("（经历）") || isoDated.contains("（原文）")),
              "ISO dated report with matching narration falls back; got \(isoDated)")
        let invalidISO = try retrieval("我在2023-99-99提到喜欢的水果是什么？")
        check(invalidISO == personalFactLine,
              "invalid ISO date must not open the gate; got \(invalidISO)")
        let slashDated = try retrieval("我在2023/05/04提到喜欢的水果是什么？")
        check(slashDated.contains("用户：") &&
              (slashDated.contains("（经历）") || slashDated.contains("（原文）")),
              "slash-separated dated report with matching narration falls back; got \(slashDated)")
        let invalidDay = try retrieval("我在2023年5月32日提到喜欢的水果是什么？")
        check(invalidDay == personalFactLine,
              "out-of-range day in a matching month must not open the gate; got \(invalidDay)")
        let invalidISODay = try retrieval("我在2023-05-32提到喜欢的水果是什么？")
        check(invalidISODay == personalFactLine,
              "out-of-range ISO day in a matching month must not open the gate; got \(invalidISODay)")
        let curlyQuotedDated = try retrieval("我在‘2023年5月4日’提到喜欢的水果是什么？")
        check(curlyQuotedDated == personalFactLine,
              "a date inside curly quotes must not open the gate; got \(curlyQuotedDated)")
        let cueHardNegative = try retrieval("我在2023年5月4日提到最讨厌的水果是什么？")
        check(cueHardNegative == MemoryPrompt.emptyRetrieval,
              "dated report clue must not bypass conflicting-neighbor hard negative; got \(cueHardNegative)")
        let chineseMonthDated = try retrieval("我在2023年五月四日提到喜欢的水果是什么？")
        check(chineseMonthDated.contains("用户：") &&
              (chineseMonthDated.contains("（经历）") || chineseMonthDated.contains("（原文）")),
              "valid Chinese-numeral date with matching narration falls back; got \(chineseMonthDated)")
        guard let songSlot = tax.slot("like_most.song@base") else { throw HarnessError.missingSlot }
        try ctx.store.upsert(entity: "user", entityType: "user", domain: songSlot.domain,
                             slot: songSlot.sid, slotLabel: songSlot.label, value: "《歌》")
        let songDated = "我在2023年5月4日提到最喜欢的歌是什么？"
        check(ctx.retriever.slotConstraint(songDated) == .slot(songSlot.sid),
              "song dated report resolves to its slot; got \(ctx.retriever.slotConstraint(songDated))")
        let unrelatedNarration = try retrieval(songDated)
        check(unrelatedNarration.contains("用户：") && unrelatedNarration.contains("《歌》") &&
              !unrelatedNarration.contains("（原文）") && !unrelatedNarration.contains("（经历）"),
              "dated report requires same-month matching topic narration, not just date tokens; got \(unrelatedNarration)")
        let songYesterday = try retrieval("我在2023年5月4日提到昨天最喜欢的歌是什么？")
        check(songYesterday.contains("用户：") && songYesterday.contains("《歌》") &&
              !songYesterday.contains("（原文）") && !songYesterday.contains("（经历）"),
              "temporal word must not open dated fallback for unrelated narration; got \(songYesterday)")
        let unclosedQuoted = try retrieval("我在《2023年5月4日提到喜欢的水果是什么？")
        check(unclosedQuoted == personalFactLine,
              "an unclosed title quote must keep the date quoted; got \(unclosedQuoted)")
        let backtickQuoted = try retrieval("我在`2023年5月4日`提到喜欢的水果是什么？")
        check(backtickQuoted == personalFactLine,
              "a date inside backticks must not open the gate; got \(backtickQuoted)")

        // A populated month whose narration lacks the query topic stays facts-only.
        // Fixtures deliberately include date fragments, temporal words and
        // preference-crossing bigrams so each guard must actually fire.
        guard let drinkSlot = tax.slot("hate_most.drink@base") else { throw HarnessError.missingSlot }
        try ctx.store.upsert(entity: "user", entityType: "user", domain: drinkSlot.domain,
                             slot: drinkSlot.sid, slotLabel: drinkSlot.label, value: "可乐")
        let juneNoise = "用户：2023-06-04 2023年六月四日 六月四日 二月三十日 今天天气晴朗。喝水的饮水习惯不错。我想回忆一下过去的事情。那天去了公园。今日天气不错。"
        try ctx.store.upsertEvent(.init(eid: "june-weather", at: "2023-06-04 10:00", actor: "user",
                                        text: juneNoise, sourceTurn: 260, kind: "今天", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s4_11", at: "2023-06-04 10:00", fromTurn: 1, toTurn: 11,
                                          coversTurns: "1-11", text: "105 U:\(juneNoise)"))
        try ctx.store.upsertEvent(.init(eid: "june-cai", at: "2023-06-04 11:00", actor: "user",
                                        text: "用户：今天喜欢吃辣条。", sourceTurn: 261, kind: "今天", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s5_12", at: "2023-06-04 11:00", fromTurn: 1, toTurn: 12,
                                          coversTurns: "1-12", text: "106 U:用户：今天喜欢吃辣条。"))
        let drinkFact = "用户：\(drinkSlot.label)——可乐"
        for (label, question) in [
            ("ISO", "我在2023-06-04提到最讨厌的饮料是什么？"),
            ("Chinese-numeral", "我在2023年六月四日提到最讨厌的饮料是什么？"),
            ("temporal word", "我在2023-06-04提到今天最讨厌的饮料是什么？"),
            ("Chinese temporal", "我在2023年六月四日提到今天最讨厌的饮料是什么？"),
            ("second Chinese date", "我在2023-06-04提到六月四日最讨厌的饮料是什么？"),
            ("invalid first date", "我在2023年二月三十日2023-06-04提到最讨厌的饮料是什么？"),
            ("memory wrapper", "帮我回忆一下我在2023-06-04提到最讨厌的饮料是什么？"),
            ("that day wrapper", "我在2023-06-04提到那天最讨厌的饮料是什么？"),
            ("formal today wrapper", "我在2023-06-04提到今日最讨厌的饮料是什么？"),
        ] {
            check(ctx.retriever.slotConstraint(question) == .slot(drinkSlot.sid),
                  "\(label) drink dated report resolves to its slot; got \(ctx.retriever.slotConstraint(question))")
            let block = try retrieval(question)
            check(block == drinkFact,
                  "\(label) noise must not match unrelated same-month narration; got \(block)")
        }
        let crossingQuery = "我在2023-06-04提到喜欢吃的水果是什么？"
        check(ctx.retriever.slotConstraint(crossingQuery) == .slot(personalFruit.sid),
              "crossing fruit question resolves to its slot; got \(ctx.retriever.slotConstraint(crossingQuery))")
        let crossingBlock = try retrieval(crossingQuery)
        check(crossingBlock == personalFactLine,
              "preference-crossing bigram must not match unrelated narration; got \(crossingBlock)")

        // Single-character slot objects (歌) should match same-month topic narration
        // when it genuinely exists, without needing query-word heuristics.
        let julySong = "用户：你最喜欢的歌是哪首？"
        try ctx.store.upsertEvent(.init(eid: "july-song", at: "2023-07-04 10:00", actor: "user",
                                        text: julySong, sourceTurn: 262, kind: "今天", embedding: nil))
        try ctx.store.upsertSummary(.init(sid: "s9_16", at: "2023-07-04 10:00", fromTurn: 1, toTurn: 16,
                                          coversTurns: "1-16", text: "107 U:\(julySong)"))
        let songPositive = try retrieval("我在2023-07-04提到最喜欢的歌是什么？")
        check(songPositive.contains("用户：") && songPositive.contains("《歌》") &&
              (songPositive.contains("（经历）") || songPositive.contains("（原文）")),
              "single-character slot object with matching same-month narration falls back; got \(songPositive)")

        // Calendar validation must still reject impossible days even when the month
        // has matching narration present.
        for (sid, at, turn, text) in [
            ("s6_13", "2023-02-28 09:00", 13, "用户：今天聊了喜欢的水果"),
            ("s7_14", "2023-04-30 09:00", 14, "用户：今天聊了喜欢的水果"),
            ("s8_15", "2023-11-30 09:00", 15, "用户：今天聊了喜欢的水果"),
        ] {
            try ctx.store.upsertEvent(.init(eid: "\(sid)-event", at: at, actor: "user", text: text,
                                            sourceTurn: turn, kind: "今天", embedding: nil))
            try ctx.store.upsertSummary(.init(sid: sid, at: at, fromTurn: 1, toTurn: turn,
                                              coversTurns: "1-\(turn)", text: "1 U:\(text)"))
        }
        for (label, question) in [
            ("non-leap Feb 29", "我在2023年2月29日提到喜欢的水果是什么？"),
            ("Apr 31", "我在2023年4月31日提到喜欢的水果是什么？"),
            ("Nov 31", "我在2023年11月31日提到喜欢的水果是什么？"),
        ] {
            let block = try retrieval(question)
            check(block == personalFactLine,
                  "\(label) with matching narration must stay facts-only; got \(block)")
        }
        let datedAfterNoise = try retrieval(datedReport)
        check(datedAfterNoise.contains("用户：") &&
              (datedAfterNoise.contains("（经历）") || datedAfterNoise.contains("（原文）")) &&
              !datedAfterNoise.contains("2023-02-28") && !datedAfterNoise.contains("2023-04-30") &&
              !datedAfterNoise.contains("2023-11-30") && !datedAfterNoise.contains("2023-06-04") &&
              !datedAfterNoise.contains("2023-07-04"),
              "dated fallback must render only same-month narratives; got \(datedAfterNoise)")

        if !failures.isEmpty {
            for label in failures { fputs("FAIL: \(label)\n", stderr) }
            fputs("FAMILY_EVENT_RECALL_FAIL checks=\(checks) failures=\(failures.count)\n", stderr)
            exit(1)
        }
        print("FAMILY_EVENT_RECALL_PASS checks=\(checks)")
    }

    private enum HarnessError: Error { case invalidPrompt, missingSlot }
}
