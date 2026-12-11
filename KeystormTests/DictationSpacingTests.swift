import Foundation
import Testing
@testable import Keystorm

struct DictationSpacingTests {
    @Test(arguments: [
        ("one.", "Two", "one. Two"),
        ("word", "next", "word next"),
        ("42", "items", "42 items"),
        ("Hallo,", "Welt", "Hallo, Welt"),
        ("end)", "(see below)", "end) (see below)"),
    ])
    func `A new word after text gets one space`(before: String, text: String, joined: String) {
        #expect(before + DictationSpacing.spaced(text, after: before.last) == joined)
    }

    @Test(arguments: [
        ("", "Start"),        // start of the field
        ("one ", "Two"),      // already a space
        ("line\n", "Two"),    // a new line
        ("(", "aside"),       // an opening bracket
        ("„", "Zitat"),       // an opening quote
        ("word", ", more"),   // the dictation attaches with punctuation
        ("word", " spaced"),  // the dictation brings its own space
        ("東京", "大阪"),       // Chinese and Japanese run on without spaces
        ("です。", "次"),
        ("안녕", "하세요"),     // Hangul
    ])
    func `No space where none belongs`(before: String, text: String) {
        #expect(DictationSpacing.spaced(text, after: before.last) == text)
    }

    @Test func `The character before the caret counts in UTF-16`() {
        let text = "Grüße 👋x"
        #expect(DictationSpacing.character(before: NSRange(location: 0, length: 0), in: text) == nil)
        #expect(DictationSpacing.character(before: NSRange(location: 5, length: 0), in: text) == "e")
        // The emoji is two UTF-16 units; a caret after it sees the emoji, one inside it sees nothing.
        #expect(DictationSpacing.character(before: NSRange(location: 8, length: 0), in: text) == "👋")
        #expect(DictationSpacing.character(before: NSRange(location: 7, length: 0), in: text) == nil)
        #expect(DictationSpacing.character(before: NSRange(location: 99, length: 0), in: text) == nil)
        #expect(DictationSpacing.character(before: NSRange(location: NSNotFound, length: 0), in: text) == nil)
    }
}
