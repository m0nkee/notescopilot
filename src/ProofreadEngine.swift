import Foundation
import CoreML
import CryptoKit
import NaturalLanguage
import OSLog

enum ProofreadTrace {
    private static let environment = ProcessInfo.processInfo.environment
    private static let enabled = environment["NC_INLINE_PROOFREAD_TRACE"] == "1"
    private static let logger = Logger(subsystem: "com.notescopilot.inline-proofread", category: "pipeline")
    private static let file = environment["NC_INLINE_PROOFREAD_TRACE_FILE"].flatMap(TraceFile.init)

    // The optional exclusive local file is immediately readable by the test observer.
    // Trace details contain only states, counts and timings.
    static func record(_ stage: String, _ detail: @autoclosure () -> String = "") {
        guard enabled else { return }
        let message = detail()
        if let file { file.append(stage, message) }
        else { logger.notice("\(ProcessInfo.processInfo.systemUptime, privacy: .public) \(stage, privacy: .public) \(message, privacy: .public)") }
    }

    private final class TraceFile: @unchecked Sendable {
        private let handle: FileHandle
        private let heartbeat: DispatchSourceTimer
        private let lock = NSLock()
        private var sequence = 0
        private let pid = ProcessInfo.processInfo.processIdentifier

        init?(_ path: String) {
            guard path.hasPrefix("/") else { return nil }
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            heartbeat = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            append("trace", "file-open")
            heartbeat.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(25))
            heartbeat.setEventHandler { [weak self] in self?.append("heartbeat", "") }
            heartbeat.activate()
        }

        func append(_ stage: String, _ detail: String) {
            lock.lock()
            defer { lock.unlock() }
            sequence += 1
            let uptime = ProcessInfo.processInfo.systemUptime * 1000
            let row = "\(sequence)\t\(pid)\t\(uptime)\t\(stage)\t\(detail)\n"
            try? handle.write(contentsOf: Data(row.utf8))
        }
    }
}

struct ProofreadEdit: Equatable, Codable, Sendable {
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
    case unavailable, mismatch, tooLong, reviewUnavailable, memoryPressure
    var errorDescription: String? {
        switch self {
        case .unavailable: return L10n.text("The local proofreading model is missing.")
        case .mismatch: return L10n.text("The proofreading model or vocabulary failed verification, or returned incompatible output.")
        case .tooLong: return L10n.text("Local proofreading accepts 1 to 160 characters. Shorten the selection and try again.")
        case .reviewUnavailable: return L10n.text("Offline review is unavailable or timed out.")
        case .memoryPressure: return L10n.text("Waiting for memory to become available")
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
    private static let literalTokens = try! NSRegularExpression(
        pattern: #"(?<!`)(`+)[^`\r\n]+\1(?!`)|(?i:https?://)[A-Za-z0-9][A-Za-z0-9.:-]*(?:[/#?][^\s<>()\[\]{}"',;，。；：！？、（）《》「」【】]*)?|(?<![\p{L}\p{N}_])[@#][\p{L}\p{N}_-]+"#
    )

    static func ranges(in text: String, words: [String]) -> [NSRange] {
        let ns = text as NSString
        let extent = NSRange(location: 0, length: ns.length)
        var protected = identifiers.matches(in: text, range: extent).map(\.range)
        protected += literalTokens.matches(in: text, range: extent).map(\.range)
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
    static let shared = LocalProofreader(usesDelivery: true)
    static let baseRevision = "615e6e09ef9a69ec487bc7c641ec3a311e2c11b9"
    static let revision = "macbert-csc-domain-context-v3"
    struct Manifest: Codable { let revision: String; let files: [String: String] }
    enum Pressure: String, Sendable { case normal, warning, critical }
    enum Usage { case explicit, live }
    struct ChromePackRevision: Equatable, Sendable {
        let pack: UUID
        let pressure: Pressure
    }
    private struct Context {
        let data: ProofreadContext
        let ranker: ProofreadRanker
        let directRanker: ProofreadRanker?
        let maskedFiles: [String: String]
    }
    private struct Pack {
        let directory: URL
        let directoryStamp: ProofreadModelFile.Stamp
        let digest: String
        let stamps: [String: ProofreadModelFile.Stamp]
        let revision = UUID()
        let model: MLModel
        let tokenizer: ProofreadTokenizer
        let context: Context?

        func filesAreCurrent() -> Bool {
            guard (try? ProofreadModelFile.directoryStamp(directory)) == directoryStamp else { return false }
            return stamps.allSatisfy { path, stamp in
                (try? ProofreadModelFile.Stamp(ProofreadModelFile.openRead(path, in: directory))) == stamp
            }
        }
    }
    private var loaded: Pack?
    private var maskedModel: MLModel?
    private var pressure = Pressure.normal
    private var pressureSequence = 0
    private let pack: URL?
    private let digest: String?
    private let usesDelivery: Bool
    init(pack: URL? = Bundle.main.resourceURL?.appendingPathComponent("ProofreadModel"),
         digest: String? = Bundle.main.object(forInfoDictionaryKey: "NCProofreadManifestSHA256") as? String,
         usesDelivery: Bool = false) {
        self.pack = pack
        self.digest = digest
        self.usesDelivery = usesDelivery
    }

    private func loadModel(_ url: URL) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    private func verify(_ files: [String: String], in pack: URL,
                        isCurrent: @Sendable () -> Bool = { true }) throws -> [String: ProofreadModelFile.Stamp] {
        var stamps: [String: ProofreadModelFile.Stamp] = [:]
        for (path, hash) in files {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            let file = try ProofreadModelFile.openRead(path, in: pack)
            let stamp = try ProofreadModelFile.Stamp(file)
            guard try ProofreadModelFile.digest(file) == hash, try ProofreadModelFile.Stamp(file) == stamp else {
                throw ProofreadFailure.mismatch
            }
            stamps[path] = stamp
        }
        return stamps
    }

    private func resolve(localOnly: Bool = false, isCurrent: @Sendable () -> Bool = { true }) async throws -> Pack {
        if let loaded {
            if loaded.filesAreCurrent() { return loaded }
            unload(reason: "installed-pack-changed")
        }
        if !usesDelivery {
            guard let pack, let digest else { throw ProofreadFailure.unavailable }
            return try load(pack, digest: digest, isCurrent: isCurrent)
        }
        let delivery = await ProofreadModelDelivery.shared
        let location = if localOnly {
            try await delivery.requireLocalModel()
        } else {
            try await delivery.requireModel()
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard pressure != .critical else { throw ProofreadFailure.memoryPressure }
        if let loaded {
            if loaded.filesAreCurrent() { return loaded }
            unload(reason: "installed-pack-changed")
        }
        do { return try load(location.directory, digest: location.manifestSHA256, isCurrent: isCurrent) }
        catch is CancellationError { throw CancellationError() }
        catch {
            await delivery.invalidate(location.directory)
            throw error
        }
    }

    private func load(_ pack: URL, digest: String, isCurrent: @Sendable () -> Bool = { true }) throws -> Pack {
        let normalized = pack.standardizedFileURL
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        ProofreadTrace.record("model-load", "verification-started")
        let directoryStamp = try ProofreadModelFile.directoryStamp(normalized)
        let source = try ProofreadModelFile.openRead("manifest.json", in: normalized)
        let manifestStamp = try ProofreadModelFile.Stamp(source)
        guard try ProofreadModelFile.digest(source) == digest,
              try ProofreadModelFile.Stamp(source) == manifestStamp else { throw ProofreadFailure.mismatch }
        try source.seek(toOffset: 0)
        let manifest = try JSONDecoder().decode(Manifest.self, from: source.readToEnd() ?? Data())
        let contextual = manifest.revision == Self.revision
        guard contextual || manifest.revision == Self.baseRevision,
              manifest.files["vocab.txt"] == "45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c" else { throw ProofreadFailure.mismatch }
        var stamps = try verify(manifest.files, in: normalized, isCurrent: isCurrent)
        stamps["manifest.json"] = manifestStamp
        ProofreadTrace.record("model-load", "verification-finished files=\(manifest.files.count)")
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let tokenizer = try ProofreadTokenizer(String(contentsOf: normalized.appendingPathComponent("vocab.txt"), encoding: .utf8))
        ProofreadTrace.record("model-load", "direct-started")
        let model = try loadModel(normalized.appendingPathComponent("MacBERT.mlmodelc"))
        ProofreadTrace.record("model-load", "direct-finished")
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let context: Context?
        if contextual {
            guard ["context.json","ngrams.bin","ranker.json"].allSatisfy({ manifest.files[$0] != nil }) else { throw ProofreadFailure.mismatch }
            ProofreadTrace.record("model-load", "context-started")
            func ranker(_ name: String) throws -> ProofreadRanker {
                let ranker = try JSONDecoder().decode(ProofreadRanker.self, from: Data(contentsOf: normalized.appendingPathComponent(name)))
                try ranker.validate()
                return ranker
            }
            context = try Context(data: ProofreadContext(pack: normalized), ranker: ranker("ranker.json"),
                                  directRanker: manifest.files["direct-ranker.json"] != nil ? ranker("direct-ranker.json") : nil,
                                  maskedFiles: manifest.files.filter { $0.key.hasPrefix("ContextMLM.mlmodelc/") })
            ProofreadTrace.record("model-load", "context-finished")
        } else { context = nil }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let verified = Pack(directory: normalized, directoryStamp: directoryStamp, digest: digest,
                            stamps: stamps, model: model, tokenizer: tokenizer, context: context)
        guard verified.filesAreCurrent() else { throw ProofreadFailure.mismatch }
        loaded = verified
        maskedModel = nil
        ProofreadTrace.record("model-cache", "pack-ready mode=\(pressure)")
        return verified
    }

    private func masked(for context: Context, in pack: URL, reverify: Bool,
                        isCurrent: @Sendable () -> Bool = { true }) throws -> MLModel? {
        guard !context.maskedFiles.isEmpty else { return nil }
        if let maskedModel { return maskedModel }
        // A previously released model reopens files. Reuse only the in-memory
        // data and verify the reopened files against the retained manifest hashes.
        if reverify {
            ProofreadTrace.record("model-load", "masked-verification-started")
            _ = try verify(context.maskedFiles, in: pack, isCurrent: isCurrent)
            ProofreadTrace.record("model-load", "masked-verification-finished files=\(context.maskedFiles.count)")
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        ProofreadTrace.record("model-load", "masked-started")
        let model = try loadModel(pack.appendingPathComponent("ContextMLM.mlmodelc"))
        maskedModel = model
        ProofreadTrace.record("model-load", "masked-finished")
        return model
    }

    func warm() async throws { _ = try await candidates("预热。") }

    func prepareLocal() async throws {
        guard pressure != .critical else { throw ProofreadFailure.memoryPressure }
        let previouslyLoaded = loaded?.filesAreCurrent() == true
        let pack = try await resolve(localOnly: true)
        if pressure == .normal, let context = pack.context {
            _ = try masked(for: context, in: pack.directory, reverify: previouslyLoaded)
        }
    }

    func unload(reason: String) {
        ProofreadTrace.record("model-cache", "unload reason=\(reason) pack=\(loaded != nil) masked=\(maskedModel != nil)")
        loaded = nil; maskedModel = nil
    }

    func setPressure(_ next: Pressure, sequence: Int) {
        guard sequence > pressureSequence else {
            ProofreadTrace.record("model-pressure", "stale sequence=\(sequence)")
            return
        }
        pressureSequence = sequence
        ProofreadTrace.record("model-pressure", "applied sequence=\(sequence) from=\(pressure) to=\(next) pack=\(loaded != nil) masked=\(maskedModel != nil)")
        guard next != pressure else { return }
        pressure = next
        if next == .critical { unload(reason: "critical-pressure") }
        else if next == .warning, loaded?.context?.directRanker != nil, maskedModel != nil {
            maskedModel = nil
            ProofreadTrace.record("model-cache", "masked-evicted reason=warning-pressure pack-retained=true")
        }
    }

    func candidates(_ sentence: String, usage: Usage = .explicit,
                    isCurrent: @Sendable () -> Bool = { true }) async throws -> [ProofreadEdit] {
        try checkInput(sentence)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let previouslyLoaded = loaded?.filesAreCurrent() == true
        ProofreadTrace.record("model-request", "started cached=\(previouslyLoaded) mode=\(pressure) length=\(sentence.utf16.count)")
        let pack = try await resolve(isCurrent: isCurrent)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let result = try predict(sentence, usage: usage, pack: pack, previouslyLoaded: previouslyLoaded, isCurrent: isCurrent)
        guard loaded?.revision == pack.revision, pack.filesAreCurrent() else {
            if loaded?.revision == pack.revision { unload(reason: "installed-pack-changed") }
            throw ProofreadFailure.mismatch
        }
        guard isCurrent() else { throw CancellationError() }
        return result
    }

    func currentChromeRevision() -> ChromePackRevision? {
        guard pressure != .critical, let loaded else { return nil }
        guard loaded.filesAreCurrent() else { unload(reason: "installed-pack-changed"); return nil }
        return ChromePackRevision(pack: loaded.revision, pressure: pressure)
    }

    func cachedChromeRevision() -> UUID? {
        guard let revision = currentChromeRevision(), revision.pressure == .normal else { return nil }
        return revision.pack
    }

    /// Reuse an already verified local pack, or deterministically re-verify and
    /// reload from the installed local directory after cold start, inode/path
    /// replacement, or recovery from corruption. Never triggers network downloads.
    func residentChromeCandidates(_ sentence: String, usage: Usage, directory: URL, digest: String,
                                  cached: UUID?, isCurrent: @Sendable () -> Bool) async throws -> (revision: UUID, edits: [ProofreadEdit]?)? {
        guard pressure != .critical else { throw ProofreadFailure.memoryPressure }
        try checkInput(sentence)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let normalized = directory.standardizedFileURL

        if let current = loaded {
            if current.directory != normalized || current.digest != digest {
                unload(reason: "installed-pack-path-changed")
            } else if !current.filesAreCurrent() {
                unload(reason: "installed-pack-changed")
            }
        }

        let previouslyLoaded = loaded != nil
        let pack: Pack
        if let current = loaded {
            pack = current
        } else {
            do {
                pack = try load(normalized, digest: digest, isCurrent: isCurrent)
                if usesDelivery {
                    Task { @MainActor in ProofreadModelDelivery.shared.probe() }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                ProofreadTrace.record("chrome-resident-model", "reload-failed")
                if usesDelivery {
                    await ProofreadModelDelivery.shared.invalidate(normalized)
                }
                throw ProofreadFailure.mismatch
            }
        }

        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }

        if pressure == .normal, let context = pack.context, !context.maskedFiles.isEmpty, maskedModel == nil {
            do {
                _ = try masked(for: context, in: pack.directory, reverify: previouslyLoaded, isCurrent: isCurrent)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unload(reason: "installed-pack-changed")
                ProofreadTrace.record("chrome-resident-model", "masked-reload-failed")
                if usesDelivery {
                    await ProofreadModelDelivery.shared.invalidate(normalized)
                }
                throw ProofreadFailure.mismatch
            }
            guard loaded?.revision == pack.revision, pack.filesAreCurrent() else {
                if loaded?.revision == pack.revision { unload(reason: "installed-pack-changed") }
                throw ProofreadFailure.mismatch
            }
            guard isCurrent() else { throw CancellationError() }
        }

        if let cached, cached == pack.revision {
            guard pack.filesAreCurrent() else {
                unload(reason: "installed-pack-changed")
                throw ProofreadFailure.mismatch
            }
            guard isCurrent() else { throw CancellationError() }
            return (pack.revision, nil)
        }

        ProofreadTrace.record("model-request", "started cached=\(previouslyLoaded) mode=\(pressure) length=\(sentence.utf16.count) chrome-resident=true")
        let result = try predict(sentence, usage: usage, pack: pack, previouslyLoaded: previouslyLoaded, isCurrent: isCurrent)
        guard loaded?.revision == pack.revision, pack.filesAreCurrent() else {
            if loaded?.revision == pack.revision { unload(reason: "installed-pack-changed") }
            throw ProofreadFailure.mismatch
        }
        guard isCurrent() else { throw CancellationError() }
        return (pack.revision, result)
    }

    private func checkInput(_ sentence: String) throws {
        guard pressure != .critical else { throw ProofreadFailure.memoryPressure }
        guard (1...160).contains(sentence.count), sentence.utf16.count <= 640 else { throw ProofreadFailure.tooLong }
    }

    private func predict(_ sentence: String, usage: Usage, pack: Pack, previouslyLoaded: Bool,
                         isCurrent: @Sendable () -> Bool = { true }) throws -> [ProofreadEdit] {
        let preliminary: [ProofreadEdit]
        if let context = pack.context {
            let direct = pressure == .warning ? context.directRanker : nil
            let ranker = direct ?? context.ranker
            let model = try direct == nil ? masked(for: context, in: pack.directory, reverify: previouslyLoaded, isCurrent: isCurrent) : nil
            ProofreadTrace.record("model-predict", "started ranker=\(direct != nil ? "direct" : "context") masked=\(model != nil)")
            let evidence = try context.data.evidence(model: pack.model, maskedModel: model, tokenizer: pack.tokenizer,
                                                     sentence: sentence, masked: ranker.masked, sparse: ranker.sparse == true)
            let unfinishedTail = usage == .live ? ProofreadRanking.unfinishedTail(in: sentence) : nil
            preliminary = context.data.edits(from: evidence, ranker: ranker, unfinishedTail: unfinishedTail)
        } else {
            ProofreadTrace.record("model-predict", "started ranker=legacy")
            preliminary = try legacyCandidates(sentence, model: pack.model, tokenizer: pack.tokenizer)
        }
        let result = try collocations(sentence, edits: preliminary)
        ProofreadTrace.record("model-predict", "finished count=\(result.count)")
        return result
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
        for (phrase, old, new) in [("审批留成", "留成", "流程"), ("迫不急待", "急", "及"),
                                  ("再接再励", "励", "厉")] where sentence.contains(phrase) {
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
