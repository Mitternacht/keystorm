import Foundation

/// Whether an insertion needs a space in front so it does not run into the word before the caret:
/// two dictations in a row become "one. Two", not "one.Two". Pure, so tests need no field.
enum DictationSpacing {
    /// Characters after which a new word follows with a space: letters, digits and closing punctuation.
    private static let closingPunctuation: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "…", "”", "’", "»", "%"]
    /// Text that starts with one of these attaches to what is before it.
    private static let attachingStarts: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "…", "”", "’", "»", "%"]

    /// `previous` is the character just before the caret (or the selection being replaced), nil when unknown or
    /// at the start of the field.
    static func needsLeadingSpace(before text: String, after previous: Character?) -> Bool {
        guard let previous, let first = text.first else { return false }
        guard previous.isLetter || previous.isNumber || closingPunctuation.contains(previous) else { return false }
        // Chinese, Japanese and Korean text runs on without spaces between words.
        guard !isSpacelessScript(previous), !isSpacelessScript(first) else { return false }
        return !first.isWhitespace && !attachingStarts.contains(first)
    }

    /// Han, kana and Hangul, plus their full-width punctuation block. A closing “ is left alone on purpose: it
    /// opens a quote in English and closes one in German, and one character cannot tell which.
    private static func isSpacelessScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        if scalar.properties.isIdeographic { return true }
        switch scalar.value {
        case 0x3000...0x30FF, 0x31F0...0x31FF, 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    static func spaced(_ text: String, after previous: Character?) -> String {
        needsLeadingSpace(before: text, after: previous) ? " " + text : text
    }

    /// The character before `selection` in `text`, counted in UTF-16 like Accessibility ranges.
    static func character(before selection: NSRange, in text: String) -> Character? {
        let utf16 = text.utf16
        guard selection.location != NSNotFound, selection.location > 0, selection.location <= utf16.count,
              let end = utf16.index(utf16.startIndex, offsetBy: selection.location, limitedBy: utf16.endIndex),
              let boundary = end.samePosition(in: text), boundary > text.startIndex else { return nil }
        return text[text.index(before: boundary)]
    }
}
