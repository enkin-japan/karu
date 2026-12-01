import AppKit
import Testing
@testable import KaruCore

/// Regression tests for the "tiny font after typing `[]` at the start of an
/// empty document" bug: the auto-close insert paths used a plain-string
/// `replaceCharacters`, which has no preceding character to inherit attributes
/// from at offset 0, so the pair (and everything typed after it) fell back to
/// the layout manager's small default font. The fix inserts attributed text
/// carrying `typingAttributes`.
@MainActor
struct AutoClosePairsAttributeTests {

    private func makeTextView() -> EditorTextView {
        let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        tv.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.autoClosePairsEnabled = true
        return tv
    }

    @Test func insertPairAtEmptyDocumentStartKeepsEditorFont() {
        let tv = makeTextView()
        tv.insertText("[", replacementRange: NSRange(location: 0, length: 0))
        #expect(tv.string == "[]")
        let font = tv.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == 13)
    }

    @Test func wrapSelectionKeepsEditorFont() {
        let tv = makeTextView()
        tv.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
        tv.setSelectedRange(NSRange(location: 0, length: 3))
        tv.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.string == "(abc)")
        let font = tv.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == 13)
    }

    /// The text view passes its language and the caret line's prefix to
    /// `decide` (G1): Python `f"` pairs, Rust lifetimes don't, and a quote
    /// typed inside an open string on a later line closes it.
    @Test func insertTextFeedsLanguageAndLinePrefix() {
        let tv = makeTextView()
        tv.languageIdentifier = "python"
        tv.string = "x = 1\ny = f"
        tv.setSelectedRange(NSRange(location: 11, length: 0))
        tv.insertText("\"", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.string == "x = 1\ny = f\"\"")
        #expect(tv.selectedRange() == NSRange(location: 12, length: 0))

        tv.languageIdentifier = "rust"
        tv.string = "fn f(x: &"
        tv.setSelectedRange(NSRange(location: 9, length: 0))
        tv.insertText("'", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.string == "fn f(x: &'")

        tv.languageIdentifier = ""
        tv.string = "a\n\"abc."
        tv.setSelectedRange(NSRange(location: 7, length: 0))
        tv.insertText("\"", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.string == "a\n\"abc.\"")
    }

    /// Past `linePrefixLimit` the line is not scanned: the decision falls back
    /// to the adjacent characters, so a prefix quote still pairs.
    @Test func longLinesAreNotScanned() {
        let tv = makeTextView()
        tv.languageIdentifier = "python"
        let filler = String(repeating: "a ", count: EditorTextView.linePrefixLimit)
        tv.string = filler + "f"
        let end = (tv.string as NSString).length
        tv.setSelectedRange(NSRange(location: end, length: 0))
        tv.insertText("\"", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(tv.string == filler + "f\"\"")
        #expect(tv.selectedRange() == NSRange(location: end + 1, length: 0))
    }
}
