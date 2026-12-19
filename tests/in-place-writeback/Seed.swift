#if NC_APP_TEST
extension LiveProofreadController {
    func seedInPlaceOracle(_ bound: ProofreadHost, text: String, caret: NSRange) {
        enabled = true
        modelAvailability = .ready
        hoveredAt = nil
        host = bound
        trackedApp = bound.app
        trackedTrust = true
        let sample = ProofreadTextSample(cursor: caret.location, length: text.utf16.count, offset: 0, text: text,
                                         selectionLength: caret.length)
        lastSample = sample
        changes.reset(to: sample)
        let snapshot = ProofreadSnapshot(host: bound, sentence: ProofreadSentence(text: text, offset: 0, context: ""), sample: sample)
        let edit = ProofreadEdit(old: "留成", new: "办理流程", range: (text as NSString).range(of: "留成"),
                                 confidence: 1, source: "fixture")
        suggestions = [Suggestion(edit: edit, snapshot: snapshot)]
        refreshLayout()
        updateHover()
    }

    func handleOracleMouse(_ event: NSEvent) { input(event) }

    func handleOracleAX(_ element: AXUIElement, _ notification: String) { changed(element, notification) }

    func endInPlaceOracle() { detach(); idle?.cancel() }

    var oracleApplying: Bool { confirmation.applying != nil }
}
#endif
