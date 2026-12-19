import Foundation
import CoreML

// Raw evidence keeps a token's position even when the same character occurs twice.
struct ProofreadHypothesis {
    let offset: NSRange
    let old: String
    let new: String
    let directRank: Int
    let maskedRank: Int
    let lexicalCandidate: Bool
    let features: [Double]
    let anchored: Bool
}

struct ProofreadRanker: Codable {
    struct Node: Codable {
        let feature: Int
        let threshold: Double
        let left: Int
        let right: Int
        let value: Double
    }
    let schema: Int
    let masked: Bool
    var sparse: Bool? = nil
    let bias: Double
    let offset: Double
    let trees: [[Node]]

    func logOdds(_ features: [Double]) -> Double {
        var score = bias + offset
        for tree in trees {
            var i = 0
            while tree[i].feature >= 0 {
                let node = tree[i]
                i = features[node.feature] <= node.threshold ? node.left : node.right
            }
            score += tree[i].value
        }
        return score
    }

    func probability(_ features: [Double]) -> Double {
        1 / (1 + exp(-logOdds(features)))
    }

    func validate() throws {
        guard schema == 1, bias.isFinite, offset.isFinite, trees.count <= 256 else { throw ProofreadFailure.mismatch }
        for tree in trees {
            guard !tree.isEmpty else { throw ProofreadFailure.mismatch }
            for (i, n) in tree.enumerated() {
                guard n.value.isFinite, n.threshold.isFinite,
                      n.feature == -1 || ((0..<ProofreadContext.featureCount).contains(n.feature) &&
                          n.left > i && n.right > i && n.left < tree.count && n.right < tree.count) else {
                    throw ProofreadFailure.mismatch
                }
            }
        }
    }
}

final class ProofreadContext {
    struct Confusions: Decodable {
        let vocabularySHA256: String
        let pinyin: [String]
        let alternatives: [[[Int]]]
    }
    private struct Counts {
        var general: UInt32
        var domain: UInt16
        var dictionary: UInt16
    }
    private struct Predictions {
        var ids = [Int]()
        var logP = [Double]()
        func prob(_ token: Int) -> Double {
            guard let i = ids.firstIndex(of: token) else { return -30 }
            return logP[i]
        }
    }

    static let featureCount = 30
    private let confusions: Confusions
    private let grams: [UInt64: Counts]

    init(pack: URL) throws {
        let decoder = JSONDecoder()
        confusions = try decoder.decode(Confusions.self, from: Data(contentsOf: pack.appendingPathComponent("context.json")))
        guard confusions.vocabularySHA256 == "45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c",
              confusions.pinyin.count == 21128, confusions.alternatives.count == 21128,
              confusions.alternatives.allSatisfy({ $0.count <= 40 && $0.allSatisfy { $0.count == 2 && (0..<21128).contains($0[0]) && $0[1] >= 0 } })
        else { throw ProofreadFailure.mismatch }
        let data = try Data(contentsOf: pack.appendingPathComponent("ngrams.bin"), options: .mappedIfSafe)
        guard data.count % 16 == 0 else { throw ProofreadFailure.mismatch }
        var result = [UInt64: Counts](minimumCapacity: data.count / 16)
        data.withUnsafeBytes { bytes in
            for i in stride(from: 0, to: bytes.count, by: 16) {
                let key = bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                result[key] = Counts(general: bytes.loadUnaligned(fromByteOffset: i + 8, as: UInt32.self),
                                     domain: bytes.loadUnaligned(fromByteOffset: i + 12, as: UInt16.self),
                                     dictionary: bytes.loadUnaligned(fromByteOffset: i + 14, as: UInt16.self))
            }
        }
        grams = result
    }

    // Same overlapping central 48-token blocks used by the original model and fine-tuning.
    private func predict(_ model: MLModel, ids values: [Int], hiding positions: Set<Int>?) throws -> [Predictions] {
        try Task.checkCancellation()
        let ids = try MLMultiArray(shape: [1,64], dataType: .int32)
        let mask = try MLMultiArray(shape: [1,64], dataType: .int32)
        let x = ids.dataPointer.assumingMemoryBound(to: Int32.self)
        let m = mask.dataPointer.assumingMemoryBound(to: Int32.self)
        for i in 0..<64 {
            let hide = positions?.contains(i) == true
            x[i] = i < values.count ? Int32(hide ? 103 : values[i]) : 0
            m[i] = i < values.count ? 1 : 0
        }
        let f = try MLDictionaryFeatureProvider(dictionary: ["ids": ids, "mask": mask])
        let out = try model.prediction(from: f)
        guard let indices = out.featureValue(for: "topIDs")?.multiArrayValue,
              let scores = out.featureValue(for: "topScores")?.multiArrayValue,
              indices.shape == [1,64,8], scores.shape == indices.shape,
              indices.dataType == .int32, scores.dataType == .float32 else { throw ProofreadFailure.mismatch }
        let idsOut = indices.dataPointer.assumingMemoryBound(to: Int32.self)
        let logOut = scores.dataPointer.assumingMemoryBound(to: Float.self)
        let a = indices.strides.map(\.intValue), b = scores.strides.map(\.intValue)
        var result = Array(repeating: Predictions(), count: values.count)
        for i in 1..<(values.count - 1) where positions?.contains(i) ?? true {
            for k in 0..<8 {
                let id = Int(idsOut[i*a[1] + k*a[2]])
                guard (0..<21128).contains(id) else { throw ProofreadFailure.mismatch }
                result[i].ids.append(id)
                result[i].logP.append(max(-30, min(0, Double(logOut[i*b[1]+k*b[2]]))))
            }
        }
        return result
    }

    // Six maxima: public corpus, adapted domain corpus and independent dictionary;
    // keep two-character evidence separate from 3/4-character contextual evidence.
    private func lexical(_ chars: [UInt16], at pos: Int, replacing value: UInt16) -> [Double] {
        var features = Array(repeating: 0.0, count: 8)
        features[6] = log1p(Double(grams[UInt64(value)]?.general ?? 0))
        for start in max(0,pos-3)...pos {
            var key: UInt64 = 0
            for i in start..<min(start+4,chars.count) {
                let unit = i == pos ? value : chars[i]
                guard (0x3400...0x9fff).contains(unit) else { break }
                key = (key << 16) | UInt64(unit)
                guard i >= pos, i > start, let count = grams[key] else { continue }
                let base = i - start == 1 ? 0 : 3
                features[base] = max(features[base], log1p(Double(count.general)))
                features[base+1] = max(features[base+1], log1p(Double(count.domain)))
                features[base+2] = max(features[base+2], Double(count.dictionary & 0x7fff) / 100)
                if count.dictionary >= 32768 { features[7] = 1 }
            }
        }
        return features
    }

    // A neural token has a position. Require unique literal evidence before returning
    // its minimal range. Free-form review and saved auto rules still use strict locate().
    static func uniquelyAnchored(_ range: NSRange, in text: NSString) -> Bool {
        let unit = text.substring(with: range)
        let first = text.range(of: unit, options: .literal)
        guard first.location != NSNotFound else { return false }
        func unique(_ r: NSRange) -> Bool {
            let anchor = text.substring(with: r)
            guard text.range(of: anchor, options: .literal) == r else { return false }
            let start = r.location + 1
            return text.range(of: anchor, options: .literal,
                              range: NSRange(location: start, length: text.length-start)).location == NSNotFound
        }
        if first == range && unique(range) { return true }
        let lo = max(0, range.location - 2), hi = min(text.length, NSMaxRange(range) + 2)
        let anchor = text.rangeOfComposedCharacterSequences(for: NSRange(location: lo, length: hi-lo))
        return unique(anchor)
    }

    private func sparseGroups(_ direct: [Predictions], tokens: [ProofreadTokenizer.Token], start: Int,
                              lo: Int, tokenizer: ProofreadTokenizer, chars: [UInt16]) -> [Set<Int>] {
        var priority: [(Int, Double)] = []
        for i in start..<min(start+48,tokens.count) {
            let token = tokens[i]
            guard let r = token.editable, r.length == 1, token.id != 100 else { continue }
            let index = i-lo+1, p = direct[index]
            let original = lexical(chars, at: r.location, replacing: chars[r.location])
            var best = -Double.infinity
            for alt in p.ids.prefix(5) where alt != token.id {
                let word = tokenizer.vocabulary[alt]
                guard word.utf16.count == 1, let c = word.first, ProofreadTokenizer.isHan(c), let unit = word.utf16.first else { continue }
                let replacement = lexical(chars, at: r.location, replacing: unit)
                let gain = (0..<6).map { replacement[$0]-original[$0] }.max() ?? 0
                best = max(best,p.prob(alt)-p.prob(token.id)+0.8*min(6,max(0,gain)))
            }
            priority.append((index,best))
        }
        var groups = [Set<Int>(),Set<Int>()]
        for (i,_) in priority.sorted(by: { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }).prefix(10) {
            let best = groups.indices.filter { groups[$0].count < 5 }.max { a,b in
                let gapA = groups[a].map { abs($0-i) }.min() ?? Int.max
                let gapB = groups[b].map { abs($0-i) }.min() ?? Int.max
                return gapA < gapB
            }
            if let best { groups[best].insert(i) }
        }
        return groups.filter { !$0.isEmpty }
    }

    func evidence(model: MLModel, maskedModel: MLModel? = nil, tokenizer: ProofreadTokenizer, sentence: String,
                  masked: Bool, sparse: Bool = false) throws -> [ProofreadHypothesis] {
        let tokens = tokenizer.encode(sentence), chars = Array(sentence.utf16), ns = sentence as NSString
        var result: [ProofreadHypothesis] = []
        for start in stride(from: 0, to: tokens.count, by: 48) {
            let lo = max(0,start-7), hi = min(tokens.count,start+55)
            let ids = [101] + tokens[lo..<hi].map(\.id) + [102]
            let direct = try predict(model, ids: ids, hiding: nil)
            var masks = Array(repeating: Predictions(), count: ids.count)
            if masked {
                let groups = sparse ? sparseGroups(direct, tokens: tokens, start: start, lo: lo, tokenizer: tokenizer, chars: chars)
                    : (0..<4).map { phase in Set((1..<(ids.count-1)).filter { $0%4 == phase }) }.filter { !$0.isEmpty }
                for group in groups {
                    let slice = try predict(maskedModel ?? model, ids: ids, hiding: group)
                    for i in group { masks[i] = slice[i] }
                }
            }
            for i in start..<min(start+48,tokens.count) {
                guard let range = tokens[i].editable, range.length == 1, tokens[i].id != 100 else { continue }
                let pos = range.location, oldID = tokens[i].id, index = i-lo+1
                let raw = direct[index], context = masks[index], old = ns.substring(with: range)
                let original = lexical(chars, at: pos, replacing: chars[pos])
                let pairs = confusions.alternatives[oldID]
                var ids = raw.ids + context.ids + pairs.map { $0[0] }
                var seen = Set<Int>()
                ids.removeAll { $0 == oldID || !seen.insert($0).inserted }
                let anchored = Self.uniquelyAnchored(range, in: ns)
                for id in ids {
                    let new = tokenizer.vocabulary[id]
                    guard new.utf16.count == 1, let c = new.first, ProofreadTokenizer.isHan(c), let unit = new.utf16.first else { continue }
                    let r = raw.ids.firstIndex(of: id).map { $0+1 } ?? 0
                    let m = context.ids.firstIndex(of: id).map { $0+1 } ?? 0
                    let word = lexical(chars, at: pos, replacing: unit)
                    let pair = pairs.first(where: { $0[0] == id })
                    let support = pair?[1] ?? 0
                    let lexicalCandidate = pair != nil && (0..<6).contains { word[$0] > original[$0] && word[$0] >= 0.69 }
                    if r == 0 && m == 0 && !lexicalCandidate { continue }
                    var f = [raw.prob(id),raw.prob(oldID),context.prob(id),context.prob(oldID),
                             Double(r == 0 ? 9 : r),Double(m == 0 ? 9 : m),
                             confusions.pinyin[id] == confusions.pinyin[oldID] ? 1.0 : 0.0, log1p(Double(support))]
                    f.append(contentsOf: original)
                    f.append(contentsOf: word)
                    f.append(contentsOf: (0..<6).map { word[$0]-original[$0] })
                    result.append(ProofreadHypothesis(offset: range, old: old, new: new, directRank: r,
                        maskedRank: m, lexicalCandidate: lexicalCandidate, features: f, anchored: anchored))
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    func edits(from evidence: [ProofreadHypothesis], ranker: ProofreadRanker,
               unfinishedTail: NSRange? = nil) -> [ProofreadEdit] {
        var best = [Int: ProofreadEdit]()
        for h in evidence where h.anchored {
            let prior = ranker.logOdds(h.features)
            let score = ranker.masked ? ProofreadRanking.contextualLogOdds(prior, features: h.features) : prior
            let liveScore = ranker.masked ? ProofreadRanking.liveLogOdds(score, for: h, unfinishedTail: unfinishedTail) : score
            let confidence = 1 / (1 + exp(-liveScore))
            guard confidence >= 0.10, confidence > (best[h.offset.location]?.confidence ?? 0) else { continue }
            best[h.offset.location] = ProofreadEdit(old: h.old, new: h.new, range: h.offset,
                                                    confidence: confidence, source: "MacBERT")
        }
        return best.values.sorted { $0.range.location < $1.range.location }
    }
}
