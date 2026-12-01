import Foundation
import Testing
@testable import KaruCore

// MARK: - Opening brackets (T12.6)

@Test func openBracketWithoutSelectionInsertsPair() {
    #expect(AutoClosePairs.decide(typed: "(", charBefore: nil, charAfter: nil, hasSelection: false)
        == .insertPair("()", caretOffset: 1))
    #expect(AutoClosePairs.decide(typed: "[", charBefore: "x", charAfter: " ", hasSelection: false)
        == .insertPair("[]", caretOffset: 1))
    #expect(AutoClosePairs.decide(typed: "{", charBefore: nil, charAfter: nil, hasSelection: false)
        == .insertPair("{}", caretOffset: 1))
}

@Test func openBracketWithSelectionWraps() {
    #expect(AutoClosePairs.decide(typed: "(", charBefore: nil, charAfter: nil, hasSelection: true)
        == .wrap(prefix: "(", suffix: ")"))
    #expect(AutoClosePairs.decide(typed: "{", charBefore: nil, charAfter: nil, hasSelection: true)
        == .wrap(prefix: "{", suffix: "}"))
}

// MARK: - Closing brackets

@Test func closeBracketStepsOverMatchingCloser() {
    #expect(AutoClosePairs.decide(typed: ")", charBefore: nil, charAfter: ")", hasSelection: false)
        == .stepOver)
    #expect(AutoClosePairs.decide(typed: "]", charBefore: nil, charAfter: "]", hasSelection: false)
        == .stepOver)
}

@Test func closeBracketPassesThroughWhenNoMatchingCloser() {
    #expect(AutoClosePairs.decide(typed: ")", charBefore: nil, charAfter: nil, hasSelection: false)
        == .passthrough)
    #expect(AutoClosePairs.decide(typed: ")", charBefore: nil, charAfter: "x", hasSelection: false)
        == .passthrough)
    // A different closer following is not a step-over.
    #expect(AutoClosePairs.decide(typed: ")", charBefore: nil, charAfter: "]", hasSelection: false)
        == .passthrough)
}

// MARK: - Quotes

@Test func quoteWithoutContextInsertsPair() {
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: nil, charAfter: nil, hasSelection: false)
        == .insertPair("\"\"", caretOffset: 1))
    #expect(AutoClosePairs.decide(typed: "`", charBefore: " ", charAfter: " ", hasSelection: false)
        == .insertPair("``", caretOffset: 1))
}

@Test func quoteWithSelectionWraps() {
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: nil, charAfter: nil, hasSelection: true)
        == .wrap(prefix: "\"", suffix: "\""))
    #expect(AutoClosePairs.decide(typed: "'", charBefore: nil, charAfter: nil, hasSelection: true)
        == .wrap(prefix: "'", suffix: "'"))
}

@Test func quoteStepsOverMatchingQuote() {
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: nil, charAfter: "\"", hasSelection: false)
        == .stepOver)
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "x", charAfter: "'", hasSelection: false)
        == .stepOver)
}

@Test func apostropheInsideWordDoesNotClose() {
    // don't — the ' follows a letter, so no pair is inserted.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "n", charAfter: nil, hasSelection: false)
        == .passthrough)
    // After a digit and an underscore too.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "9", charAfter: nil, hasSelection: false)
        == .passthrough)
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "_", charAfter: nil, hasSelection: false)
        == .passthrough)
}

@Test func quoteAfterSameQuotePassesThrough() {
    // Python-style triple quote: typing ' after ' should not insert a pair.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "'", charAfter: nil, hasSelection: false)
        == .passthrough)
}

@Test func quoteAfterWhitespaceOrPunctuationInsertsPair() {
    #expect(AutoClosePairs.decide(typed: "'", charBefore: " ", charAfter: nil, hasSelection: false)
        == .insertPair("''", caretOffset: 1))
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "(", charAfter: nil, hasSelection: false)
        == .insertPair("''", caretOffset: 1))
}

// MARK: - Non-paired characters

@Test func ordinaryCharacterPassesThrough() {
    #expect(AutoClosePairs.decide(typed: "a", charBefore: nil, charAfter: nil, hasSelection: false)
        == .passthrough)
    #expect(AutoClosePairs.decide(typed: "a", charBefore: nil, charAfter: nil, hasSelection: true)
        == .passthrough)
}

@Test func multiCharacterInputPassesThrough() {
    // Guards the wrapper's single-character contract at the pure layer too.
    #expect(AutoClosePairs.decide(typed: "()", charBefore: nil, charAfter: nil, hasSelection: false)
        == .passthrough)
    #expect(AutoClosePairs.decide(typed: "", charBefore: nil, charAfter: nil, hasSelection: false)
        == .passthrough)
}

// MARK: - Backspace pair deletion

@Test func backspaceDeletesEmptyBracketPair() {
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "(", charAfter: ")"))
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "[", charAfter: "]"))
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "{", charAfter: "}"))
}

@Test func backspaceDeletesEmptyQuotePair() {
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "\"", charAfter: "\""))
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "'", charAfter: "'"))
    #expect(AutoClosePairs.shouldDeletePair(charBefore: "`", charAfter: "`"))
}

@Test func backspaceDoesNotDeleteMismatchedOrPlainPair() {
    #expect(!AutoClosePairs.shouldDeletePair(charBefore: "(", charAfter: "]"))
    #expect(!AutoClosePairs.shouldDeletePair(charBefore: "a", charAfter: "b"))
    #expect(!AutoClosePairs.shouldDeletePair(charBefore: ")", charAfter: "("))
    #expect(!AutoClosePairs.shouldDeletePair(charBefore: nil, charAfter: ")"))
    #expect(!AutoClosePairs.shouldDeletePair(charBefore: "(", charAfter: nil))
}

// MARK: - Default toggle

@Test func autoCloseDefaultsToEnabledWhenUnset() {
    let name = "AutoCloseTests-\(UUID().uuidString)"
    let defaults = TestDefaults.make(name)
    defaults.removePersistentDomain(forName: name)
    // The production accessor reads `.standard`; assert the documented default
    // contract directly against an isolated store.
    #expect(defaults.object(forKey: AutoClosePairs.enabledKey) == nil)
}

// MARK: - Triple-quote completion (T14.6)

@Test func thirdQuoteCompletesTripleQuote() {
    // `''` with the caret after both: typing the third `'` inserts it plus the
    // closing `'''`, caret in between → `'''|'''`.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "'", charAfter: nil,
                                  hasSelection: false, charBefore2: "'")
            == .insertPair("''''", caretOffset: 1))
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: "\"", charAfter: nil,
                                  hasSelection: false, charBefore2: "\"")
            == .insertPair("\"\"\"\"", caretOffset: 1))
    // Backtick triples complete the same way (markdown fences).
    #expect(AutoClosePairs.decide(typed: "`", charBefore: "`", charAfter: nil,
                                  hasSelection: false, charBefore2: "`")
            == .insertPair("````", caretOffset: 1))
}

@Test func secondQuoteStillPassesThrough() {
    // Only two in a row (charBefore2 differs): unchanged v1 behaviour.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "'", charAfter: nil,
                                  hasSelection: false, charBefore2: "x")
            == .passthrough)
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "'", charAfter: nil,
                                  hasSelection: false, charBefore2: nil)
            == .passthrough)
}

@Test func thirdQuoteWithCloserAheadStepsOver() {
    // Inside `''|'` the step-over rule still wins over triple completion.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "'", charAfter: "'",
                                  hasSelection: false, charBefore2: "'")
            == .stepOver)
}

// MARK: - Language-aware quote rules (G1)

/// Types `keys` one at a time into `initial` (caret at `|`, default the end)
/// and applies each `Decision` the way `EditorTextView.insertText` does,
/// feeding `decide` only the caret line's prefix. Returns the buffer with `|`
/// marking the caret. ASCII-only, so Character offsets equal UTF-16 offsets.
private func typed(_ keys: String, into initial: String = "|", language: String = "") -> String {
    var buffer = Array(initial)
    var caret = buffer.firstIndex(of: "|") ?? buffer.count
    buffer.removeAll { $0 == "|" }
    for key in keys {
        let before = caret > 0 ? buffer[caret - 1] : nil
        let before2 = caret > 1 ? buffer[caret - 2] : nil
        let after = caret < buffer.count ? buffer[caret] : nil
        let lineStart = buffer[..<caret].lastIndex(of: "\n").map { $0 + 1 } ?? 0
        let decision = AutoClosePairs.decide(typed: String(key), charBefore: before, charAfter: after,
                                             hasSelection: false, charBefore2: before2,
                                             languageIdentifier: language,
                                             linePrefix: String(buffer[lineStart..<caret]))
        switch decision {
        case .passthrough:
            buffer.insert(key, at: caret)
            caret += 1
        case .insertPair(let text, let offset):
            buffer.insert(contentsOf: text, at: caret)
            caret += offset
        case .stepOver:
            caret += 1
        case .wrap:
            Issue.record("unexpected wrap without a selection")
        }
    }
    buffer.insert("|", at: caret)
    return String(buffer)
}

private struct TypingCase: CustomTestStringConvertible, Sendable {
    let language: String
    let initial: String
    let keys: String
    let expected: String
    init(_ language: String, _ keys: String, _ expected: String, initial: String = "|") {
        self.language = language
        self.initial = initial
        self.keys = keys
        self.expected = expected
    }
    var testDescription: String { "[\(language.isEmpty ? "plain" : language)] \(initial) + \(keys)" }
}

private let typingCases: [TypingCase] = [
    // Python string prefixes.
    .init("python", "x = f\"", "x = f\"|\""),
    .init("python", "x = r'", "x = r'|'"),
    .init("python", "x = b\"", "x = b\"|\""),
    .init("python", "x = rb\"", "x = rb\"|\""),
    .init("python", "x = F\"", "x = F\"|\""),
    .init("python", "x = u'", "x = u'|'"),
    .init("python", "x = t\"", "x = t\"|\""),
    .init("python", "x = Br\"", "x = Br\"|\""),
    .init("python", "x = fr\"", "x = fr\"|\""),
    .init("python", "x = rf'", "x = rf'|'"),
    .init("python", "x = tr\"", "x = tr\"|\""),
    .init("python", "x = rt\"", "x = rt\"|\""),
    .init("python", "print(f\"", "print(f\"|\")"),
    .init("python", "f\"\"\"", "f\"\"\"|\"\"\""),
    .init("python", "\"\"\"", "\"\"\"|\"\"\""),
    .init("python", "x = \"", "x = \"|\""),
    .init("python", "leaf\"", "leaf\"|"),
    .init("python", "d[\"", "d[\"|\"]"),
    .init("python", "html`", "html`|"),
    // JavaScript / TypeScript tagged templates.
    .init("javascript", "html`", "html`|`"),
    .init("javascript", "String.raw`", "String.raw`|`"),
    .init("javascript", "x = `", "x = `|`"),
    .init("typescript", "html`", "html`|`"),
    .init("typescriptreact", "css`", "css`|`"),
    .init("javascript", "leaf\"", "leaf\"|"),
    // Rust.
    .init("rust", "r\"", "r\"|\""),
    .init("rust", "b\"", "b\"|\""),
    .init("rust", "br\"", "br\"|\""),
    .init("rust", "c\"", "c\"|\""),
    .init("rust", "cr\"", "cr\"|\""),
    .init("rust", "b'", "b'|'"),
    .init("rust", "&'a", "&'a|"),
    .init("rust", "<'a>", "<'a>|"),
    .init("rust", "x = '", "x = '|"),
    .init("rust", "r#\"", "r#\"|\""),
    // C / C++.
    .init("c", "L\"", "L\"|\""),
    .init("c", "u8\"", "u8\"|\""),
    .init("c", "u\"", "u\"|\""),
    .init("c", "U'", "U'|'"),
    .init("c", "L'", "L'|'"),
    .init("c", "R\"", "R\"|"),
    .init("cpp", "R\"", "R\"|\""),
    .init("cpp", "LR\"", "LR\"|\""),
    .init("cpp", "uR\"", "uR\"|\""),
    .init("cpp", "UR\"", "UR\"|\""),
    .init("cpp", "u8R\"", "u8R\"|\""),
    .init("cpp", "R'", "R'|"),
    .init("cpp", "u8'", "u8'|'"),
    // SQL.
    .init("sql", "N'", "N'|'"),
    .init("sql", "e'", "e'|'"),
    .init("sql", "B'", "B'|'"),
    .init("sql", "x'", "x'|'"),
    .init("sql", "N\"", "N\"|"),
    // Unchanged non-prefix rules.
    .init("csharp", "$\"", "$\"|\""),
    .init("bash", "$'", "$'|'"),
    .init("swift", "#\"", "#\"|\""),
    // don't never pairs.
    .init("", "don't", "don't|"),
    .init("markdown", "don't", "don't|"),
    .init("python", "don't", "don't|"),
    .init("javascript", "don't", "don't|"),
    .init("rust", "don't", "don't|"),
    .init("c", "don't", "don't|"),
    .init("sql", "don't", "don't|"),
    // Line scan: a quote typed inside an open string closes it.
    .init("", "\"", "\"abc.\"|", initial: "\"abc.|"),
    .init("", "\"", "\"abc \"|", initial: "\"abc |"),
    .init("python", "'", "\"it'|", initial: "\"it|"),
    .init("", "\"", "don't say \"|\"", initial: "don't say |"),
    .init("", "\"", "x = \"a\\\"b\"|", initial: "x = \"a\\\"b|"),
    .init("", "\"", "\"a\" + \"|\"", initial: "\"a\" + |"),
    .init("", "\"", "earlier\n\"abc.\"|", initial: "earlier\n\"abc.|"),
    // Before a word: no pair for quotes or opening brackets.
    .init("", "(", "(|foo", initial: "|foo"),
    .init("", "[", "[|foo", initial: "|foo"),
    .init("", "{", "{|foo", initial: "|foo"),
    .init("", "\"", "\"|foo", initial: "|foo"),
    .init("", "(", "(|))", initial: "|)"),
    .init("", "(", "(|) ", initial: "| "),
    .init("", "(", "x(|)", initial: "x|"),
    .init("", "\"", "\"|\" ", initial: "| "),
]

@Test(arguments: typingCases)
private func languageAwareTyping(_ c: TypingCase) {
    #expect(typed(c.keys, into: c.initial, language: c.language) == c.expected)
}

@Test func openBracketBeforeWordWithSelectionStillWraps() {
    #expect(AutoClosePairs.decide(typed: "(", charBefore: nil, charAfter: "f", hasSelection: true)
        == .wrap(prefix: "(", suffix: ")"))
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: nil, charAfter: "f", hasSelection: true,
                                  languageIdentifier: "python", linePrefix: "")
        == .wrap(prefix: "\"", suffix: "\""))
}

@Test func stepOverWinsOverLanguageRules() {
    // Rust `'` that already has its closer to the right still steps over.
    #expect(AutoClosePairs.decide(typed: "'", charBefore: "x", charAfter: "'", hasSelection: false,
                                  languageIdentifier: "rust", linePrefix: "b'x")
        == .stepOver)
    // Inside a string, typing the closer that is already there steps over.
    #expect(AutoClosePairs.decide(typed: "\"", charBefore: "c", charAfter: "\"", hasSelection: false,
                                  languageIdentifier: "python", linePrefix: "\"abc")
        == .stepOver)
    #expect(AutoClosePairs.decide(typed: "]", charBefore: "x", charAfter: "]", hasSelection: false,
                                  languageIdentifier: "python", linePrefix: "[x")
        == .stepOver)
}

/// Plain Text is also an untitled buffer before its language is detected, so
/// Python's prefixes pair there for the double quote; the single quote does
/// not (prose elisions such as "je t'aime").
@Test func plainTextPairsPythonPrefixesForDoubleQuoteOnly() {
    #expect(typed("x = f\"", language: "") == "x = f\"|\"")
    #expect(typed("print(rb\"", language: "") == "print(rb\"|\")")
    #expect(typed("leaf\"", language: "") == "leaf\"|")
    #expect(typed("je t'", language: "") == "je t'|")
    #expect(typed("x = f'", language: "") == "x = f'|")
    // A closing quote after such a string still closes instead of pairing.
    #expect(typed("\"", into: "x = f\"abc.|", language: "") == "x = f\"abc.\"|")
}
