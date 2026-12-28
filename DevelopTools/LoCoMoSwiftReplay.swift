import Foundation

@main
struct LoCoMoSwiftReplay {
    struct TurnInput: Decodable {
        let speaker: String
        let text: String
        let diaId: String
        let sessionDateTime: String
        let imageCaption: String?
    }

    struct QuestionInput: Decodable {
        let id: String
        let question: String
        let category: Int
    }

    struct Input: Decodable {
        let sampleId: String
        let speakerA: String
        let speakerB: String
        let turns: [TurnInput]
        let questions: [QuestionInput]
    }

    struct Output: Encodable {
        let id: String
        let question: String
        let category: Int
        let prompt: String
        let sourcePassages: [SourcePassage]?
        let sourceCandidateIds: [String]?
    }

    struct SourcePassage: Encodable {
        let diaId: String
        let quote: String
    }

    static func labeled(_ turn: TurnInput) -> String {
        let caption = turn.imageCaption.map { $0.isEmpty ? "" : " [Image description: \($0)]" } ?? ""
        return "\(turn.speaker) [\(turn.diaId)] (session date/time: \(turn.sessionDateTime)): \(turn.text)\(caption)"
    }

    static func terms(_ text: String) -> Set<String> {
        let stop = Set(["a", "an", "the", "and", "or", "of", "to", "in", "on", "at", "for",
                        "is", "are", "was", "were", "be", "been", "being", "i", "you", "he",
                        "she", "they", "we", "it", "this", "that", "what", "when", "where",
                        "which", "who", "why", "how", "did", "do", "does", "has", "have",
                        "had", "with", "from", "my", "your", "their", "our"])
        var runs: [String] = []
        var current = ""
        for character in text {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        var result = Set<String>()
        for run in runs {
            let chars = Array(run.lowercased())
            let hasCJK = chars.contains { character in
                character.unicodeScalars.contains { scalar in
                    (0x3400...0x9FFF).contains(Int(scalar.value)) ||
                    (0xF900...0xFAFF).contains(Int(scalar.value))
                }
            }
            if hasCJK {
                if chars.count == 1 { result.insert(String(chars[0])) }
                if chars.count >= 2 {
                    for index in 0..<(chars.count - 1) {
                        result.insert(String(chars[index...index + 1]))
                    }
                }
            } else if chars.count >= 2 {
                let word = String(chars)
                if !stop.contains(word) { result.insert(word) }
            }
        }
        return result
    }

    static func sourceMatches(question: String, turns: [TurnInput]) -> ([SourcePassage], [String]) {
        let queryTerms = terms(question)
        guard !queryTerms.isEmpty else { return ([], []) }
        let ranked = turns.enumerated().compactMap { index, turn -> (Int, Int, TurnInput)? in
            let matched = queryTerms.intersection(terms(labeled(turn))).count
            return matched > 0 ? (matched, index, turn) : nil
        }.sorted { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 > rhs.0
        }
        let candidates = Array(ranked.prefix(20)).map { $0.2.diaId }
        let passages = Array(ranked.prefix(5)).map { _, _, turn in
            SourcePassage(diaId: turn.diaId, quote: labeled(turn))
        }
        return (passages, candidates)
    }

    static func main() throws {
        guard CommandLine.arguments.count == 5 || CommandLine.arguments.count == 6 else {
            fputs("usage: LoCoMoSwiftReplay <resource-dir> <input.json> <db-path> <output.jsonl>\n", stderr)
            exit(64)
        }
        let sourceRecall = CommandLine.arguments.count == 6 && CommandLine.arguments[5] == "--source-recall"
        if CommandLine.arguments.count == 6 && !sourceRecall {
            fputs("unknown option: \(CommandLine.arguments[5])\n", stderr)
            exit(64)
        }
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let inputURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let dbPath = CommandLine.arguments[3]
        let outputURL = URL(fileURLWithPath: CommandLine.arguments[4])
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: inputURL))

        let dateParser = DateFormatter()
        dateParser.locale = Locale(identifier: "en_US_POSIX")
        dateParser.dateFormat = "h:mm a 'on' d MMMM',' yyyy"
        // LoCoMo has timezone-free wall times. Use the store's display zone on both
        // sides of the conversion to preserve the source clock, not infer a timezone.
        dateParser.timeZone = TimeZone(identifier: "Asia/Shanghai")
        var sessionDates: [String: Date] = [:]
        for turn in input.turns where sessionDates[turn.sessionDateTime] == nil {
            guard let date = dateParser.date(from: turn.sessionDateTime) else {
                throw NSError(domain: "LoCoMoReplay", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "invalid session date for \(turn.diaId)"])
            }
            sessionDates[turn.sessionDateTime] = date
        }

        MemoryTaxonomy.resourceDirectory = resources
        MemoryContext.rootOverride = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        let context = try MemoryContext(dbPath: dbPath, userName: input.speakerA,
                                        assistantName: input.speakerB)

        var nextTurn = 1
        for turn in input.turns {
            // The display envelope is not an utterance. In particular, a caption
            // must not become a participant's assertion or trigger an event.
            var userText = ""
            var replyText = ""
            if turn.speaker == input.speakerA {
                userText = turn.text
            } else if turn.speaker == input.speakerB {
                replyText = turn.text
            } else {
                throw NSError(domain: "LoCoMoReplay", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "unknown speaker: \(turn.speaker)"])
            }
            try context.remember(userText: userText, replyText: replyText, turn: nextTurn,
                                 recordedAt: sessionDates[turn.sessionDateTime])
            nextTurn += 1
        }
        if let last = input.turns.last, let date = sessionDates[last.sessionDateTime] {
            try context.flushTrailingSummaryForReplay(at: MemoryStore.isoStamp(date))
        }

        let recentRounds = input.turns.suffix(8).map { turn -> MemoryPrompt.Round in
            let labeled = Self.labeled(turn)
            if turn.speaker == input.speakerA {
                return MemoryPrompt.Round(user: labeled, assistant: "")
            }
            return MemoryPrompt.Round(user: "", assistant: labeled)
        }
        var encoded: [Data] = []
        encoded.reserveCapacity(input.questions.count)
        for question in input.questions {
            let prompt = try context.preparePrompt(rounds: recentRounds, question: question.question)
            let source = sourceRecall ? Self.sourceMatches(question: question.question, turns: input.turns) : ([], [])
            let row = Output(id: question.id, question: question.question,
                             category: question.category, prompt: prompt,
                             sourcePassages: sourceRecall ? source.0 : nil,
                             sourceCandidateIds: sourceRecall ? source.1 : nil)
            encoded.append(try JSONEncoder().encode(row))
        }
        let output = encoded.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
        try Data(output.utf8).write(to: outputURL, options: .atomic)
        fputs("REPLAY_OK sample=\(input.sampleId) turns=\(input.turns.count) questions=\(input.questions.count) facts=\(try context.factCount()) events=\(try context.store.eventCount()) summaries=\(try context.store.summaryCount()) rounds=\(try context.store.roundCount())\n", stderr)
    }
}
