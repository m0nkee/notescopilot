import Foundation

func check(_ ok: Bool, _ label: String) {
    guard ok else { print("FAIL", label); exit(1) }
    print("PASS", label)
}

func rankingTests() {
    let sentence = "👩🏽‍💻今晚在来"
    let range = (sentence as NSString).range(of: "在")
    let tail = ProofreadRanking.unfinishedTail(in: sentence)
    check(tail == (sentence as NSString).range(of: "晚在来"), "unfinished Han tail preserves UTF-16 offsets")
    check(ProofreadRanking.unfinishedTail(in: sentence + "。") == nil, "sentence punctuation ends the live tail")
    check(ProofreadRanking.unfinishedTail(in: sentence + " git") == nil, "Latin continuation avoids a Han tail")

    func hypothesis(direct: Double, masked: Double, homophone: Bool = true) -> ProofreadHypothesis {
        var features = Array(repeating: 0.0, count: ProofreadContext.featureCount)
        features[0] = direct
        features[1] = -1
        features[2] = masked
        features[3] = -1
        features[6] = homophone ? 1 : 0
        return .init(offset: range, old: "在", new: "再", directRank: 1, maskedRank: 1,
                     lexicalCandidate: false, features: features, anchored: true)
    }
    let ambiguous = hypothesis(direct: -1, masked: -1)
    let supported = hypothesis(direct: 0, masked: 0)
    let differentSound = hypothesis(direct: -1, masked: -1, homophone: false)
    check(ProofreadRanking.contextualLogOdds(2, features: supported.features) >
          ProofreadRanking.contextualLogOdds(2, features: ambiguous.features), "neural preference for a replacement breaks ranking ties")
    check(ProofreadRanking.liveLogOdds(2.2, for: ambiguous, unfinishedTail: tail) < 1.9,
          "a near-threshold homophone needs more evidence at the unfinished edge")
    check(ProofreadRanking.liveLogOdds(2.2, for: differentSound, unfinishedTail: tail) == 2.2,
          "live guard does not suppress a different-sound ending")
    check(ProofreadRanking.liveLogOdds(2.2, for: ambiguous, unfinishedTail: nil) == 2.2,
          "complete-sentence checks keep the contextual score")

    let identifiers = "调用 `SwiftUI检查` 和 @陈曦，打开 https://example.com/配置。请检查 OAuth 说明。"
    let text = identifiers as NSString
    let ranges = ProofreadProtection.ranges(in: identifiers, words: [])
    for token in ["`SwiftUI检查`", "@陈曦", "https://example.com/配置"] {
        check(ranges.contains(text.range(of: token)), "protect literal token \(token)")
    }
    let prose = text.range(of: "检查", options: .backwards)
    check(!ranges.contains { NSIntersectionRange($0, prose).length > 0 }, "mixed script still allows edits to neighboring prose")
}

@MainActor
func feedbackTests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let text = "👩🏽‍💻审批留成请复核", scope = "com.apple.TextEdit"
    let edit = ProofreadEdit.locate(old: "留成", new: "流程", sentence: text, confidence: 0.92, source: "MacBERT")!
    var store: ProofreadFeedbackStore? = try ProofreadFeedbackStore(directory: root)
    let id = UUID()
    check(try store!.suggestions([edit], text: text, scope: scope).count == 1, "initial review candidate")
    try store!.vote(.accepted, id: id, scope: scope, text: text, edit: edit)
    try store!.vote(.accepted, id: id, scope: scope, text: text, edit: edit)
    try store!.vote(.undone, id: id, scope: scope, text: text, edit: edit)
    check(try store!.suggestions([edit], text: text, scope: scope).isEmpty, "verified undo reverses duplicate accept and suppresses this collocation")
    check(try store!.suggestions([edit], text: text, scope: "elsewhere").count == 1, "feedback isolation by app")
    let bytes = try Data(contentsOf: root.appendingPathComponent("feedback.sqlite"))
    check(bytes.range(of: Data("审批留成".utf8)) == nil, "ordinary votes persist no source phrase")
    try store!.saveTerm(scope: scope, phrase: "审批留成请", edit: edit)
    let auto = try store!.suggestions([], text: text, scope: scope)
    check(auto.count == 1 && auto[0].1, "explicit scoped rule creates a candidate without a repeated model suggestion")
    check(try store!.suggestions([], text: text, scope: "elsewhere").isEmpty, "automatic rule is scoped")
    try store!.saveTerm(scope: "*", phrase: "审批留成")
    store = nil
    let reopened = try ProofreadFeedbackStore(directory: root)
    check(try reopened.terms().count == 2, "word list persists across close and reopen")
    check(try reopened.suggestions([edit], text: text, scope: scope).isEmpty, "retained collocation overrides auto and model")
    try reopened.removeTerm(reopened.terms().first { $0.kind == "protect" }!.id)
    check(try reopened.suggestions([], text: text, scope: scope).first?.1 == true, "removing a protection is effective")
    let freeze = [ProofreadReplayCase(wrong: false, choices: [.init(confidence: 0.905, correct: false)]),
                  ProofreadReplayCase(wrong: true, choices: [.init(confidence: 0.98, correct: true)])]
    check(try !reopened.updatePolicy(scope: scope, frozen: freeze), "policy waits for 30 distinct events")
    for i in 0..<29 {
        try reopened.vote(.falseAlarm, id: UUID(), scope: scope, text: "独立的明确反馈\(i)", edit: ProofreadEdit(old: "错", new: "措", range: NSRange(location: 0, length: 1), confidence: 0.90, source: "MacBERT"))
    }
    try reopened.saveExample(scope: scope, original: "今天新情好", target: "今天心情好", choices: [
        ProofreadEdit.locate(old: "新", new: "心", sentence: "今天新情好", confidence: 0.92, source: "MacBERT")!])
    check(try !reopened.updatePolicy(scope: scope, frozen: freeze), "independent personal example vetoes recall loss")
    try reopened.removeExample(reopened.recordedExamples()[0].0)
    try reopened.saveExample(scope: scope, original: "具体留成比例见附件。", target: "具体留成比例见附件。", choices: [])
    for i in 0..<30 {
        try reopened.vote(.falseAlarm, id: UUID(), scope: scope, text: "第二批意见\(i)", edit: edit)
    }
    check(try reopened.updatePolicy(scope: scope, frozen: freeze), "atomic threshold update after false alarms fall without recall loss")
    check(try reopened.threshold(scope: scope) > 0.905, "new threshold used by runtime")
    let differentModel = try ProofreadFeedbackStore(directory: root, model: LocalProofreader.baseRevision)
    check(try differentModel.threshold(scope: scope) == ProofreadFeedbackStore.initialThreshold, "updated scorer isolates learned thresholds by bundled revision")
    check(try differentModel.terms(scope: scope).count == 1, "explicit scoped rules persist when switching model revisions")
    try reopened.rollback(scope: scope)
    check(try reopened.threshold(scope: scope) == ProofreadFeedbackStore.initialThreshold, "restore preceding policy")
    try reopened.clear()
    check(try reopened.terms().isEmpty && reopened.recordedExamples().isEmpty, "clear learned material")
}

func residentRecoveryTests(sourcePack: URL) async throws {
    let fm = FileManager.default
    let workspace = fm.temporaryDirectory.appendingPathComponent("nc-resident-recovery-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workspace) }

    let packDir = workspace.appendingPathComponent("pack-a", isDirectory: true)
    try fm.copyItem(at: sourcePack, to: packDir)
    let digest = try ProofreadDigest.sha256(packDir.appendingPathComponent("manifest.json"))
    let sentence = "审批留成需要重新确认。"

    // 1. Cold start via residentChromeCandidates (never pre-warmed, local-only reload)
    let engine = LocalProofreader(pack: packDir, digest: digest)
    let cold = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: nil, isCurrent: { true })
    guard let cold, let coldEdits = cold.edits, coldEdits.contains(where: { $0.old == "留成" && $0.new == "流程" }) else {
        check(false, "resident cold start loads and predicts")
        return
    }
    check(true, "resident cold start loads and predicts")

    // 2. Warm reuse (same revision memo hit + fresh sentence without reload)
    let memoHit = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: cold.revision, isCurrent: { true })
    check(memoHit?.revision == cold.revision && memoHit?.edits == nil, "resident warm memo hit returns unchanged with same revision")
    let warmOther = try await engine.residentChromeCandidates("今天新情很好。", usage: .live, directory: packDir, digest: digest, cached: nil, isCurrent: { true })
    check(warmOther?.revision == cold.revision && warmOther?.edits?.contains(where: { $0.old == "新" && $0.new == "心" }) == true,
          "resident warm reuse serves another sentence on same revision")

    // 3. Manifest inode replacement (identical bytes, new inode) -> unloads, reloads, mints new revision, rejects stale memo
    let manifestURL = packDir.appendingPathComponent("manifest.json")
    let originalManifest = try Data(contentsOf: manifestURL)
    let manifestReplacement = packDir.appendingPathComponent("manifest.json.new")
    try originalManifest.write(to: manifestReplacement)
    guard rename(manifestReplacement.path, manifestURL.path) == 0 else { throw ProofreadModelFile.posix() }
    let afterManifestSwap = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: cold.revision, isCurrent: { true })
    check(afterManifestSwap != nil && afterManifestSwap?.revision != cold.revision &&
          afterManifestSwap?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
          "resident recovers after manifest inode replacement and rejects stale memo")
    let manifestSwapMemo = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterManifestSwap?.revision, isCurrent: { true })
    check(manifestSwapMemo?.revision == afterManifestSwap?.revision && manifestSwapMemo?.edits == nil,
          "resident reuses new revision after manifest inode replacement")

    // 4. Model file inode replacement (ranker.json replaced with identical bytes on new inode)
    let rankerURL = packDir.appendingPathComponent("ranker.json")
    if fm.fileExists(atPath: rankerURL.path) {
        let originalRanker = try Data(contentsOf: rankerURL)
        let rankerReplacement = packDir.appendingPathComponent("ranker.json.new")
        try originalRanker.write(to: rankerReplacement)
        guard rename(rankerReplacement.path, rankerURL.path) == 0 else { throw ProofreadModelFile.posix() }
        let afterRankerSwap = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterManifestSwap?.revision, isCurrent: { true })
        check(afterRankerSwap != nil && afterRankerSwap?.revision != afterManifestSwap?.revision &&
              afterRankerSwap?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
              "resident recovers after model file inode replacement")
    }

    // 5. Directory swap (renamex_np RENAME_SWAP) and path change
    let packB = workspace.appendingPathComponent("pack-b", isDirectory: true)
    try fm.copyItem(at: sourcePack, to: packB)
    let beforeDirSwap = await engine.currentChromeRevision()
    guard renamex_np(packB.path, packDir.path, UInt32(RENAME_SWAP)) == 0 else { throw ProofreadModelFile.posix() }
    let afterDirSwap = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: beforeDirSwap?.pack, isCurrent: { true })
    check(afterDirSwap != nil && afterDirSwap?.revision != beforeDirSwap?.pack &&
          afterDirSwap?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
          "resident detects directory inode swap and recovers")
    let afterPathChange = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packB, digest: digest, cached: afterDirSwap?.revision, isCurrent: { true })
    check(afterPathChange != nil && afterPathChange?.revision != afterDirSwap?.revision &&
          afterPathChange?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
          "resident detects model path change and recovers")

    // 6. Corruption (truncated manifest + content-hash change + corrupted model file) -> rejects cleanly, then restores deterministically
    let corruptTmp = packDir.appendingPathComponent("manifest.json.corrupt")
    try Data("{\n".utf8).write(to: corruptTmp)
    guard rename(corruptTmp.path, manifestURL.path) == 0 else { throw ProofreadModelFile.posix() }
    do {
        _ = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterDirSwap?.revision, isCurrent: { true })
        check(false, "resident rejects corrupted manifest")
    } catch ProofreadFailure.mismatch {
        check(true, "resident rejects corrupted manifest without stale cache")
    }
    let restoreTmp = packDir.appendingPathComponent("manifest.json.restore")
    try originalManifest.write(to: restoreTmp)
    guard rename(restoreTmp.path, manifestURL.path) == 0 else { throw ProofreadModelFile.posix() }
    let afterRestore = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterDirSwap?.revision, isCurrent: { true })
    check(afterRestore != nil && afterRestore?.revision != afterDirSwap?.revision &&
          afterRestore?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
          "resident deterministically reloads after atomic manifest restore")

    // 7. Revocation (isCurrent == false) cancels cleanly without corrupting resident state
    do {
        _ = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: nil, isCurrent: { false })
        check(false, "resident cancels revoked request")
    } catch is CancellationError {
        check(true, "resident cancels revoked request")
    }
    let afterRevoke = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterRestore?.revision, isCurrent: { true })
    check(afterRevoke?.revision == afterRestore?.revision && afterRevoke?.edits == nil, "resident remains usable after revoked request")

    // 8. Pressure transitions: warning preserves direct-mode edits + distinct revision; critical evicts & rejects; normal recovers automatically
    await engine.setPressure(.warning, sequence: 1)
    let warnRev = await engine.currentChromeRevision()
    check(warnRev?.pressure == .warning && warnRev?.pack == afterRestore?.revision, "warning pressure retains pack with distinct pressure revision")
    let warnResult = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: nil, isCurrent: { true })
    check(warnResult?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true, "warning pressure still produces direct-ranker edits")

    await engine.setPressure(.critical, sequence: 2)
    check(await engine.currentChromeRevision() == nil, "critical pressure evicts pack")
    do {
        _ = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: nil, isCurrent: { true })
        check(false, "critical pressure rejects resident inference")
    } catch ProofreadFailure.memoryPressure {
        check(true, "critical pressure rejects resident inference")
    }
    await engine.setPressure(.normal, sequence: 3)
    let afterPressure = try await engine.residentChromeCandidates(sentence, usage: .live, directory: packDir, digest: digest, cached: afterRestore?.revision, isCurrent: { true })
    check(afterPressure != nil && afterPressure?.revision != afterRestore?.revision &&
          afterPressure?.edits?.contains(where: { $0.old == "留成" && $0.new == "流程" }) == true,
          "resident automatically reloads and recovers after returning from critical pressure")

    // 9. Local candidates() resolve() path also detects manifest replacement and corruption/restore
    let localEngine = LocalProofreader(pack: packDir, digest: digest)
    let localInitial = try await localEngine.candidates(sentence, usage: .live)
    let localRev1 = await localEngine.currentChromeRevision()
    check(localInitial.contains(where: { $0.old == "留成" && $0.new == "流程" }) && localRev1 != nil, "local engine cold start succeeds")
    try Data("{}".utf8).write(to: corruptTmp)
    guard rename(corruptTmp.path, manifestURL.path) == 0 else { throw ProofreadModelFile.posix() }
    do {
        _ = try await localEngine.candidates(sentence, usage: .live)
        check(false, "local engine rejects corrupted manifest after load")
    } catch {
        check(true, "local engine rejects corrupted manifest after load")
    }
    try originalManifest.write(to: restoreTmp)
    guard rename(restoreTmp.path, manifestURL.path) == 0 else { throw ProofreadModelFile.posix() }
    let localRestored = try await localEngine.candidates(sentence, usage: .live)
    let localRev2 = await localEngine.currentChromeRevision()
    check(localRestored.contains(where: { $0.old == "留成" && $0.new == "流程" }) && localRev2?.pack != localRev1?.pack,
          "local engine reloads deterministically after manifest restore")
}

Task { @MainActor in
    do {
        if let path = ProcessInfo.processInfo.environment["NC_PROOFREAD_RESTART_STORE"] {
            let store = try ProofreadFeedbackStore(directory: URL(fileURLWithPath: path))
            if CommandLine.arguments.contains("--seed") { try store.saveTerm(scope: "*", phrase: "重启保护词") }
            check(try store.terms().contains { $0.phrase == "重启保护词" }, "persistent term in process " + String(ProcessInfo.processInfo.processIdentifier))
            exit(0)
        }
        try feedbackTests()
        rankingTests()
        let repeated = "👩🏽‍💻先在这里等，之后在去。" as NSString
        let second = repeated.range(of: "在", options: .backwards)
        check(ProofreadContext.uniquelyAnchored(second, in: repeated), "positioned prediction has unique UTF-16 context after emoji")
        let ambiguous = "甲乙在丙丁。甲乙在丙丁。" as NSString
        check(!ProofreadContext.uniquelyAnchored(ambiguous.range(of: "在"), in: ambiguous), "indistinguishable repeated context is rejected")
        check(ProofreadEdit.locate(old: "在", new: "再", sentence: repeated as String, confidence: 1, source: "Qwen") == nil,
              "unpositioned review cannot use the neural token anchor")
        let invalid = ProofreadRanker(schema: 1, masked: false, bias: 0, offset: 0,
                                      trees: [[.init(feature: 90, threshold: 0, left: 0, right: 0, value: 0)]])
        do { try invalid.validate(); check(false, "invalid ranker") } catch { check(true, "rejects malformed ranker") }
        if let path = ProcessInfo.processInfo.environment["NC_PROOFREAD_PACK"] {
            let pack = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: pack.appendingPathComponent("context.json").path) {
                let tokens = try ProofreadTokenizer(String(contentsOf: pack.appendingPathComponent("vocab.txt"), encoding: .utf8))
                let context = try JSONDecoder().decode(ProofreadContext.Confusions.self, from: Data(contentsOf: pack.appendingPathComponent("context.json")))
                let old = tokens.ids["在"]!, new = tokens.ids["再"]!
                check(tokens.vocabulary[343] == "\u{2028}" && tokens.vocabulary[13502] == "##\u{2028}" && old == 1762 && new == 1086,
                      "literal Unicode line separators retain WordPiece IDs")
                check(context.alternatives[old].contains { $0[0] == new } && context.pinyin[old] == context.pinyin[new],
                      "phonetic lookup maps the deployed 在 token to 再")
            }
            let engine = try LocalProofreader(pack: pack, digest: ProofreadDigest.sha256(pack.appendingPathComponent("manifest.json")))
            let edits = try await engine.candidates("👩🏽‍💻今天新情很好。")
            check(edits.contains { $0.old == "新" && $0.new == "心" && $0.source == "MacBERT" }, "real local model corrects non-rule case after emoji")
            let protected = "财务已确认留成比例。"
            let corrected = "审批留成需要重新确认。"
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try ProofreadFeedbackStore(directory: folder)
            var live = ProofreadCheckStatus()
            let editor = ProofreadCheckBinding(process: 42)
            live.bind(editor)
            let goodRange = NSRange(location: 0, length: protected.utf16.count)
            live.observeInput(.committed(utf16Length: goodRange.length), requestedRange: goodRange)
            let receipt = live.begin(eligible: 1, at: 1)!
            let good = try await engine.candidates(protected)
            let goodSuggestions = try store.suggestions(good, text: protected, scope: "com.apple.TextEdit")
            let bad = try await engine.candidates(corrected)
            check(goodSuggestions.isEmpty, "default preserves the revenue share")
            check(live.record(goodRange, suggestions: goodSuggestions.count, for: receipt) &&
                  live.finish(receipt, with: .checked, at: 2) && live.current?.phase == .checked &&
                  live.current?.checkedRanges == [goodRange] && live.current?.suggestions == 0,
                  "real local model plus committed event reports one checked sentence with zero suggestions")
            check(try store.suggestions(bad, text: corrected, scope: "com.apple.TextEdit").first?.0.new == "流程", "default first corrects the approval workflow")
            let correctedRange = NSRange(location: 0, length: corrected.utf16.count)
            live.observeInput(.committed(utf16Length: correctedRange.length), requestedRange: correctedRange)
            let stale = live.begin(eligible: 1, at: 3)!
            live.bind(ProofreadCheckBinding(process: editor.process))
            let returned = try await engine.candidates(corrected)
            check(!returned.isEmpty && !live.record(correctedRange, suggestions: returned.count, for: stale) &&
                  live.current == nil, "real local result arriving after a same-process field switch is discarded")
            if FileManager.default.fileExists(atPath: pack.appendingPathComponent("context.json").path) {
                let request = "请核对审批留成。"
                let ranked = try await engine.candidates(request)
                check(try store.suggestions(ranked, text: request, scope: "com.apple.TextEdit").first?.0.new == "流程",
                      "contextual scorer recognizes a short approval request")
                let assembling = "我们在发货，请稍等。"
                let ongoing = try await engine.candidates(assembling)
                check(try !store.suggestions(ongoing, text: assembling, scope: "com.apple.TextEdit").contains {
                    $0.0.old == "在" && $0.0.new == "再"
                }, "ongoing action keeps 在 in its context")
                let library = "先去图书官"
                let inProgress = try await engine.candidates(library, usage: .live)
                check(try store.suggestions(inProgress, text: library, scope: "com.apple.TextEdit").first?.0.new == "馆",
                      "live check can correct a confident homophone before punctuation")
            }
            let oldJob = Task { try await engine.candidates(String(repeating: "请确认留成比例。", count: 17)) }
            oldJob.cancel()
            do { _ = try await oldJob.value; check(false, "cancelled model work") }
            catch is CancellationError { check(true, "obsolete inference exits through cancellation") }
            let wrong = LocalProofreader(pack: pack, digest: "incorrect")
            do { try await wrong.warm(); check(false, "digest mismatch") } catch { check(true, "refuses changed manifest") }
            try await residentRecoveryTests(sourcePack: pack)
        }
        exit(0)
    } catch { print("FAIL", error); exit(1) }
}
RunLoop.main.run()
