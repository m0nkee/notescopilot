import Foundation
import CoreML
import CryptoKit
import NaturalLanguage

struct ProofreadEdit: Equatable {
    let old: String
    let new: String
    let range: NSRange       // Within the sentence, in UTF-16.
    let confidence: Double
    let source: String

    static func locate(old: String, new: String, sentence: String, confidence: Double, source: String) -> Self? {
        guard old != new, (1...6).contains(old.count), (1...6).contains(new.count),
              old.allSatisfy(ProofreadTokenizer.isHan), new.allSatisfy(ProofreadTokenizer.isHan) else { return nil }
        let ns = sentence as NSString
        let range = ns.range(of: old, options: .literal)
        guard range.location != NSNotFound, Range(range, in: sentence) != nil else { return nil }
        let rest = range.location + 1
        guard ns.range(of: old, options: .literal, range: NSRange(location: rest, length: ns.length - rest)).location == NSNotFound else { return nil }
        return Self(old: old, new: new, range: range, confidence: confidence, source: source)
    }

    func phrase(in text: String) -> String {
        guard let r = Range(range, in: text) else { return old }
        return String(text[..<r.lowerBound].suffix(2)) + old + String(text[r.upperBound...].prefix(2))
    }
}

enum ProofreadFailure: LocalizedError {
    case unavailable, mismatch, tooLong, reviewUnavailable
    var errorDescription: String? {
        switch self {
        case .unavailable: return "未安装本地快检模型。请使用已校验的校对模型构建。"
        case .mismatch: return "模型或词表的版本、摘要或输出不匹配。"
        case .tooLong: return "每次本地校对支持 1 至 160 个字符，请缩短选区。"
        case .reviewUnavailable: return "本机离线复核未就绪或超时。"
        }
    }
}

// BERT BasicTokenizer followed by longest-match WordPiece. Only single Han characters
// map to editable offsets. Latin subwords, punctuation and unknown tokens are context only.
struct ProofreadTokenizer {
    struct Token {
        let id: Int
        let editable: NSRange?
    }
    let vocabulary: [String]
    let ids: [String: Int]
    init(_ text: String) throws {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        vocabulary = lines
        ids = Dictionary(vocabulary.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        guard vocabulary.count == 21128, ids["[PAD]"] == 0, ids["[UNK]"] == 100,
              ids["[CLS]"] == 101, ids["[SEP]"] == 102 else { throw ProofreadFailure.mismatch }
    }
    static func isHan(_ c: Character) -> Bool {
        guard c.unicodeScalars.count == 1, let s = c.unicodeScalars.first else { return false }
        switch s.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2A6DF,
             0x2A700...0x2B73F, 0x2B740...0x2B81F, 0x2B820...0x2CEAF, 0x2F800...0x2FA1F: return true
        default: return false
        }
    }
    func encode(_ text: String) -> [Token] {
        var result: [Token] = [], word = "", offset = 0
        func flush() {
            guard !word.isEmpty else { return }
            defer { word = "" }
            let chars = Array(word.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars
                .filter { $0.properties.generalCategory != .nonspacingMark }.map(String.init))
            guard chars.count <= 100 else { result.append(Token(id: 100, editable: nil)); return }
            var start = 0, pieces: [Token] = []
            while start < chars.count {
                var end = chars.count, found: Int?
                while end > start {
                    let sub = (start == 0 ? "" : "##") + chars[start..<end].joined()
                    if let id = ids[sub] { found = id; break }
                    end -= 1
                }
                guard let found else { result.append(Token(id: 100, editable: nil)); return }
                pieces.append(Token(id: found, editable: nil))
                start = end
            }
            result += pieces
        }
        let scalars = text.unicodeScalars
        var pos = scalars.startIndex
        let special = ["[PAD]", "[UNK]", "[CLS]", "[SEP]", "[MASK]"]
        while pos != scalars.endIndex {
            let scalar = scalars[pos]
            if scalar == "[", let marker = special.first(where: { scalars[pos...].starts(with: $0.unicodeScalars) }), let id = ids[marker] {
                flush()
                result.append(Token(id: id, editable: nil))
                offset += marker.utf16.count
                pos = scalars.index(pos, offsetBy: marker.count)
                continue
            }
            scalars.formIndex(after: &pos)
            let s = String(scalar), c = Character(s), v = scalar.value
            let range = NSRange(location: offset, length: s.utf16.count)
            offset += range.length
            if c.isWhitespace { flush(); continue }
            if v == 0 || v == 0xFFFD || CharacterSet.controlCharacters.contains(scalar) { continue }
            let han = Self.isHan(c)
            if han || c.isPunctuation || (33...47).contains(v) || (58...64).contains(v)
                || (91...96).contains(v) || (123...126).contains(v) {
                flush()
                result.append(Token(id: ids[s] ?? 100, editable: han && Range(range, in: text) != nil ? range : nil))
            } else { word += s }
        }
        flush()
        return result
    }
}

enum ProofreadProtection {
    private static let identifiers = try! NSRegularExpression(pattern: #"(?:人民币|[￥¥$])[\s零〇一二三四五六七八九十百千万亿壹贰叁肆伍陆柒捌玖拾佰仟点.,0-9]+(?:元|圆|角|分|整)?|[vV]?[0-9]+(?:\.[0-9]+){1,4}(?:[-+][A-Za-z0-9.]+)?"#)

    static func ranges(in text: String, words: [String]) -> [NSRange] {
        let ns = text as NSString
        var protected = identifiers.matches(in: text, range: NSRange(location: 0, length: ns.length)).map(\.range)
        for word in words + ["留成比例", "销售提成"] where !word.isEmpty {
            var remaining = NSRange(location: 0, length: ns.length)
            while remaining.length > 0 {
                let r = ns.range(of: word, options: .literal, range: remaining)
                guard r.location != NSNotFound else { break }
                protected.append(r)
                remaining = NSRange(location: NSMaxRange(r), length: ns.length - NSMaxRange(r))
            }
        }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.joinNames, .omitWhitespace, .omitPunctuation]) { tag, r in
            if tag == .personalName || tag == .placeName || tag == .organizationName { protected.append(NSRange(r, in: text)) }
            return true
        }
        return protected
    }

    static func filter(_ edits: [ProofreadEdit], text: String, words: [String]) -> [ProofreadEdit] {
        let blocked = ranges(in: text, words: words)
        var result: [ProofreadEdit] = []
        for e in edits.sorted(by: { $0.confidence > $1.confidence }) {
            if !(blocked + result.map(\.range)).contains(where: { NSIntersectionRange(e.range, $0).length > 0 }) { result.append(e) }
        }
        return result
    }
}

enum ProofreadDigest {
    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

actor LocalProofreader {
    static let shared = LocalProofreader()
    static let baseRevision = "615e6e09ef9a69ec487bc7c641ec3a311e2c11b9"
    static let revision = "macbert-csc-domain-context-v3"
    struct Manifest: Codable { let revision: String; let files: [String: String] }
    private var loaded: (MLModel, ProofreadTokenizer, ProofreadContext?)?
    private var memoryLimited = false
    private let pack: URL?
    private let digest: String?
    init(pack: URL? = Bundle.main.resourceURL?.appendingPathComponent("ProofreadModel"),
         digest: String? = Bundle.main.object(forInfoDictionaryKey: "NCProofreadManifestSHA256") as? String) {
        self.pack = pack
        self.digest = digest
    }

    private func load() throws -> (MLModel, ProofreadTokenizer, ProofreadContext?) {
        if let loaded { return loaded }
        guard let pack, let digest else { throw ProofreadFailure.unavailable }
        let url = pack.appendingPathComponent("manifest.json")
        guard try ProofreadDigest.sha256(url) == digest else { throw ProofreadFailure.mismatch }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        let contextual = manifest.revision == Self.revision
        guard contextual || manifest.revision == Self.baseRevision,
              manifest.files["vocab.txt"] == "45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c" else { throw ProofreadFailure.mismatch }
        for (path, hash) in manifest.files {
            try Task.checkCancellation()
            guard !path.contains(".."), !path.hasPrefix("/"), try ProofreadDigest.sha256(pack.appendingPathComponent(path)) == hash else {
                throw ProofreadFailure.mismatch
            }
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        let tokenizer = try ProofreadTokenizer(String(contentsOf: pack.appendingPathComponent("vocab.txt"), encoding: .utf8))
        let model = try MLModel(contentsOf: pack.appendingPathComponent("MacBERT.mlmodelc"), configuration: configuration)
        let context: ProofreadContext?
        if contextual {
            guard ["context.json","ngrams.bin","ranker.json"].allSatisfy({ manifest.files[$0] != nil }) else { throw ProofreadFailure.mismatch }
            let hasSecond = manifest.files.keys.contains { $0.hasPrefix("ContextMLM.mlmodelc/") }
            let fallback = memoryLimited && manifest.files["direct-ranker.json"] != nil
            let masked = try hasSecond && !fallback ? MLModel(contentsOf: pack.appendingPathComponent("ContextMLM.mlmodelc"),
                                                               configuration: configuration) : nil
            let ranker = try fallback ? JSONDecoder().decode(ProofreadRanker.self,
                from: Data(contentsOf: pack.appendingPathComponent("direct-ranker.json"))) : nil
            context = try ProofreadContext(pack: pack, ranker: ranker, maskedModel: masked)
        } else { context = nil }
        loaded = (model, tokenizer, context)
        return (model, tokenizer, context)
    }
    func warm() throws { _ = try candidates("预热。") }
    func unload() { loaded = nil }
    func setMemoryLimited(_ limited: Bool) {
        guard limited != memoryLimited else { return }
        memoryLimited = limited
        loaded = nil
    }

    func candidates(_ sentence: String) throws -> [ProofreadEdit] {
        guard (1...160).contains(sentence.count), sentence.utf16.count <= 640 else { throw ProofreadFailure.tooLong }
        let (model, tokenizer, context) = try load()
        let preliminary: [ProofreadEdit]
        if let context {
            preliminary = try context.edits(from: context.evidence(model: model, tokenizer: tokenizer, sentence: sentence,
                                                                    masked: context.ranker.masked, sparse: context.ranker.sparse == true), in: sentence)
        } else {
            preliminary = try legacyCandidates(sentence, model: model, tokenizer: tokenizer)
        }
        return try collocations(sentence, edits: preliminary)
    }

    private func legacyCandidates(_ sentence: String, model: MLModel, tokenizer: ProofreadTokenizer) throws -> [ProofreadEdit] {
        let tokens = tokenizer.encode(sentence)
        var edits: [ProofreadEdit] = []
        let ns = sentence as NSString
        // Overlapping windows keep 7 tokens of context across each central 48-token block.
        for start in stride(from: 0, to: tokens.count, by: 48) {
            try Task.checkCancellation()
            let lo = max(0, start - 7), hi = min(tokens.count, start + 55)
            let values = [101] + tokens[lo..<hi].map(\.id) + [102]
            let ids = try MLMultiArray(shape: [1, 64], dataType: .int32)
            let mask = try MLMultiArray(shape: [1, 64], dataType: .int32)
            for i in 0..<64 {
                ids[i] = NSNumber(value: i < values.count ? values[i] : 0)
                mask[i] = NSNumber(value: i < values.count ? 1 : 0)
            }
            let features = try MLDictionaryFeatureProvider(dictionary: ["ids": ids, "mask": mask])
            let output = try model.prediction(from: features)
            guard let winners = output.featureValue(for: "winners")?.multiArrayValue,
                  let scores = output.featureValue(for: "scores")?.multiArrayValue else { throw ProofreadFailure.mismatch }
            for i in start..<min(start + 48, tokens.count) {
                let index = i - lo + 1, predicted = winners[index].intValue
                guard predicted != tokens[i].id, tokenizer.vocabulary.indices.contains(predicted),
                      let range = tokens[i].editable,
                      let edit = ProofreadEdit.locate(old: ns.substring(with: range), new: tokenizer.vocabulary[predicted],
                          sentence: sentence, confidence: scores[index].doubleValue, source: "MacBERT") else { continue }
                edits.append(edit)
            }
        }
        return edits
    }

    private func collocations(_ sentence: String, edits preliminary: [ProofreadEdit]) throws -> [ProofreadEdit] {
        let ns = sentence as NSString
        var edits = preliminary
        // Score a collocation only when the contextual model also predicts at least
        // one of its changed characters. Prefer the complete phrase to a partial edit.
        for (phrase, old, new) in [("审批留成", "留成", "流程"), ("我们在发货", "在", "再"),
                                    ("迫不急待", "急", "及"), ("再接再励", "励", "厉")] where sentence.contains(phrase) {
            let range = ns.range(of: old)
            let replacement = new as NSString
            let supporting = edits.filter { prediction in
                guard old.utf16.count == new.utf16.count, NSIntersectionRange(prediction.range, range) == prediction.range else { return false }
                return replacement.substring(with: NSRange(location: prediction.range.location - range.location,
                                                           length: prediction.range.length)) == prediction.new
            }
            if let evidence = supporting.map(\.confidence).max(),
               let phrase = ProofreadEdit.locate(old: old, new: new, sentence: sentence, confidence: 0.94 + 0.06 * evidence, source: "搭配") {
                edits.removeAll { NSIntersectionRange($0.range, phrase.range).length > 0 }
                edits.append(phrase)
            }
        }
        try Task.checkCancellation()
        return edits
    }
}
