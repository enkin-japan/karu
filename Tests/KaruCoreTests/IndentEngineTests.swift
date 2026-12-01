import AppKit
import Testing
@testable import KaruCore

// MARK: - Single-line Tab insertion

@Test func tabInsertsTwoSpacesAtCaret() {
    let edit = IndentEngine.tab(
        text: "foo",
        selection: NSRange(location: 0, length: 0),
        width: 2,
        usesSpaces: true
    )
    #expect(edit.range == NSRange(location: 0, length: 0))
    #expect(edit.replacement == "  ")
    #expect(edit.selection == NSRange(location: 2, length: 0))
}

@Test func tabInsertsFourSpacesAtCaret() {
    let edit = IndentEngine.tab(
        text: "foo",
        selection: NSRange(location: 3, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.range == NSRange(location: 3, length: 0))
    #expect(edit.replacement == "    ")
    #expect(edit.selection == NSRange(location: 7, length: 0))
}

@Test func tabInsertsTabWhenSpacesDisabled() {
    let edit = IndentEngine.tab(
        text: "foo",
        selection: NSRange(location: 0, length: 0),
        width: 4,
        usesSpaces: false
    )
    #expect(edit.replacement == "\t")
}

// MARK: - Multi-line selection indent / outdent

@Test func tabIndentsEverySelectedLine() {
    let text = "a\nb\nc\n"
    let edit = IndentEngine.tab(
        text: text,
        selection: NSRange(location: 0, length: (text as NSString).length),
        width: 2,
        usesSpaces: true
    )
    #expect(edit.range == NSRange(location: 0, length: 6))
    #expect(edit.replacement == "  a\n  b\n  c\n")
    // Whole block stays selected.
    #expect(edit.selection == NSRange(location: 0, length: (edit.replacement as NSString).length))
}

@Test func tabSkipsBlankLinesInSelection() {
    let text = "a\n\nb"
    let edit = IndentEngine.tab(
        text: text,
        selection: NSRange(location: 0, length: (text as NSString).length),
        width: 2,
        usesSpaces: true
    )
    #expect(edit.replacement == "  a\n\n  b")
}

@Test func shiftTabOutdentsEverySelectedLine() {
    let text = "    a\n    b\n"
    let edit = IndentEngine.shiftTab(
        text: text,
        selection: NSRange(location: 0, length: (text as NSString).length),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "a\nb\n")
}

@Test func shiftTabRemovesLeadingTab() {
    let edit = IndentEngine.shiftTab(
        text: "\tvalue",
        selection: NSRange(location: 0, length: 0),
        width: 4,
        usesSpaces: false
    )
    #expect(edit.replacement == "value")
}

// MARK: - Shift-Tab with insufficient leading whitespace

@Test func shiftTabRemovesOnlyAvailableSpaces() {
    // Line has 2 leading spaces but width is 4: remove only the 2 present.
    let edit = IndentEngine.shiftTab(
        text: "  a",
        selection: NSRange(location: 0, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "a")
}

@Test func shiftTabPerLineRemovesAtMostWidth() {
    // First line has 6 spaces (remove 4), second has 1 (remove 1).
    let text = "      x\n y\n"
    let edit = IndentEngine.shiftTab(
        text: text,
        selection: NSRange(location: 0, length: (text as NSString).length),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "  x\ny\n")
}

// MARK: - Newline auto-indent

@Test func newlineInheritsLeadingWhitespace() {
    let text = "    foo"
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: (text as NSString).length, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "\n    ")
    #expect(edit.selection == NSRange(location: 12, length: 0))
}

@Test func newlineAddsLevelAfterOpenBrace() {
    let text = "  foo {"
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: (text as NSString).length, length: 0),
        width: 2,
        usesSpaces: true
    )
    // Inherit 2 + one extra level of 2.
    #expect(edit.replacement == "\n    ")
}

@Test func newlineAddsLevelAfterColon() {
    let text = "def f():"
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: (text as NSString).length, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "\n    ")
}

@Test func newlineIgnoresTrailingWhitespaceWhenDetectingOpener() {
    let text = "if (x) {   "
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: (text as NSString).length, length: 0),
        width: 2,
        usesSpaces: true
    )
    #expect(edit.replacement == "\n  ")
}

@Test func newlineWithoutOpenerKeepsIndentOnly() {
    let text = "        value"
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: (text as NSString).length, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.replacement == "\n        ")
}

// MARK: - IndentSettings

private func makeIsolatedDefaults() -> UserDefaults {
    TestDefaults.make("IndentSettingsTests-\(UUID().uuidString)")
}

@Test func indentSettingsDefaults() {
    let settings = IndentSettings(defaults: makeIsolatedDefaults())
    #expect(settings.usesSpaces == true)
    #expect(settings.width(for: "swift") == 4)   // fallback
    #expect(settings.width(for: "python") == 4)  // fallback
    #expect(settings.width(for: "html") == 2)    // language default
    #expect(settings.width(for: "HTML") == 2)    // case-insensitive
    #expect(settings.width(for: "json") == 2)
}

@Test func indentSettingsUserDefaultsOverride() {
    let defaults = makeIsolatedDefaults()
    defaults.set(8, forKey: IndentSettings.widthKey(for: "html"))
    defaults.set(3, forKey: IndentSettings.widthKey(for: "swift"))
    defaults.set(false, forKey: IndentSettings.usesSpacesKey)

    let settings = IndentSettings(defaults: defaults)
    #expect(settings.width(for: "html") == 8)    // override beats language default
    #expect(settings.width(for: "swift") == 3)   // override beats fallback
    #expect(settings.width(for: "css") == 2)     // untouched language default
    #expect(settings.usesSpaces == false)
}

// MARK: - Newline between brackets / colon by language (G2)

@Test func newlineBetweenBracesExpandsToThreeLines() {
    let text = "if (x) {}"
    let edit = IndentEngine.newline(
        text: text,
        selection: NSRange(location: 8, length: 0),
        width: 4,
        usesSpaces: true
    )
    #expect(edit.range == NSRange(location: 8, length: 0))
    #expect(edit.replacement == "\n    \n")
    #expect(edit.selection == NSRange(location: 13, length: 0))
}

@MainActor
@Test func newlineAfterColonInMarkdownAddsNoIndent() {
    let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    tv.languageIdentifier = "markdown"
    tv.string = "Steps:"
    tv.setSelectedRange(NSRange(location: 6, length: 0))
    tv.insertNewline(nil)
    #expect(tv.string == "Steps:\n")
}

private func newlineResult(_ marked: String, width: Int = 4, usesSpaces: Bool = true,
                           language: String? = nil) -> String {
    let caret = (marked as NSString).range(of: "|").location
    let text = (marked as NSString).replacingCharacters(in: NSRange(location: caret, length: 1), with: "")
    let edit = IndentEngine.newline(text: text, selection: NSRange(location: caret, length: 0),
                                    width: width, usesSpaces: usesSpaces, languageIdentifier: language)
    let applied = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement) as NSString
    #expect(edit.selection.length == 0)
    return applied.replacingCharacters(in: NSRange(location: edit.selection.location, length: 0), with: "|")
}

@Test func newlineBetweenBracketsExpands() {
    #expect(newlineResult("if (x) {|}") == "if (x) {\n    |\n}")
    #expect(newlineResult("if (x) {|}", usesSpaces: false) == "if (x) {\n\t|\n}")
    #expect(newlineResult("    foo({|})") == "    foo({\n        |\n    })")
    #expect(newlineResult("  x = [|]", width: 2) == "  x = [\n    |\n  ]")
    #expect(newlineResult("f(|)") == "f(\n    |\n)")
    // Whitespace between the opener and the caret still counts as "after {".
    #expect(newlineResult("{  |}") == "{  \n    |\n}")
    // Mismatched closer, nothing after, or a space before the closer: unchanged.
    #expect(newlineResult("{|)") == "{\n    |)")
    #expect(newlineResult("{|") == "{\n    |")
    #expect(newlineResult("{| }") == "{\n    | }")
}

@Test func newlineBetweenBracketsReplacesSelection() {
    let text = "{abc}"
    let edit = IndentEngine.newline(text: text, selection: NSRange(location: 1, length: 3),
                                    width: 4, usesSpaces: true)
    #expect(edit.range == NSRange(location: 1, length: 3))
    #expect(edit.replacement == "\n    \n")
    #expect(edit.selection == NSRange(location: 6, length: 0))
}

@Test func newlineColonRuleByLanguage() {
    #expect(newlineResult("def f():|", language: "python") == "def f():\n    |")
    #expect(newlineResult("Note:|", language: "") == "Note:\n|")
    #expect(newlineResult("Steps:|", language: "markdown") == "Steps:\n|")
    #expect(newlineResult("  Steps:|", language: "markdown") == "  Steps:\n  |")
    #expect(newlineResult("key:|", language: "yaml") == "key:\n    |")
    // No language given (nil): unchanged colon behaviour.
    #expect(newlineResult("x:|") == "x:\n    |")
    // Brackets still indent in prose languages.
    #expect(newlineResult("see (|", language: "markdown") == "see (\n    |")
}

@MainActor
@Test func newlineBetweenBracesInTextViewIsOneUndoStep() throws {
    let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    // A window supplies the undo manager.
    let window = NSWindow(contentRect: tv.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = tv
    tv.allowsUndo = true
    tv.languageIdentifier = "swift"
    tv.string = "if x {}"
    tv.setSelectedRange(NSRange(location: 6, length: 0))
    let undo = try #require(tv.undoManager)
    undo.removeAllActions()
    tv.insertNewline(nil)
    #expect(tv.string == "if x {\n    \n}")
    #expect(tv.selectedRange() == NSRange(location: 11, length: 0))
    tv.breakUndoCoalescing()
    undo.undo()
    #expect(tv.string == "if x {}")
}

/// Plain Text is prose or code not classified yet (an untitled buffer is
/// ranked only after about three lines): Python block openers still indent,
/// prose lines ending in a colon do not.
@Test func newlineColonRuleInPlainTextFollowsPythonBlockKeywords() {
    #expect(newlineResult("def f():|", language: "") == "def f():\n    |")
    #expect(newlineResult("for i in range(3):|", language: "") == "for i in range(3):\n    |")
    #expect(newlineResult("    else:|", language: "") == "    else:\n        |")
    #expect(newlineResult("async def f():|", language: "") == "async def f():\n    |")
    #expect(newlineResult("For example:|", language: "") == "For example:\n|")
    #expect(newlineResult("definition:|", language: "") == "definition:\n|")
    #expect(newlineResult("注意:|", language: "") == "注意:\n|")
    // Markdown never indents after a colon, keyword or not.
    #expect(newlineResult("if x:|", language: "markdown") == "if x:\n|")
}
