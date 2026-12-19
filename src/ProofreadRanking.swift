import Foundation

enum ProofreadRanking {
    // The contextual pack exports eight predictions per position. Clipping
    // bounds the evidence from a character missing from either shortlist.
    private static func margin(replacement: Double, original: Double, limit: Double) -> Double {
        max(-limit, min(limit, replacement - original))
    }

    static func contextualLogOdds(_ prior: Double, features: [Double]) -> Double {
        prior + 0.22 * margin(replacement: features[0], original: features[1], limit: 5)
              + 0.09 * margin(replacement: features[2], original: features[3], limit: 4) - 0.15
    }

    static func unfinishedTail(in sentence: String) -> NSRange? {
        let last = sentence.lastIndex { !$0.isWhitespace || $0.isNewline }
        guard let last, ProofreadTokenizer.isHan(sentence[last]) else { return nil }
        let end = sentence.index(after: last)
        let tail = sentence[..<end].reversed().prefix(while: ProofreadTokenizer.isHan).prefix(3)
        let start = sentence.index(end, offsetBy: -tail.count)
        return NSRange(start..<end, in: sentence)
    }

    static func liveLogOdds(_ score: Double, for hypothesis: ProofreadHypothesis, unfinishedTail: NSRange?) -> Double {
        guard let unfinishedTail, NSIntersectionRange(hypothesis.offset, unfinishedTail).length > 0,
              hypothesis.features[6] == 1 else { return score }
        let features = hypothesis.features
        // Word endings are often ambiguous until the next character. A
        // directly preferred substitution can still appear during a pause.
        let direct = margin(replacement: features[0], original: features[1], limit: 5)
        let contextual = margin(replacement: features[2], original: features[3], limit: 4)
        return score - max(0, 0.85 - 0.30 * max(direct, 0) - 0.15 * max(contextual, 0))
    }
}
