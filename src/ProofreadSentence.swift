import Foundation

struct ProofreadSentence: Equatable {
    let text: String
    let offset: Int
    let context: String
    static let terminators = CharacterSet(charactersIn: "。！？!?\n\r")
    func rebasing(_ edit: ProofreadEdit, after applied: ProofreadEdit, in original: Self, updated: Self)
        -> (sentence: Self, edit: ProofreadEdit)? {
        let absolute = offset + edit.range.location
        let target = original.offset + applied.range.location
        let end = target + applied.range.length
        guard absolute >= end || absolute + edit.range.length <= target else { return nil }
        let delta = applied.new.utf16.count - applied.range.length
        if offset != original.offset {
            let sentence = Self(text: text, offset: offset >= end ? offset + delta : offset, context: context)
            return (sentence, edit)
        }
        let range = NSRange(location: edit.range.location + (absolute >= end ? delta : 0), length: edit.range.length)
        guard let span = Range(range, in: updated.text), updated.text[span].utf16.elementsEqual(edit.old.utf16) else { return nil }
        return (updated, ProofreadEdit(old: edit.old, new: edit.new, range: range, confidence: edit.confidence, source: edit.source))
    }

    static func changed(in sample: ProofreadTextSample, range: NSRange, excluding excluded: [NSRange] = []) -> [Self] {
        var sentences: [Self] = []
        var previous = "", text = "", start = sample.offset
        var leadingBoundaryKnown = sample.offset == 0
        func safeText() -> Bool {
            let span = NSRange(location: start, length: text.utf16.count)
            return !excluded.contains { NSIntersectionRange(span, $0).length > 0 }
        }
        func appendIfEligible(separatorLength: Int = 0) {
            let extent = NSRange(location: start, length: text.utf16.count + separatorLength)
            let affected = range.length > 0 ? NSIntersectionRange(extent, range).length > 0 :
                range.location >= start && range.location <= NSMaxRange(extent)
            if affected, leadingBoundaryKnown, safeText(), (1...160).contains(text.count), text.contains(where: ProofreadTokenizer.isHan) {
                sentences.append(Self(text: text, offset: start, context: String(previous.suffix(160 - text.count))))
            }
        }
        for character in sample.text {
            text.append(character)
            if character.unicodeScalars.contains(where: terminators.contains) {
                if character.isNewline { text.removeLast() }
                appendIfEligible(separatorLength: character.isNewline ? character.utf16.count : 0)
                previous = leadingBoundaryKnown && safeText() ? text : ""
                start += text.utf16.count + (character.isNewline ? character.utf16.count : 0)
                text = ""
                leadingBoundaryKnown = true
            }
        }
        if sample.end == sample.length { appendIfEligible() }
        return sentences
    }
}
