import Darwin
import Foundation

// Minimal collaborator for compiling the production summarizer in isolation.
final class MemoryStore {
    struct Summary {
        let sid: String
        let at: String
        let fromTurn: Int
        let toTurn: Int
        let coversTurns: String
        let text: String
    }
}

@main
struct SummaryExtractionHarness {
    static func main() {
        var failures: [String] = []
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures.append(label) }
        }

        let budget = MemorySummarizer.maxLineChars
        let assistantOnly = MemorySummarizer.Draft(
            round: 20, user: "", assistant: "I bought a violin last Thursday"
        )
        let assistantDigest = MemorySummarizer.digest([assistantOnly], maxLineChars: budget)
        check(assistantDigest.contains("violin"), "assistant-only turn is represented")
        check(assistantDigest.contains("Thursday"), "single-sided turn uses its full excerpt budget")

        let bothSides = MemorySummarizer.Draft(
            round: 21,
            user: "I moved to Sweden after my 31st birthday",
            assistant: "I bought a violin last Thursday"
        )
        let bothDigest = MemorySummarizer.digest([bothSides], maxLineChars: budget)
        check(bothDigest.contains("Sweden") && bothDigest.contains("birthday"),
              "user-side detail beyond the old 24-character prefix survives")
        check(bothDigest.contains("violin") && bothDigest.contains("Thursday"),
              "assistant-side content is retained alongside user content")
        check(bothDigest.count <= budget, "one rendered turn stays within its hard character cap")

        let chunk = (1...MemorySummarizer.chunkRounds).map { turn in
            MemorySummarizer.Draft(round: turn, user: "user-\(turn)-detail", assistant: "reply-\(turn)-detail")
        }
        let chunkDigest = MemorySummarizer.digest(chunk, maxLineChars: budget)
        check(chunkDigest.count <= MemorySummarizer.maxCharsPerSummary,
              "full summary chunk respects its computed hard bound")

        let denseEnglish = MemorySummarizer.compact(
            "Hi there. I earned a Business degree last spring.", budget: 35)
        check(denseEnglish.contains("Business degree") && !denseEnglish.contains("Hi there")
              && denseEnglish.count <= 35,
              "English compact selects the content-dense sentence before clipping: \(denseEnglish)")
        let laterTie = MemorySummarizer.compact("alpha beta gamma. delta epsilon zeta.", budget: 25)
        check(laterTie == "delta epsilon zeta.",
              "equal-content English sentences keep deterministic later-sentence tie break: \(laterTie)")
        let cjkCompact = MemorySummarizer.compact("春天开花。秋日落叶纷纷。", budget: 10)
        check(cjkCompact == "春天开花。秋日落叶…",
              "CJK compact keeps the original head-clipping path: \(cjkCompact)")

        if failures.isEmpty {
            print("SUMMARY_EXTRACTION_PASS checks=\(checks) line_budget=\(budget)")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            fputs("SUMMARY_EXTRACTION_FAIL checks=\(checks) failures=\(failures.count) line_budget=\(budget)\n", stderr)
            exit(1)
        }
    }
}
