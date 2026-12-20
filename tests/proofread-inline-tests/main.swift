import CoreGraphics
import Foundation

private var failures = 0
private var checks = 0
private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if !condition() { failures += 1; print("FAIL: \(name)") }
}

func sample(_ text: String, cursor: Int? = nil) -> ProofreadTextSample {
    ProofreadTextSample(cursor: cursor ?? text.utf16.count, length: text.utf16.count, offset: 0, text: text)
}

let initial = sample("已有内容。")
let first = sample("已有内容。我以经完成了。")
var changes = ProofreadTextChanges()
check(changes.observe(initial) == .unchanged, "initial focus establishes a baseline without checking existing text")
check(changes.observe(first) == .settle, "missed notifications reconcile a new text sample without any key event")
check(changes.observe(first) == .committed(NSRange(location: 5, length: 7)), "a stable direct insertion is checked once")
changes.reportValueChange()
check(changes.observe(first) == .unchanged, "a delayed duplicate value signal never schedules another check")
check(changes.observe(sample(first.text, cursor: 2)) == .unchanged, "cursor-only changes never trigger inference")

changes.reset(to: initial)
check(changes.observe(first, at: 0, stableFor: 0.09) == .settle &&
      changes.observe(sample(first.text, cursor: 2), at: 0.10, stableFor: 0.09) ==
        .committed(NSRange(location: 5, length: 7)),
      "selection movement within one capture does not create a second text version or restart settlement")
let firstWindow = ProofreadTextSample(cursor: 2100, length: 3000, offset: 2080, text: "相同片段")
let otherWindow = ProofreadTextSample(cursor: 2400, length: 3000, offset: 2380, text: "相同片段")
check(!firstWindow.sameText(as: otherWindow),
      "matching bytes in a different long-document window do not prove the same text version")

changes.reset(to: initial)
changes.reportValueChange()
check(changes.observe(first) == .settle, "the first reported change starts settlement")
for index in 1...5 {
    changes.reportValueChange()
    check(changes.observe(first) == (index == 1 ? .committed(NSRange(location: 5, length: 7)) : .unchanged),
          "an identical AX announcement cannot restart settlement or recheck a committed value")
}
changes.reset(to: initial)
changes.reportValueChange()
check(changes.observe(first) == .settle, "an intermediate value can settle provisionally")
let longer = sample(first.text + "继续校对")
changes.reportValueChange()
check(changes.observe(longer) == .settle, "a genuinely changed sample starts settlement again")
changes.reportValueChange()
check(changes.observe(longer) == .committed(NSRange(location: 5, length: 11)), "the changed value still commits under repeated announcements")

var reconciliation = ProofreadReconciliation()
check(reconciliation.schedule(at: 0, after: 150), "the first notification schedules reconciliation")
for time in [20.0, 40, 60, 80, 100, 120, 140] {
    check(!reconciliation.schedule(at: time, after: 150), "repeated notifications keep the first deadline")
}
check(!reconciliation.isDue(at: 149) && reconciliation.isDue(at: 150), "the first deadline holds despite continuous notices")
check(reconciliation.schedule(at: 150, after: 90) && !reconciliation.schedule(at: 160, after: 150),
      "settlement keeps its own deadline under subsequent notices")
check(reconciliation.isDue(at: 240) && reconciliation.isDue(at: 280), "settlement and the no-event watchdog both run")

check(ProofreadFieldPolicy.canObserve(textRole: true, editable: nil, enabled: true, settableValue: true),
      "an ordinary text field is observable through AXValue capability")
check(ProofreadFieldPolicy.canObserve(textRole: false, editable: true, enabled: nil, settableValue: false),
      "an explicitly editable custom role can provide a read-only proofreading route")
check(!ProofreadFieldPolicy.canObserve(textRole: true, editable: false, enabled: true, settableValue: true) &&
      !ProofreadFieldPolicy.canObserve(textRole: true, editable: nil, enabled: false, settableValue: true) &&
      !ProofreadFieldPolicy.canObserve(textRole: true, editable: nil, enabled: true, settableValue: false),
      "disabled and readonly controls remain outside automatic capture")
for (subrole, identifier, secure, toolbar) in [
    ("AXSecureTextField", "", false, false), ("AXSearchField", "", false, false),
    ("", "one-time-code", false, false), ("", "creditCardField", false, false),
    ("", "address-bar", false, false), ("", "", true, false), ("", "", false, true)
] {
    check(ProofreadFieldPolicy.isPrivate(role: "AXTextField", subrole: subrole, identifier: identifier,
                                         protected: false, secureEntry: secure, toolbar: toolbar),
          "private or navigation metadata excludes the field before any text read")
}
check(!ProofreadFieldPolicy.isPrivate(role: "AXTextArea", subrole: nil, identifier: "fixture-draft",
                                      protected: false, secureEntry: false, toolbar: false),
      "ordinary private-policy metadata allows inspection")
check(ProofreadFieldPolicy.composition(isKeyboardLayout: false, markedLength: nil, markedUnavailable: true,
                                        candidateWindowIsAbsent: true) == .unknown,
      "a missing candidate or marked-range capability never proves IME commitment")
check(ProofreadFieldPolicy.composition(isKeyboardLayout: false, markedLength: 2, markedUnavailable: false,
                                        candidateWindowIsAbsent: nil) == .composing,
      "marked Han from an arbitrary input method is still provisional")
check(ProofreadFieldPolicy.composition(isKeyboardLayout: false, markedLength: 0, markedUnavailable: false,
                                        candidateWindowIsAbsent: true) == .committed,
      "an independently exposed empty marked range with candidate absence allows input")
check(ProofreadFieldPolicy.composition(isKeyboardLayout: false, markedLength: 0, markedUnavailable: false,
                                        candidateWindowIsAbsent: false) == .composing,
      "a visible candidate list blocks a falsely empty marked range")
check(ProofreadFieldPolicy.composition(isKeyboardLayout: false, markedLength: 0, markedUnavailable: false,
                                        candidateWindowIsAbsent: nil) == .unknown,
      "unavailable candidate evidence cannot authorize live capture or writeback with a zero marked range")
check(ProofreadTextSample.captureRange(length: 80, selection: nil) == NSRange(location: 0, length: 80) &&
      ProofreadTextSample.captureRange(length: 3_000, selection: nil) == nil,
      "no-caret capture is limited to fields with a known small length")
check(ProofreadTextSample.captureRange(length: 3_000, selection: NSRange(location: 2_000, length: 4)) ==
      NSRange(location: 1_360, length: 800) &&
      ProofreadTextSample.captureRange(length: 80, selection: NSRange(location: 78, length: 3)) == nil,
      "a large editor is sampled around the selection, and invalid selected ranges are rejected")

let beforeSilent = sample("前言。\n审批留成。\n现以经确认。", cursor: 0)
let afterSilent = sample("前言。\n审批流程。\n现已经确认。", cursor: 0)
changes.reset(to: beforeSilent)
check(changes.observe(afterSilent, at: 1, stableFor: 0.09) == .settle, "a same-length edit away from the caret settles without keys")
if case .committed(let range) = changes.observe(afterSilent, at: 1.1, stableFor: 0.09) {
    check(ProofreadSentence.changed(in: afterSilent, range: range).map(\.text) == ["审批流程。", "现已经确认。"],
          "text expansion or dictation can change multiple sentences without changing the caret")
} else {
    check(false, "the silently changed sample commits")
}
let previousSelection = ProofreadTextSample(cursor: 3, length: 4, offset: 0, text: "重开会议", selectionLength: 1)
let replacementSelection = ProofreadTextSample(cursor: 3, length: 4, offset: 0, text: "重开会期", selectionLength: 1)
changes.reset(to: previousSelection)
check(changes.observe(replacementSelection) == .settle &&
      changes.observe(replacementSelection) == .committed(NSRange(location: 3, length: 1)) &&
      !replacementSelection.hasCaret, "a non-empty selection can observe a committed change without authorizing a write")

let committedFixture = sample("NCProofreadFixture。👩🏽‍💻审批留成真好")
let fixtureBeforeCommit = sample("NCProofreadFixture。👩🏽‍💻审批留成真")
for phonetic in ["hao", "hāo", "ni'hao"] {
    changes.reset(to: fixtureBeforeCommit)
    let provisional = sample(fixtureBeforeCommit.text + phonetic)
    changes.reportValueChange()
    check(changes.observe(provisional, at: 1, stableFor: 0.09, composition: .chineseFallback) == .provisional,
          "Apple Chinese input holds a phonetic tail even if AX reports it as committed")
    changes.reportValueChange()
    check(changes.observe(provisional, at: 2.2, stableFor: 0.09, composition: .chineseFallback) == .provisional,
          "a long-held phonetic tail still cannot settle")
    check(changes.observe(committedFixture, at: 2.3, stableFor: 0.09, composition: .chineseFallback) == .settle,
          "the exact Han commit starts normal settlement")
    changes.reportValueChange()
    check(changes.observe(committedFixture, at: 2.34, stableFor: 0.09, composition: .chineseFallback) == .settle,
          "an early duplicate deadline cannot shorten the required separation")
    check(changes.observe(committedFixture, at: 2.4, stableFor: 0.09, composition: .chineseFallback) == .committed(
        NSRange(location: fixtureBeforeCommit.length, length: 1)), "confirmed Han checks the correct UTF-16 span")
}
changes.reset(to: fixtureBeforeCommit)
let romanText = sample(fixtureBeforeCommit.text + "abc")
check(changes.observe(romanText, composition: .committed) == .settle &&
      changes.observe(romanText, composition: .committed) == .committed(NSRange(location: fixtureBeforeCommit.length, length: 3)),
      "direct layout and no-event observation still reconcile a Roman tail")
changes.reset(to: fixtureBeforeCommit)
let mixedPaste = sample(fixtureBeforeCommit.text + "好abc")
check(changes.observe(mixedPaste, composition: .committed) == .settle &&
      changes.observe(mixedPaste, composition: .committed) == .committed(NSRange(location: fixtureBeforeCommit.length, length: 4)),
      "positively confirmed mixed insertion remains eligible")
check(changes.observe(mixedPaste, composition: .chineseFallback) == .unchanged,
      "an already confirmed literal Roman tail remains anchored after the input source changes")
changes.reset(to: fixtureBeforeCommit)
check(changes.observe(mixedPaste, composition: .chineseFallback) == .provisional,
      "an ambiguous mixed insertion ending in a phonetic tail waits for positive evidence")
let mixedWithPunctuation = sample(mixedPaste.text + "。")
check(changes.observe(mixedWithPunctuation, composition: .chineseFallback) == .provisional,
      "punctuation in the same AX edit cannot certify Roman input the host did not confirm")
check(changes.observe(mixedWithPunctuation, composition: .committed) == .settle &&
      changes.observe(mixedWithPunctuation, composition: .committed) == .committed(
        NSRange(location: fixtureBeforeCommit.length, length: 5)),
      "the exact same mixed insertion settles with positive host evidence")

let coalescedBaseline = sample("审批留成")
let unsettledHan = sample("审批留成真")
let coalescedPinyin = sample("审批留成真hao")
let finishedHan = sample("审批留成真好")
let interval = ProofreadReconciliation.stabilityInterval
let boundaryFixtures: [(String, String)] = [
    ("adjacent", ""), ("ASCII space", " "), ("ideographic space", "　"), ("tab", "\t"),
    ("no-break space", "\u{00A0}"), ("narrow no-break space", "\u{202F}"), ("thin space", "\u{2009}"),
    ("ASCII comma", ","), ("ASCII colon", ":"), ("ASCII semicolon", ";"),
    ("Chinese comma", "，"), ("Chinese colon", "："), ("Chinese semicolon", "；"),
    ("opening parenthesis", "（"), ("closing quote", "”"), ("dash and ellipsis", "——…"),
    ("symbol", "∑"), ("currency and math", "¥+"), ("ideographic full stop", "。"),
    ("emoji", "👩🏽‍💻"), ("flag", "🇨🇳"), ("emoji and punctuation", "👍🏽 ，"),
    ("line break", "\n"), ("CRLF", "\r\n"), ("line separator", "\u{2028}"), ("paragraph separator", "\u{2029}"),
]
for (name, separator) in boundaryFixtures {
    let before = sample("请核对审批留成" + separator)
    let provisional = sample(before.text + "hao")
    let after = sample(before.text + "好")
    let literal = sample(before.text + "好abc")
    changes.reset(to: before)
    changes.reportValueChange()
    check(changes.observe(provisional, at: 1, stableFor: interval, composition: .chineseFallback) == .provisional &&
          changes.observe(provisional, at: 2.22, stableFor: interval, composition: .chineseFallback) == .provisional,
          "an unverified phonetic tail after \(name) stays held")
    check(changes.observe(after, at: 2.3, stableFor: interval, composition: .chineseFallback) == .settle &&
          changes.observe(after, at: 2.4, stableFor: interval, composition: .chineseFallback) == .committed(
            NSRange(location: before.length, length: 1)),
          "the actual Han commit starts a new stability interval after \(name)")
    changes.reset(to: before)
    changes.reportValueChange()
    check(changes.observe(provisional, at: 1, stableFor: interval, composition: .chineseFallback) == .provisional &&
          changes.observe(before, at: 2, stableFor: interval, composition: .chineseFallback) == .unchanged,
          "cancelling a tail after \(name) returns to the preserved baseline without analysis")
    changes.reset(to: nil)
    check(changes.observe(provisional, at: 1, composition: .chineseFallback) == .provisional,
          "focus during an unverified tail after \(name) cannot adopt it")
    changes.reset(to: before)
    check(changes.observe(literal, composition: .committed) == .settle &&
          changes.observe(literal, composition: .committed) == .committed(NSRange(location: before.length, length: 4)) &&
          changes.observe(literal, composition: .chineseFallback) == .unchanged,
          "a positively confirmed mixed insertion after \(name) stays eligible and anchored")
}

let body = "开头 Café。\n请核对👩🏽‍💻审批留成（"
let suffix = "原文版本 Beta。\n下一行正常。"
let bodyEnd = body.utf16.count
let interiorBaseline = sample(body + suffix, cursor: bodyEnd)
let interiorProvisional = sample(body + "hǎo" + suffix, cursor: bodyEnd + 3)
let movedDuringHold = sample(interiorProvisional.text)
let interiorFinal = sample(body + "好" + suffix, cursor: bodyEnd + 1)
changes.reset(to: nil)
check(changes.observe(interiorBaseline, composition: .chineseFallback) == .unchanged,
      "a quiet focus read can establish existing interior Roman context")
check(changes.observe(interiorProvisional, at: 1, stableFor: interval, composition: .chineseFallback) == .provisional &&
      changes.observe(movedDuringHold, at: 2.22, stableFor: interval, composition: .chineseFallback) == .provisional,
      "the no-event edit boundary retains ambiguous text across a moved caret and multiline context")
check(changes.observe(interiorFinal, at: 2.3, stableFor: interval, composition: .chineseFallback) == .settle &&
      changes.observe(interiorFinal, at: 2.4, stableFor: interval, composition: .chineseFallback) ==
        .committed(NSRange(location: bodyEnd, length: 1)),
      "the final Han retains the exact UTF-16 insertion and the shifted known Roman suffix")

changes.reset(to: nil)
check(changes.observe(interiorProvisional, at: 1, composition: .chineseFallback) == .provisional &&
      changes.observe(movedDuringHold, at: 2.22, composition: .chineseFallback) == .unchanged &&
      changes.untrustedRanges == [NSRange(location: bodyEnd, length: 3)],
      "moving the caret after an ambiguous focus capture creates no edit and keeps the exclusion")
changes.reportValueChange()
check(changes.observe(interiorFinal, at: 2.3, stableFor: interval, composition: .chineseFallback) == .settle &&
      changes.observe(interiorFinal, at: 2.4, stableFor: interval, composition: .chineseFallback) ==
        .committed(NSRange(location: bodyEnd, length: 1)),
      "a final Han recovers the exact edit after focus during composition")

for phonetic in ["h", "ha", "h\u{0061}\u{030C}o", "lüè", "ni’hao", "ｈａｏ", "ㄏㄠˇ"] {
    changes.reset(to: sample(""))
    let firstRoman = sample(phonetic)
    check(changes.observe(firstRoman, at: 1, composition: .chineseFallback) == .provisional &&
          changes.observe(firstRoman, at: 2.22, composition: .chineseFallback) == .provisional,
          "phonetic entry before any Han remains unverified \(phonetic.debugDescription)")
}

let stableRoman = sample("说明 Café，末尾。")
changes.reset(to: stableRoman)
let movedRoman = sample("请核对审批留成。\n" + stableRoman.text)
check(changes.observe(movedRoman, composition: .chineseFallback) == .settle &&
      changes.observe(movedRoman, composition: .chineseFallback) ==
        .committed(NSRange(location: 0, length: movedRoman.length - stableRoman.length)),
      "an unmarked Han-only programmatic insertion retains shifted, byte-exact Roman context")
let decomposedRoman = sample(movedRoman.text.replacingOccurrences(of: "Café", with: "Cafe\u{0301}"))
check(changes.observe(decomposedRoman, composition: .chineseFallback) == .provisional,
      "visually equivalent but different UTF-16 cannot certify a changed Roman run")
changes.reset(to: stableRoman)
let repeatedRoman = sample("说明 Café，Café，末尾。")
check(changes.observe(repeatedRoman, composition: .chineseFallback) == .provisional,
      "an identical spelling elsewhere in the baseline cannot certify a duplicate insertion")
changes.reset(to: sample("审批留成 ni/hao。"))
check(changes.observe(sample("审批留成 nihao。"), composition: .chineseFallback) == .provisional,
      "a zero-length deletion merging phonetic runs is an edit to the run")

func boundedSample(_ text: String, cursor: Int) -> ProofreadTextSample {
    let string = text as NSString
    let start = max(0, cursor - 640)
    let end = min(string.length, cursor + 160)
    return ProofreadTextSample(cursor: cursor, length: string.length, offset: start,
                               text: string.substring(with: NSRange(location: start, length: end - start)))
}
let padded = String(repeating: "旧", count: 805) + "。\n" + body
let paddedEnd = padded.utf16.count
let boundedBefore = boundedSample(padded + suffix, cursor: paddedEnd)
let boundedProvisional = boundedSample(padded + "hao" + suffix, cursor: paddedEnd + 3)
let boundedFinal = boundedSample(padded + "好" + suffix, cursor: paddedEnd + 1)
changes.reset(to: boundedBefore)
check(boundedBefore.offset > 0 && boundedProvisional.offset != boundedBefore.offset &&
      changes.observe(boundedProvisional, at: 1, composition: .chineseFallback) == .provisional,
      "a shifted left edge of a bounded AX capture cannot hide the provisional range")
check(changes.observe(boundedFinal, at: 2.3, stableFor: interval, composition: .chineseFallback) == .settle &&
      changes.observe(boundedFinal, at: 2.4, stableFor: interval, composition: .chineseFallback) ==
        .committed(NSRange(location: paddedEnd, length: 1)),
      "shifted bounded captures retain exact offsets and unaffected Roman context after Han commit")
let farAway = ProofreadTextSample(cursor: 1200, length: 1300, offset: 1197, text: "hao。")
changes.reset(to: ProofreadTextSample(cursor: 0, length: 1300, offset: 0, text: "原来的窗口"))
check(changes.observe(farAway, composition: .chineseFallback) == .provisional,
      "a Roman run outside all prior sampled offsets has no unchanged origin")

for composition: ProofreadComposition in [.chineseFallback, .composing, .unknown] {
    changes.reset(to: coalescedBaseline)
    changes.reportValueChange()
    check(changes.observe(unsettledHan, at: 1, stableFor: interval, composition: .chineseFallback) == .settle,
          "the first Han is visible before stability")
    changes.reportValueChange()
    check(coalescedPinyin.change(from: coalescedBaseline, reported: true) == NSRange(location: 4, length: 4),
          "the first Han and new Roman tail share an edit range")
    check(changes.observe(coalescedPinyin, at: 1.03, stableFor: interval, composition: composition) == .provisional &&
          changes.observe(coalescedPinyin, at: 1.25, stableFor: interval, composition: composition) == .provisional,
          "coalesced Pinyin is held despite time passing, with or without visible marked or candidate evidence")
    check(changes.observe(finishedHan, at: 1.30, stableFor: interval, composition: .chineseFallback) == .settle,
          "the confirmed second Han receives a fresh stability interval")
    check(changes.observe(finishedHan, at: 1.40, stableFor: interval, composition: .chineseFallback) == .committed(
        NSRange(location: 4, length: 2)), "the last safe baseline survives both the unsettled Han and provisional suffix")
}
changes.reset(to: nil)
check(changes.observe(coalescedPinyin, at: 1, composition: .chineseFallback) == .provisional,
      "attaching during a visible phonetic tail cannot establish a baseline even without AX notifications")
changes.reportValueChange()
check(changes.observe(finishedHan, at: 2, composition: .chineseFallback) == .settle &&
      changes.observe(finishedHan, at: 2.1, composition: .chineseFallback) == .committed(NSRange(location: 5, length: 1)),
      "a later reported confirmed Han recovers after attaching during provisional text")

let latinHeading = "NCProofreadFixture。"
let headingFixture = latinHeading + "👩🏽‍💻审批留成真"
let headingRange = NSRange(location: 0, length: latinHeading.utf16.count - 1)
changes.reset(to: nil)
check(changes.observe(sample(headingFixture, cursor: 0), at: 0, composition: .chineseFallback) == .provisional &&
      changes.untrustedRanges == [headingRange], "the exact Safari caret-zero heading is untrusted at focus")
check(changes.observe(sample(headingFixture, cursor: 5), at: 0.2, composition: .chineseFallback) == .provisional &&
      changes.observe(sample(headingFixture), at: 0.4, composition: .chineseFallback) == .unchanged &&
      changes.untrustedRanges == [headingRange], "moving through and past the heading adds no proof or edit")
changes.reportValueChange()
let visiblePreedit = sample(headingFixture + "hao")
check(changes.observe(visiblePreedit, at: 1, stableFor: interval, composition: .chineseFallback) == .provisional &&
      changes.observe(visiblePreedit, at: 2.22, stableFor: interval, composition: .chineseFallback) == .provisional &&
      changes.observe(visiblePreedit, at: 2.23, composition: .composing) == .provisional,
      "the exact visible Pinyin and the candidate-window suspension never settle")
let headingCommit = sample(headingFixture + "好")
let hanInsertion = NSRange(location: headingFixture.utf16.count, length: 1)
check(changes.observe(headingCommit, at: 2.3, stableFor: interval, composition: .chineseFallback) == .settle &&
      changes.observe(headingCommit, at: 2.4, stableFor: interval, composition: .chineseFallback) == .committed(hanInsertion) &&
      changes.untrustedRanges == [headingRange], "exact Han settles from a partial reference without trusting the heading")
let scoped = ProofreadAnalysisRequest(sample: headingCommit, range: hanInsertion, excluded: changes.untrustedRanges).sentences
check(scoped == [ProofreadSentence(text: "👩🏽‍💻审批留成真好", offset: latinHeading.utf16.count, context: "")],
      "primary and optional review receive only the clean affected sentence")
let rewritten = sample(headingCommit.text.replacingOccurrences(of: "留成", with: "流程"))
changes.adoptVerifiedWrite(rewritten)
check(changes.observe(rewritten, at: 2.6, composition: .chineseFallback) == .unchanged &&
      changes.untrustedRanges == [headingRange], "verified writeback and later idle reads retain the heading exclusion")

let mixedHeading = "Latin审批留成\n"
changes.reset(to: nil)
let multilineBefore = mixedHeading + "前一段汉文"
check(changes.observe(sample(multilineBefore, cursor: 0), at: 0, composition: .chineseFallback) == .provisional,
      "a heading with Han and inherited Latin is partially untrusted")
let multipleEdits = sample(multilineBefore + "\n第二段以经完成。")
let appended = NSRange(location: multilineBefore.utf16.count, length: multipleEdits.length - multilineBefore.utf16.count)
check(changes.observe(multipleEdits, at: 1, composition: .chineseFallback) == .settle &&
      changes.observe(multipleEdits, at: 1.2, composition: .chineseFallback) == .committed(appended),
      "a non-typing multiline commit settles with an unchanged excluded heading")
let multilineSelection = ProofreadAnalysisRequest(sample: multipleEdits, range: appended, excluded: changes.untrustedRanges).sentences
check(multilineSelection.map(\.text) == ["前一段汉文", "第二段以经完成。"] &&
      multilineSelection.last?.context == "前一段汉文", "clean prior context is retained across a multiline boundary")
let editsInsideUntrusted = sample("Latin审批留成好\n前一段汉文")
let inside = NSRange(location: "Latin审批留成".utf16.count, length: 1)
changes.reset(to: nil)
_ = changes.observe(sample(multilineBefore, cursor: 0), composition: .chineseFallback)
check(changes.observe(editsInsideUntrusted, at: 1, composition: .chineseFallback) == .settle &&
      changes.observe(editsInsideUntrusted, at: 1.2, composition: .chineseFallback) == .committed(inside) &&
      ProofreadAnalysisRequest(sample: editsInsideUntrusted, range: inside, excluded: changes.untrustedRanges).sentences.isEmpty,
      "an edit inside an untrusted sentence produces no model input")

var pending = ProofreadPendingAnalysis()
let fixtureChange = NSRange(location: fixtureBeforeCommit.length, length: 1)
pending.record(fixtureChange, in: committedFixture)
let request = pending.matching(committedFixture)
check(request?.range == fixtureChange && pending.matching(committedFixture) == request,
      "a committed check survives a transient failed inference validation without another text change")
if let request { pending.complete(request) }
check(pending.matching(committedFixture) == nil, "a terminal analysis is not retried by duplicate notifications")
pending.record(fixtureChange, in: committedFixture)
check(pending.matching(fixtureBeforeCommit) == nil && pending.matching(committedFixture) == nil,
      "an observed different sample retires the stale request")
pending.record(fixtureChange, in: committedFixture)
pending.clear()
check(pending.matching(committedFixture) == nil, "changing the source binding drops the old request")
let batch = sample("审批留成。\n一段未改的文字。\n已经提交。")
pending.record(NSRange(location: 2, length: 2), in: batch)
let batchUpdate = sample("审批留成。\n一段未改的文字。\n以经提交。")
pending.record((batchUpdate.text as NSString).range(of: "以经"), in: batchUpdate)
let batchAtStart = sample(batchUpdate.text, cursor: 0)
check(pending.matching(batchAtStart)?.sentences.map(\.text) == ["审批留成。", "以经提交。"],
      "pending commits coalesce across revisions without including unrelated sentences or dropping on a caret move")
pending.clear()

let newline = sample("我们以经完成\n")
check(ProofreadSentence.changed(in: newline, range: NSRange(location: 6, length: 1)).map(\.text) == ["我们以经完成"],
      "a newline commit can still check the line it closed")

let replaced = sample("已有内容。我已经完成了。")
check(replaced.change(from: first, reported: false) == NSRange(location: 6, length: 1), "same-length edits reconcile without key events")
let beforeIME = sample("我以")
let afterIME = sample("我以经完成")
changes.reset(to: beforeIME)
check(changes.observe(afterIME) == .settle, "tentative text needs a settled committed sample")
changes.suspend()
check(changes.observe(afterIME) == .settle, "marked or unknown composition clears tentative stability")
check(changes.observe(afterIME) == .committed(NSRange(location: 2, length: 3)), "a later committed value can be analyzed")

let movedFrom = ProofreadTextSample(cursor: 720, length: 900, offset: 710, text: "早期记录中还有可见的短文字")
let movedTo = ProofreadTextSample(cursor: 725, length: 900, offset: 714, text: "中还有可见的短文字和其他内容")
check(movedTo.change(from: movedFrom, reported: false) == nil, "overlapping samples across a moving caret do not look like edits")
let longPaste = ProofreadTextSample(cursor: 1200, length: 1200, offset: 560, text: String(repeating: "甲", count: 638) + "以经")
check(longPaste.change(from: initial, reported: true) == NSRange(location: 560, length: 640), "large pastes are bounded to the sample")

let tabTarget = NSRange(location: 28, length: 2)
let tabCaret = NSRange(location: 37, length: 0)
let targetStartOnly = NSRange(location: 28, length: 0)
check(ProofreadTabWrite.matchRange(tabTarget, expected: tabTarget, pendingAt: tabCaret) == .verified,
      "native selection proof includes the target length")
check(ProofreadTabWrite.matchRange(tabCaret, expected: tabTarget, pendingAt: tabCaret) == .unavailable,
      "the original caret permits a bounded read while the target is settling")
check(ProofreadTabWrite.matchRange(targetStartOnly, expected: tabTarget, pendingAt: tabCaret) == .changed,
      "the target location without its exact selection length cannot authorize a write or restoration")

let tabCases: [(String, ProofreadTabWrite.SelectionRequest, ProofreadTabWrite.Readback,
                ProofreadTabWrite.NoWriteEvidence, Bool?, ProofreadTabWrite.Disposition, [String])] = [
    ("no dispatch, even when readback would be unavailable", .notDispatched, .verified, .unresolved, true,
     .pass, ["select"]),
    ("acknowledged selection with unverified restoration", .acknowledged, .unavailable, .unresolved, true,
     .selectionUncertain, ["select", "ready", "no-write"]),
    ("unconfirmed selection with only the original caret", .unconfirmed, .unavailable, .unresolved, true,
     .selectionUncertain, ["select", "ready", "no-write"]),
    ("unconfirmed selection with verified restoration", .unconfirmed, .rejected, .restored, true,
     .pass, ["select", "ready", "no-write"]),
    ("unconfirmed selection with partial evidence", .unconfirmed, .unavailable, .unresolved, true,
     .selectionUncertain, ["select", "ready", "no-write"]),
    ("unconfirmed selection with foreign caret or focus", .unconfirmed, .changed, .restored, true,
     .selectionUncertain, ["select", "ready"]),
    ("unconfirmed selection with full independent proof", .unconfirmed, .verified, .unresolved, true,
     .dispatched(acknowledged: true), ["select", "ready", "write"]),
    ("unconfirmed text write after full proof", .acknowledged, .verified, .restored, false,
     .dispatched(acknowledged: false), ["select", "ready", "write"]),
    ("dispatch deadline closes after full proof", .acknowledged, .verified, .restored, nil,
     .pass, ["select", "ready", "write", "no-write"]),
]
for (name, request, proof, noWrite, acknowledged, expected, expectedSteps) in tabCases {
    var steps: [String] = []
    let disposition = ProofreadTabWrite.run(
        select: { steps.append("select"); return request },
        ready: { steps.append("ready"); return proof },
        resolveWithoutWrite: { actual in
            check(actual == request, "\(name) preserves the selection request outcome")
            steps.append("no-write")
            return noWrite
        },
        write: { steps.append("write"); return acknowledged }
    )
    check(disposition == expected && steps == expectedSteps &&
          disposition.consumesOriginalPress == (expected != .pass),
          "\(name) resolves the original event in one operation")
}
for (first, second, expectedWrites, expectedReads):
    (ProofreadTabWrite.Readback, ProofreadTabWrite.Readback, Int, [Bool]) in [
        (.verified, .changed, 1, [false]), (.unavailable, .verified, 1, [false, true]),
        (.unavailable, .unavailable, 0, [false, true]), (.unavailable, .changed, 0, [false, true]),
         (.changed, .verified, 0, [false]), (.rejected, .verified, 0, [false])
    ] {
    var reads: [Bool] = []
    var writes = 0
    let disposition = ProofreadTabWrite.run(select: { .unconfirmed }, ready: {
        ProofreadTabWrite.verify(canRead: { true }, read: { retry in
            reads.append(retry)
            return retry ? second : first
        })
    }, resolveWithoutWrite: { _ in .unresolved }, write: { writes += 1; return true })
    check(reads == expectedReads && writes == expectedWrites &&
          disposition == (writes == 1 ? .dispatched(acknowledged: true) : .selectionUncertain),
          "native readback after an AX error retries missing evidence and dispatches at most once")
}
for result: ProofreadTabWrite.Readback in [.unavailable, .verified] {
    var exhaustedReads = 0
    let proof = ProofreadTabWrite.verify(canRead: { exhaustedReads == 0 }, read: { _ in
        exhaustedReads += 1
        return result
    })
    check(proof == .unavailable && exhaustedReads == 1,
          "native verification cannot retry or authorize a write after the existing work budget closes")
}

for mode in ["Pinyin candidate click", "other IME commit", "paste", "dictation commit", "text expansion", "programmatic insertion"] {
    var tracker = ProofreadTextChanges()
    tracker.reset(to: initial)
    tracker.reportValueChange()
    if mode.contains("IME") || mode.contains("Pinyin") || mode.contains("dictation") {
        tracker.suspend()
    }
    let text = sample("已有内容。\n第一段留成有问题。\n第二段以经处理。\n")
    check(tracker.observe(text) == .settle, "\(mode) starts from an editor value change")
    if case .committed(let change) = tracker.observe(text) {
        let sentences = ProofreadSentence.changed(in: text, range: change)
        check(sentences.map(\.text) == ["第一段留成有问题。", "第二段以经处理。"], "\(mode) checks inserted lines even with a trailing newline")
    } else {
        check(false, "\(mode) resulted in committed text")
    }
}

let originalSentence = ProofreadSentence(text: "先核对留成和以经。", offset: 4, context: "")
let updatedSentence = ProofreadSentence(text: "先核对流程图和以经。", offset: 4, context: "")
let accepted = ProofreadEdit.locate(old: "留成", new: "流程图", sentence: originalSentence.text, confidence: 1, source: "fixture")!
let other = ProofreadEdit.locate(old: "以经", new: "已经", sentence: originalSentence.text, confidence: 1, source: "fixture")!
let rebased = originalSentence.rebasing(other, after: accepted, in: originalSentence, updated: updatedSentence)
check(rebased?.sentence == updatedSentence && rebased?.edit.range.location == other.range.location + 1,
      "accepting a length-changing edit preserves the verified remaining range in its sentence")
check(originalSentence.rebasing(accepted, after: accepted, in: originalSentence, updated: updatedSentence) == nil,
      "applied or overlapping ranges are dropped")
let later = ProofreadSentence(text: "以经提交。", offset: 15, context: "")
let laterEdit = ProofreadEdit.locate(old: "以经", new: "已经", sentence: later.text, confidence: 1, source: "fixture")!
let movedLater = later.rebasing(laterEdit, after: accepted, in: originalSentence, updated: updatedSentence)
check(movedLater?.sentence.offset == later.offset + 1 && movedLater?.edit == laterEdit, "a later sentence shifts as a unit")

let font = NSAttributedString.Key("AXFont")
let paragraph = NSAttributedString.Key("AXParagraphStyle")
let fixtureStyle: [NSAttributedString.Key: Any] = [font: "bold", paragraph: "left"]
let styled = NSMutableAttributedString(string: "留成", attributes: fixtureStyle)
check(ProofreadEditFormatting.uniform(styled, matching: "留成") == fixtureStyle as NSDictionary, "a verified uniform run is eligible")
check(ProofreadEditFormatting.uniform(styled, matching: "流程") == nil, "same-length stale source text is ineligible")
check(ProofreadEditFormatting.uniform(nil, matching: "留成") == nil, "missing attributed readback stays copy-only")
check(ProofreadEditFormatting.uniform(NSAttributedString(string: "留成"), matching: "留成") == nil, "unverifiable style stays copy-only")
check(ProofreadEditFormatting.uniform(NSAttributedString(string: "留成", attributes: [.init("AXLanguage"): "zh"]),
                                      matching: "留成") == nil, "non-style metadata alone cannot establish formatting")
styled.addAttribute(NSAttributedString.Key("AXMisspelled"), value: true, range: NSRange(location: 0, length: 1))
check(ProofreadEditFormatting.uniform(styled, matching: "留成") != nil, "linguistic annotations do not split formatting")
styled.addAttribute(paragraph, value: "center", range: NSRange(location: 1, length: 1))
check(ProofreadEditFormatting.uniform(styled, matching: "留成") == nil, "mixed paragraph attributes block replacement")
styled.setAttributes([font: "italic"], range: NSRange(location: 1, length: 1))
check(ProofreadEditFormatting.uniform(styled, matching: "留成") == nil, "mixed font runs block replacement")
styled.setAttributes([font: "bold", NSAttributedString.Key("AXLink"): "fixture"], range: NSRange(location: 0, length: 2))
check(ProofreadEditFormatting.uniform(styled, matching: "留成") == nil, "linked text stays copy-only even with a uniform font")

let parts = [NSRange(location: 1, length: 1), NSRange(location: 2, length: 1), NSRange(location: 3, length: 1)]
let viewport = CGRect(x: 100, y: 100, width: 200, height: 60)
let boxes = [CGRect(x: 120, y: 120, width: 10, height: 14), CGRect(x: 130, y: 120, width: 10, height: 14),
             CGRect(x: 104, y: 137, width: 10, height: 14)]
let layout = ProofreadGeometry.resolve(parts, visible: nil, viewport: viewport) { boxes[$0.location - 1] }
check(layout == .marks([CGRect(x: 120, y: 120, width: 20, height: 14), boxes[2]]), "a wrapped edit uses separate exact line boxes")
let scrolled = ProofreadGeometry.resolve(parts, visible: nil, viewport: viewport) { boxes[$0.location - 1].offsetBy(dx: 0, dy: -18) }
check(scrolled != layout, "same edit can reanchor after scrolling")
check(ProofreadGeometry.resolve(parts, visible: NSRange(location: 4, length: 8), viewport: viewport) { _ in nil } == .offscreen,
      "an offscreen range is hidden")
check(ProofreadGeometry.resolve(parts, visible: nil, viewport: viewport) { _ in nil } == .unavailable,
      "missing exact geometry is flagged for a separate edge or manual entry")
check(ProofreadGeometry.resolve(parts, visible: nil, viewport: viewport) { _ in CGRect(x: 110, y: 120, width: 1, height: 13) } == .unavailable,
      "a caret-sized bound never becomes an underline")
check(ProofreadGeometry.resolve(parts, visible: nil, viewport: viewport) { _ in CGRect(x: 110, y: 154, width: 14, height: 13) } == .offscreen,
      "clipped text never paints a mark at the scroll viewport edge")

func tab(_ flags: CGEventFlags = [], repeatKey: Bool = false, down: Bool = true) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: down)!
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
    return event
}
let firstID = UUID(), nextID = UUID()
let lastID = UUID()
let rows = [firstID, nextID, lastID]
var keyboard = ProofreadKeyboardSelection(rows: rows)
check(keyboard.selected == nil, "multiple live suggestions leave both write shortcuts unarmed")
check(keyboard.row(at: 1, in: rows) == nextID, "the second row key targets the second displayed suggestion")
keyboard.select(nextID)
check(keyboard.selected == nextID, "insert and replace resolve to the explicitly selected ID")
keyboard.select(lastID)
check(keyboard.selected == lastID, "a different row key changes the selected ID")
check(keyboard.row(at: 1, in: [lastID, nextID, firstID]) == nil &&
      keyboard.row(at: 1, in: [firstID, lastID]) == nil &&
      keyboard.row(at: 3, in: rows) == nil,
      "reordered, removed or nonexistent rows cannot be selected by a stale index")
keyboard = ProofreadKeyboardSelection(rows: rows)
check(keyboard.selected == nil, "a re-opened list requires a new choice even if suggestion IDs survived")
keyboard = ProofreadKeyboardSelection()
check(keyboard.selected == nil && keyboard.row(at: 0, in: rows) == nil,
      "closing or changing focus clears the selection and displayed rows")
check(ProofreadKeyboardSelection(rows: [firstID]).selected == firstID, "one unambiguous suggestion is immediately usable")

var confirmation = ProofreadConfirmation()
var preflights = 0
func ready(_ id: UUID) -> Bool { preflights += 1; return id == firstID }
check(confirmation.tabSuggestion(for: tab(), validate: ready) == nil && preflights == 0, "no-card Tab passes without touching AX")
confirmation.activate(firstID)
for flag: CGEventFlags in [.maskShift, .maskCommand, .maskAlternate, .maskControl, .maskSecondaryFn] {
    check(confirmation.tabSuggestion(for: tab(flag), validate: ready) == nil && preflights == 0, "modified Tab passes without a preflight")
}
check(confirmation.tabSuggestion(for: tab(repeatKey: true), validate: ready) == nil && preflights == 0, "repeat Tab passes before validation")
check(confirmation.tabSuggestion(for: tab(down: false), validate: ready) == nil && preflights == 0, "Tab up cannot claim a suggestion")
for reason in ["IME composing", "IME status unknown", "new window", "changed range", "read-only editor"] {
    check(confirmation.tabSuggestion(for: tab(), validate: { _ in false }) == nil, "\(reason) blocks confirmation")
}
check(confirmation.tabSuggestion(for: tab(), validate: ready) == firstID, "only active valid plain Tab reaches the suggestion")
check(confirmation.claim(firstID, requiresTabTarget: true), "the active suggestion is claimed before scheduling the write")
check(!confirmation.claim(firstID) && !confirmation.claim(nextID), "rapid click or Tab cannot claim a second write")
check(confirmation.tabSuggestion(for: tab(), validate: ready) == nil, "another Tab while applying is untouched")
confirmation.finish()
confirmation.activate(nil)
check(!confirmation.claim(firstID, requiresTabTarget: true), "a dismissed suggestion cannot be reclaimed by Tab")
confirmation.activate(nextID)
check(!confirmation.claim(firstID, requiresTabTarget: true), "an earlier result cannot use a newer card's Tab")
check(confirmation.claim(nextID, requiresTabTarget: true), "the newer card has its own independent confirmation")
check(ProofreadConfirmation.supportsTab(in: "com.apple.TextEdit", hasWebArea: false),
      "TextEdit retains native inline Tab acceptance")
for scope in ["com.google.Chrome", "com.apple.Safari", "com.apple.Notes", "com.stablyai.orca"] {
    check(!ProofreadConfirmation.supportsTab(in: scope, hasWebArea: false),
          "an adapter without verified native keyboard acceptance never activates Tab")
}
check(!ProofreadConfirmation.supportsTab(in: "com.apple.TextEdit", hasWebArea: true),
      "a web route cannot activate Tab through a native app identity")

@MainActor
func selectionChecks() async {
    let before = "NCProofreadFixture。👩🏽‍💻审批留成需要重新确认。"
    let after = "NCProofreadFixture。👩🏽‍💻审批流程需要重新确认。"
    let fixture = NSMutableAttributedString(string: before, attributes: fixtureStyle)
    var selection = tabCaret
    var selectionRequests = 0, tabWrites = 0, undoWrites = 0
    let accepted = ProofreadTabWrite.run(select: {
        selectionRequests += 1
        return .unconfirmed
    }, ready: {
        ProofreadTabWrite.verify(canRead: { true }, read: { retry in
            if retry { selection = tabTarget }
            let range = ProofreadTabWrite.matchRange(selection, expected: tabTarget, pendingAt: tabCaret)
            guard range == .verified else { return range }
            return ProofreadEditFormatting.uniform(fixture.attributedSubstring(from: selection), matching: "留成")
                == fixtureStyle as NSDictionary ? .verified : .changed
        })
    }, resolveWithoutWrite: { _ in .unresolved }, write: {
        tabWrites += 1
        fixture.replaceCharacters(in: selection, with: "流程")
        selection = tabCaret
        return true
    })
    check(accepted == .dispatched(acknowledged: true) && selectionRequests == 1 && tabWrites == 1 &&
          fixture.string.utf16.elementsEqual(after.utf16) && selection == tabCaret &&
          ProofreadEditFormatting.uniform(fixture.attributedSubstring(from: tabTarget), matching: "流程")
            == fixtureStyle as NSDictionary, "a delayed native selection with an AX error admits one exact styled replacement")
    let reversed = await ProofreadSelectionWrite.run(attempts: 1, select: {
        guard fixture.string.utf16.elementsEqual(after.utf16), selection == tabCaret else { return false }
        selection = tabTarget
        return true
    }, read: {
        guard selection == tabTarget,
              ProofreadEditFormatting.uniform(fixture.attributedSubstring(from: selection), matching: "流程")
                == fixtureStyle as NSDictionary else { return .changed }
        return .target
    }, wait: {}, restoreIfOwned: {}) { dispatch in
        dispatch()
        undoWrites += 1
        fixture.replaceCharacters(in: selection, with: "留成")
        selection = tabCaret
        return true
    }
    check(reversed == .verified && undoWrites == 1 && selection == tabCaret &&
          fixture.isEqual(to: NSAttributedString(string: before, attributes: fixtureStyle)),
          "the native Undo sequence restores exact UTF-16 text, style and caret in the synthetic fixture")

    var reads = 0, waits = 0, writes = 0, restores = 0
    let settled = await ProofreadSelectionWrite.run(attempts: 4, select: { true }, read: {
        reads += 1
        return reads <= 2 ? .pending : .target
    }, wait: { waits += 1 }, restoreIfOwned: { restores += 1 }) { dispatch in
        dispatch()
        writes += 1
        return true
    }
    check(settled == .verified && waits == 2 && writes == 1 && restores == 0, "a lagged browser selection settles before exactly one write")

    reads = 0; waits = 0
    let timedOut = await ProofreadSelectionWrite.run(attempts: 4, select: { true }, read: {
        reads += 1
        return .pending
    }, wait: { waits += 1 }, restoreIfOwned: { restores += 1 }) { _ in
        writes += 1
        return false
    }
    check(timedOut == .notWritten && reads == 4 && waits == 3 && writes == 1 && restores == 1,
          "selection settlement has a finite deadline and hands an unwritten target to guarded restoration")

    var ownsSelection = true
    let selectionMoved = await ProofreadSelectionWrite.run(attempts: 4, select: { true }, read: {
        ownsSelection ? .pending : .changed
    }, wait: { ownsSelection = false }, restoreIfOwned: {
        if ownsSelection { restores += 1 }
    }) { _ in
        writes += 1
        return false
    }
    check(selectionMoved == .notWritten && writes == 1 && restores == 1, "a user selection survives an interrupted browser settlement")

    let rejected = await ProofreadSelectionWrite.run(attempts: 1, select: { true }, read: { .target },
                                                     wait: {}, restoreIfOwned: { restores += 1 }) { _ in false }
    check(rejected == .notWritten && restores == 2, "a later preflight failure restores a still-owned selection if dispatch never occurred")
    let uncertain = await ProofreadSelectionWrite.run(attempts: 1, select: { true }, read: { .target },
                                                      wait: {}, restoreIfOwned: { restores += 1 }) { dispatch in
        dispatch()
        writes += 1
        return false
    }
    check(uncertain == .attempted && writes == 2 && restores == 2, "an ambiguous write is never retried or followed by caret restoration")

    var retirementReads = 0, retirementWrites = 0
    let late = await ProofreadSelectionWrite.run(attempts: 2, select: { true }, read: { .pending }, wait: {},
                                                restoreIfOwned: {
        await ProofreadSelectionWrite.restoreLateSelection(attempts: 5, read: {
            retirementReads += 1
            return retirementReads == 3 ? .target : .pending
        }, wait: {}, restore: { retirementWrites += 1 })
    }, write: { _ in writes += 1; return false })
    check(late == .notWritten && retirementReads == 3 && retirementWrites == 1 && writes == 2,
          "a target first published after the write deadline gets one owned caret restoration and no write")
    retirementReads = 0
    await ProofreadSelectionWrite.restoreLateSelection(attempts: 4, read: {
        retirementReads += 1
        switch retirementReads {
        case 1: return .pending
        case 2: return .changed
        default: return .target
        }
    }, wait: {}, restore: { retirementWrites += 1 })
    check(retirementReads == 2 && retirementWrites == 1, "a different range or loss of ownership cancels restoration permanently")
    retirementReads = 0
    await ProofreadSelectionWrite.restoreLateSelection(attempts: 4, read: {
        retirementReads += 1
        return .pending
    }, wait: {}, restore: { retirementWrites += 1 })
    check(retirementReads == 4 && retirementWrites == 1, "a never-published target leaves the original caret alone after the finite wait")
}
await selectionChecks()

// Simplified Pinyin composition, candidate commit/cancel, mixed Chinese/English, and input source switching.
do {
    var tracker = ProofreadTextChanges()
    let base = ProofreadTextSample(cursor: 4, length: 4, offset: 0, text: "审批留成", selectionLength: 0)
    check(tracker.observe(base, at: 1, stableFor: 0.09, composition: .committed) == .unchanged,
          "baseline before Pinyin composition is unchanged")
    // 1. Simplified Pinyin composing ("shenpiliucheng" / "xuyao") must hold provisional.
    let composingSample = ProofreadTextSample(cursor: 9, length: 9, offset: 0, text: "审批留成xuyao", selectionLength: 0)
    check(tracker.observe(composingSample, at: 1.1, stableFor: 0.09, composition: .composing) == .provisional,
          "active Simplified Pinyin composition returns provisional and never commits")
    // 2. Candidate cancel (Esc) reverts text to baseline -> unchanged (no spurious check/replacement).
    check(tracker.observe(base, at: 1.2, stableFor: 0.09, composition: .committed) == .unchanged,
          "cancelling Pinyin composition back to baseline produces unchanged without spurious commit")
    // 3. Candidate commit with mixed Chinese + English (" API v2 需要确认。") settles and commits cleanly.
    let mixedText = "审批留成 API v2 需要确认。"
    let mixedSample = ProofreadTextSample(cursor: mixedText.utf16.count, length: mixedText.utf16.count, offset: 0,
                                          text: mixedText, selectionLength: 0)
    check(tracker.observe(mixedSample, at: 1.3, stableFor: 0.09, composition: .committed) == .settle,
          "committed mixed Chinese/English text enters settling window")
    let committedMixed = tracker.observe(mixedSample, at: 1.45, stableFor: 0.09, composition: .committed)
    check(committedMixed == .committed(NSRange(location: 4, length: mixedText.utf16.count - 4)),
          "mixed Chinese/English commit reports exact UTF-16 span after prior baseline")
    if case .committed(let span) = committedMixed {
        let sentences = ProofreadSentence.changed(in: mixedSample, range: span)
        check(sentences.count == 1 && sentences[0].text == mixedText,
              "mixed Chinese/English sentence keeps Latin tokens intact while checking Han sentence")
    }
    // 4. Input method switch into unverified Chinese fallback while typing Latin phonetic tail ("queren").
    let phoneticText = mixedText + "queren"
    let phoneticSample = ProofreadTextSample(cursor: phoneticText.utf16.count, length: phoneticText.utf16.count, offset: 0,
                                             text: phoneticText, selectionLength: 0)
    check(tracker.observe(phoneticSample, at: 1.6, stableFor: 0.09, composition: .chineseFallback) == .provisional,
          "unverified Chinese IME phonetic tail stays provisional and never enters inference")
    // 5. Cancelling phonetic tail in chineseFallback returns to mixedText without spurious commit.
    check(tracker.observe(mixedSample, at: 1.7, stableFor: 0.09, composition: .chineseFallback) == .unchanged,
          "cancelling phonetic tail in Chinese fallback returns unchanged")
    // 6. Switching to unknown IME state suspends observation cleanly.
    check(tracker.observe(mixedSample, at: 1.8, stableFor: 0.09, composition: .unknown) == .provisional,
          "unknown IME state after input method switch suspends sampling")
}

print("\(checks - failures)/\(checks) inline proofreading checks passed")
if failures > 0 { exit(1) }
