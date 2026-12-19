@MainActor
extension LiveProofreadController {
    func enableNotesFixture() {
        enabled = true
        trackedApp = .current
        trackedTrust = true
        modelAvailability = .ready
    }

    func pollNotesFixture() { reconcile(trigger: "notes-fixture") }
    func hoverNotesFixture() { updateHover() }
    var notesFixtureSuggestions: [ProofreadEdit] { suggestions.map(\.edit) }
    func openNotesFixtureDetails() { toggleCheckDetails() }
}
