import Foundation

struct ProofreadSentence: Equatable {
    let text: String
    let offset: Int
    let context: String
    static let terminators = CharacterSet(charactersIn: "。！？!?\n\r")
    static func slice(_ prefix: String, offset: Int) -> Self? {
        // A bounded read may start in the middle of a grapheme. Never offer that boundary for editing.
        let safe = offset > 0 ? String(prefix.dropFirst()) : prefix
        let clipped = String(safe.suffix(160))
        guard let last = clipped.last, !last.isNewline else { return nil }
        let split = clipped.dropLast().lastIndex { $0.unicodeScalars.contains(where: terminators.contains) }
        guard split != nil || offset == 0 && safe.count <= 160 else { return nil }
        let begin = split.map { clipped.index(after: $0) } ?? clipped.startIndex
        let sentence = String(clipped[begin...])
        guard sentence.contains(where: ProofreadTokenizer.isHan) else { return nil }
        let previous = clipped[..<begin].dropLast().split { $0.unicodeScalars.contains(where: terminators.contains) }.last
        return Self(text: sentence, offset: offset + prefix.utf16.count - sentence.utf16.count,
                    context: previous.map { String($0.suffix(max(0, 160 - sentence.count))) } ?? "")
    }
}
