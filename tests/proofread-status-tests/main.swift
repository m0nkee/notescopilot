import CoreGraphics
import Foundation

var passed = 0
var failed = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() {
        passed += 1
        print("PASS \(name)")
    } else {
        failed += 1
        print("FAIL \(name)")
    }
}

expect(ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: "com.google.Chrome", webArea: true) &&
       ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: "com.google.Chrome.forTesting", webArea: true) &&
       !ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: "com.google.Chrome", webArea: false) &&
       !ProofreadFieldPolicy.usesChromeFieldAdapter(bundleID: "com.apple.Safari", webArea: true),
       "only supported Chrome web areas have extension-owned live proofreading")
expect(ProofreadCheckPhase(pause: .chromeFieldAdapter) == .chromeFieldAdapter,
       "Chrome ownership reports the extension setup instead of a missing editor")
expect(ProofreadFieldPolicy.usesSafariFieldAdapter(bundleID: "com.apple.Safari", webArea: true, configured: true) &&
       !ProofreadFieldPolicy.usesSafariFieldAdapter(bundleID: "com.apple.Safari", webArea: true, configured: false) &&
       !ProofreadFieldPolicy.usesSafariFieldAdapter(bundleID: "com.apple.Safari", webArea: false, configured: true),
       "Safari fallback only participates in configured web views")
expect(ProofreadFieldPolicy.matchesSafariField(pageURL: "https://fixture.invalid/test", fieldID: "draft",
                                              axURL: "https://fixture.invalid/test", axID: "draft") &&
       !ProofreadFieldPolicy.matchesSafariField(pageURL: "https://fixture.invalid/test", fieldID: "draft",
                                               axURL: "https://fixture.invalid/other", axID: "draft") &&
       !ProofreadFieldPolicy.matchesSafariField(pageURL: "https://fixture.invalid/test", fieldID: "draft",
                                               axURL: "https://fixture.invalid/test", axID: nil),
       "exact Safari source requires both current URL and AX DOM identity")
expect(ProofreadCheckPhase(pause: .safariFieldAdapter)?.title ==
       L10n.text("The Safari extension handles proofreading for this field.") &&
       ProofreadCheckPhase(pause: .safariFieldHandoff)?.title ==
       L10n.text("Waiting for Safari proofreading to release the editor."),
       "Safari handoff and verified source have distinct user-facing titles")

let editor = ProofreadCheckBinding(process: 42)
let secondNote = ProofreadCheckBinding(process: 42)
let otherApp = ProofreadCheckBinding(process: 94)
let changed = NSRange(location: 5, length: 9)
let sentence = NSRange(location: 3, length: 13)
let time = Date(timeIntervalSince1970: 10)
var status = ProofreadCheckStatus()

status.newVersion(at: time)
expect(status.current == nil, "an unfocused editor cannot start a version")
status.bind(editor)
expect(status.current == nil, "editor focus alone does not create a successful check")
status.newVersion(at: time)
let firstVersion = status.current?.version
status.newVersion(at: time)
expect(status.previous?.version == firstVersion && status.previous?.phase == .merged,
       "edit coalescing identifies the replaced version")
status.setRange(changed)
let completed = status.begin(eligible: 3, at: 5)!
expect(status.current?.phase == .checking && status.current?.checkedRanges.isEmpty == true,
       "starting inference does not certify a sentence")
expect(status.record(sentence, suggestions: 0, for: completed), "zero suggestions are recorded for a completed sentence")
expect(!status.record(sentence, suggestions: 0, for: completed), "a duplicate completion cannot add coverage")
expect(status.finish(completed, with: .checked, at: 5.5), "the matching inference can finish")
expect(status.current?.elapsed == 0.5 && status.current?.createdAt == time, "the result records wall time and elapsed time")
expect(status.current?.phase == .checked && status.current?.title == L10n.text("No suggestions in the checked sentences"),
       "a real empty inference is shown as a checked result")
let report = ProofreadCheckReport(phase: .checked, record: status.current, previous: status.previous)
expect(report.details.contains(L10n.format("Eligible sentences checked · %d of %d", 1, 3)) &&
       report.details.contains(L10n.text("Only the listed sentence ranges were checked.")),
       "a partial result lists verified sentence coverage")
status.interrupt(.unverified)
expect(status.current == nil && status.previous?.phase == .checked, "lost freshness revokes success and retains the previous result")

status.newVersion(at: time)
status.setRange(changed)
expect(status.begin(eligible: 0, at: 8) == nil && status.current?.phase == .noEligibleSentence,
       "an empty analysis plan differs from a completed empty result")
status.newVersion(at: time)
status.setRange(changed)
let noModelReturn = status.begin(eligible: 1, at: 8)!
expect(status.finish(noModelReturn, with: .checked, at: 9) && status.current?.phase == .unverified,
       "a success terminal event without model evidence cannot certify the sentence")

status.newVersion(at: time)
status.setRange(changed)
let stale = status.begin(eligible: 1, at: 9)!
status.newVersion(at: time)
status.setRange(changed)
let latest = status.begin(eligible: 1, at: 9.1)!
expect(status.previous?.phase == .superseded, "in-flight check records replacement by the new version")
expect(!status.record(sentence, suggestions: 0, for: stale) && !status.finish(stale, with: .checked, at: 10),
       "an old response cannot create a result for later text")
expect(status.finish(latest, with: .timedOut, at: 10) && status.current?.phase == .timedOut,
       "timeout remains distinct from zero suggestions")
expect(!status.record(sentence, suggestions: 0, for: latest) && !status.finish(latest, with: .checked, at: 11),
       "a timed-out response cannot modify the completed attempt")

status.newVersion(at: time)
status.setRange(changed)
let retry = status.begin(eligible: 1, at: 11)!
expect(retry != latest && status.previous?.phase == .timedOut, "retry records a new attempt and preserves the timeout")
_ = status.record(sentence, suggestions: 2, for: retry)
status.dismissSuggestion()
_ = status.finish(retry, with: .checked, at: 12)
expect(status.current?.phase == .checked && status.current?.dismissed == 1, "partial dismissal leaves remaining suggestions")
status.dismissSuggestion()
expect(status.current?.phase == .ignored && status.current?.suggestions == 2, "explicit dismissal is not an empty result")
status.recordVerifiedWrite(changed)
expect(status.current?.phase == .unverified && status.current?.checkedRanges.isEmpty == true,
       "a verified write creates a version without inheriting inference results")

for reason: ProofreadCheckPhase in [.paused, .permissions, .secureInput, .composing, .unreadable, .memoryPressure] {
    status.newVersion(at: time)
    status.setRange(changed)
    let pending = status.begin(eligible: 1, at: 20)!
    status.interrupt(reason)
    expect(status.interruption == reason && status.current == nil && !status.finish(pending, with: .checked, at: 21),
           "interruption cancels a response after \(reason)")
}

status.newVersion(at: time)
status.setRange(changed)
let oldNote = status.begin(eligible: 1, at: 21)!
status.bind(secondNote)
expect(status.current == nil && status.previous == nil && !status.owns(oldNote), "switching Notes documents in one PID clears both records")
status.newVersion(at: time)
status.setRange(changed)
let oldApp = status.begin(eligible: 1, at: 22)!
status.bind(otherApp)
expect(!status.record(sentence, suggestions: 0, for: oldApp) && status.current == nil, "focus in a different process rejects the old evidence")
expect(ProofreadModelAvailability.preparing.checkPhase == .preparing &&
       ProofreadModelAvailability.downloading.checkPhase == .downloading &&
       ProofreadModelAvailability.unavailable.checkPhase == .modelUnavailable &&
       ProofreadModelAvailability.ready.checkPhase == nil, "the model adapter preserves distinct local lifecycle states")
let transfer = ProofreadModelPhase.downloading(35, 100)
expect(ProofreadModelAvailability(resourcePhase: transfer).checkPhase == .downloading && transfer.downloadProgress == 0.35,
       "the byte counts drive the editor download indicator")
expect(ProofreadModelAvailability(resourcePhase: .verifying).checkPhase == .verifyingModel &&
       ProofreadModelAvailability(resourcePhase: .available).checkPhase == .loadingModel,
       "verified files still require a successful engine warmup before checking")
let offlineFailure = ProofreadModelPhase.failed(.unavailable)
expect(ProofreadModelAvailability(resourcePhase: offlineFailure).checkPhase == .modelUnavailable &&
       ProofreadCheckReport(phase: .modelUnavailable, modelIssue: offlineFailure.message).details == offlineFailure.message &&
       ProofreadCheckReport(phase: .protectedField, modelIssue: offlineFailure.message).details.isEmpty,
       "an offline failure is disclosed in model status without overriding the protected-field gate")

var live = ProofreadCheckStatus()
live.bind(editor)
expect(live.begin(eligible: 1, at: 1) == nil && live.current == nil,
       "the first sample in a bound field does not imply inference")
live.observeInput(.paused(.compositionActive))
expect(live.interruption == .composing && live.begin(eligible: 1, at: 2) == nil,
       "published marked-text suspension cannot start inference")
live.observeInput(.paused(.compositionUnverifiable))
expect(live.interruption == .compositionUnknown && live.current == nil,
       "unverified IME state is distinguished from confirmed composition")
live.newVersion(at: time)
let settledVersion = live.current?.version
live.observeInput(.committed(utf16Length: changed.length), requestedRange: changed)
expect(live.current?.version == settledVersion && live.current?.changedRange == changed && live.interruption == nil,
       "the real commit event supplies the range to its settling version")
live.observeInput(.paused(.memoryPressure))
expect(live.current?.version == settledVersion && live.current?.phase == .settling,
       "memory pressure preserves a committed request that has not begun")
let firstResponse = live.begin(eligible: 2, at: 3)!
live.observeInput(.paused(.geometryUnavailable))
expect(live.owns(firstResponse), "viewport loss does not start or retire a check")
expect(live.record(sentence, suggestions: 0, for: firstResponse) && live.finish(firstResponse, with: .checked, at: 4),
       "one completed check with zero suggestions is a valid published result")
live.observeInput(.committed(utf16Length: changed.length), requestedRange: changed)
let secondResponse = live.begin(eligible: 1, at: 5)!
expect(secondResponse.version != firstResponse.version && !live.record(sentence, suggestions: 2, for: firstResponse),
       "a different same-length commit owns a different response")
live.bind(secondNote)
expect(!live.finish(secondResponse, with: .checked, at: 6) && live.current == nil && live.previous == nil,
       "new field or document binding with identical text clears prior results inside one app")
live.observeInput(.paused(.privateField))
expect(live.interruption == .protectedField && live.current == nil,
       "excluded field metadata does not imply secure keyboard entry or a check")
let progress = ProofreadCheckReport(phase: .downloading, downloadProgress: 0.35)
expect(progress.details.contains("35%") && ProofreadCheckReport(phase: .downloading).details.isEmpty,
       "model progress is shown only when the installer supplies a real fraction")

let screen = CGRect(x: -1440, y: -180, width: 1440, height: 900)
let window = CGRect(x: -1360, y: -120, width: 1000, height: 760)
let viewport = CGRect(x: -1340, y: -40, width: 940, height: 630)
let icon = CGSize(width: 27, height: 27)
let badge = ProofreadStatusPlacement.frame(size: icon, editor: viewport, window: window, screen: screen)!
expect(screen.contains(badge) && !viewport.insetBy(dx: -15, dy: -15).intersects(badge),
       "edge entry stays outside the editor and scrollbar margin on a secondary display")
expect(!window.intersects(badge), "edge entry prefers a position outside the host window")
let details = ProofreadStatusPlacement.frame(size: CGSize(width: 270, height: 130),
    editor: viewport, window: window, screen: screen, avoiding: badge)!
expect(!details.intersects(viewport.insetBy(dx: -15, dy: -15)) && !details.intersects(badge),
       "details fit in the available gutter without covering the editor or the badge")
expect(ProofreadStatusPlacement.frame(size: icon, editor: screen, window: screen, screen: screen) == nil,
       "a fullscreen editor with no gutter uses the menu instead of covering text")
expect(ProofreadStatusPlacement.frame(size: icon, editor: viewport.offsetBy(dx: 1440, dy: 0),
                                    window: window.offsetBy(dx: 1440, dy: 0), screen: screen) == nil,
       "badge placement never uses a display the editor does not intersect")

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
