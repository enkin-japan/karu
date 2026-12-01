import Foundation

/// Pure decision logic for auto-closing brackets / quotes and wrapping a
/// selection (T12.6).
///
/// Everything here is NSTextView-independent so it can be unit-tested directly:
/// `EditorTextView` is a thin wrapper that feeds the surrounding characters in
/// and applies the returned `Decision` through the undo-aware mutation path.
/// The input-method guard (never interfere while composing CJK text) lives in
/// the wrapper, not here — this layer only ever sees committed, single
/// characters.
///
/// Following the project's "no resident data structures" rule, the pair tables
/// are tiny static constants and every entry point is a pure function.
public enum AutoClosePairs {
    /// UserDefaults key backing the on/off toggle. Defaults to **on** when unset.
    public static let enabledKey = "editor.autoClosePairs"

    /// Whether auto-closing is enabled by default (reads UserDefaults, defaults
    /// to `true` when unset). Mirrors `IndentRainbow.defaultEnabled`.
    public static var defaultEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) != nil {
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        return true
    }

    /// Bracket pairs: opener → matching closer.
    public static let openToClose: [Character: Character] = [
        "(": ")",
        "[": "]",
        "{": "}",
    ]

    /// The closing bracket characters (the values of `openToClose`).
    public static let closers: Set<Character> = [")", "]", "}"]

    /// Symmetric quote characters (open == close).
    public static let quotes: Set<Character> = ["\"", "'", "`"]

    /// The action `EditorTextView` should take for a single typed character.
    public enum Decision: Equatable {
        /// Insert `text` at the caret, then place the caret `caretOffset` UTF-16
        /// units into it (e.g. `("()", caretOffset: 1)` leaves the caret between
        /// the parentheses).
        case insertPair(String, caretOffset: Int)
        /// The typed character already sits to the right of the caret — advance
        /// over it without inserting anything.
        case stepOver
        /// A selection is active: surround it with `prefix` / `suffix`.
        case wrap(prefix: String, suffix: String)
        /// Not an auto-close situation — insert the character normally.
        case passthrough
    }

    /// Decides what to do when `typed` (expected to be a single character) is
    /// entered, given the characters immediately before / after the caret (or the
    /// selection) and whether a selection is active.
    ///
    /// - Open bracket: selection → `wrap`; a word character right after the
    ///   caret → `passthrough` (typing `(` before `foo` gives `(foo`); otherwise
    ///   `insertPair` with the caret centred.
    /// - Close bracket: the same closer already follows the caret → `stepOver`;
    ///   otherwise `passthrough`.
    /// - Quote, first match wins:
    ///   1. selection → `wrap`; the same quote already follows → `stepOver`; the
    ///      *third* consecutive quote completes a triple-quote opener (Python
    ///      `"""` / `'''`, markdown ``` ``` ```) by inserting the closing triple.
    ///   2. Rust `'` → `passthrough` (lifetimes `&'a`), except after the byte
    ///      prefix `b`.
    ///   3. The caret sits inside a string on its line (`linePrefix` scan) →
    ///      `passthrough`, so the quote closes the string instead of pairing.
    ///   4. A word character follows → `passthrough`.
    ///   5. The whole word before the quote is a string prefix of the language
    ///      (`f"`, `b'`, `` html` ``…) → `insertPair`.
    ///   6. The character before is a word character or the same quote (so
    ///      `don't` doesn't auto-close) → `passthrough`; otherwise `insertPair`.
    ///
    /// `languageIdentifier` is the app's id (`SupportedLanguage`, `""` = plain
    /// text). `linePrefix` is the caret line's text before the caret — never
    /// more than that line, so a keystroke never scans the document; `nil`
    /// skips the line scan and takes the word before from `charBefore` alone.
    public static func decide(typed: String,
                              charBefore: Character?,
                              charAfter: Character?,
                              hasSelection: Bool,
                              charBefore2: Character? = nil,
                              languageIdentifier: String = "",
                              linePrefix: String? = nil) -> Decision {
        guard typed.count == 1, let ch = typed.first else { return .passthrough }

        // Opening bracket.
        if let close = openToClose[ch] {
            if hasSelection {
                return .wrap(prefix: String(ch), suffix: String(close))
            }
            // Bracketing an existing word by hand: don't strand a closer before it.
            if let after = charAfter, isWordCharacter(after) { return .passthrough }
            return .insertPair(String(ch) + String(close), caretOffset: 1)
        }

        // Closing bracket.
        if closers.contains(ch) {
            return charAfter == ch ? .stepOver : .passthrough
        }

        // Quote (symmetric).
        if quotes.contains(ch) {
            if hasSelection {
                return .wrap(prefix: String(ch), suffix: String(ch))
            }
            if charAfter == ch { return .stepOver }
            // Third consecutive quote completes a triple-quote opener (Python
            // """ / ''', and ``` fences by the same rule): typing the third
            // one inserts it *plus* the closing triple, caret in between.
            if let before = charBefore, before == ch, charBefore2 == ch {
                return .insertPair(String(repeating: ch, count: 4), caretOffset: 1)
            }

            let language = languageIdentifier.lowercased()
            let word: Substring
            if let linePrefix {
                word = trailingWord(of: linePrefix)
            } else if let before = charBefore, isWordCharacter(before) {
                word = Substring(String(before))
            } else {
                word = ""
            }

            // Rust `'` is mostly a lifetime / char-literal marker; only the
            // byte literal `b'` gets a pair.
            if language == "rust", ch == "'", word != "b" { return .passthrough }

            if let linePrefix, isInsideString(linePrefix, language: language) {
                return .passthrough
            }
            if let after = charAfter, isWordCharacter(after) { return .passthrough }
            if !word.isEmpty, isStringPrefix(word, quote: ch, language: language) {
                return .insertPair(String(ch) + String(ch), caretOffset: 1)
            }
            if let before = charBefore, isWordCharacter(before) || before == ch {
                return .passthrough
            }
            return .insertPair(String(ch) + String(ch), caretOffset: 1)
        }

        return .passthrough
    }

    /// The contiguous run of word characters at the end of `text`.
    static func trailingWord(of text: String) -> Substring {
        var start = text.endIndex
        while start > text.startIndex {
            let previous = text.index(before: start)
            guard isWordCharacter(text[previous]) else { break }
            start = previous
        }
        return text[start...]
    }

    /// Whether `linePrefix` ends inside an unterminated `"` / `'` / `` ` ``
    /// string. Single line only; backslash escapes honoured. A quote opens a
    /// string only after a non-word character or a whole-word string prefix,
    /// so the apostrophe in `don't` never counts. Rust `'` is not tracked
    /// (lifetimes would otherwise read as open strings).
    static func isInsideString(_ linePrefix: String, language: String) -> Bool {
        var open: Character?
        var escaped = false
        var wordStart: String.Index?
        var index = linePrefix.startIndex
        while index < linePrefix.endIndex {
            let c = linePrefix[index]
            defer { index = linePrefix.index(after: index) }
            if let quote = open {
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == quote {
                    open = nil
                }
                continue
            }
            if isWordCharacter(c) {
                if wordStart == nil { wordStart = index }
                continue
            }
            if quotes.contains(c), !(language == "rust" && c == "'") {
                if let start = wordStart {
                    if isStringPrefix(linePrefix[start..<index], quote: c, language: language) {
                        open = c
                    }
                } else {
                    open = c
                }
            }
            wordStart = nil
        }
        return open != nil
    }

    /// Whether `word` (a whole word) is a string-literal prefix for `quote` in
    /// `language` (lower-cased app identifier).
    static func isStringPrefix(_ word: Substring, quote: Character, language: String) -> Bool {
        switch language {
        case "python":
            guard quote != "`" else { return false }
            return pythonPrefixes.contains(word.lowercased())
        case "javascript", "typescript", "typescriptreact":
            // Tagged template: any identifier before a backtick.
            return quote == "`"
        case "rust":
            if quote == "\"" { return rustStringPrefixes.contains(String(word)) }
            return quote == "'" && word == "b"
        case "c", "cpp":
            guard quote != "`" else { return false }
            if cPrefixes.contains(String(word)) { return true }
            return language == "cpp" && quote == "\"" && cppRawPrefixes.contains(String(word))
        case "sql":
            return quote == "'" && sqlPrefixes.contains(word.lowercased())
        case "":
            // Plain Text is also what an untitled buffer is until the app has
            // seen enough of it to name a language (about three lines), so a
            // quick script's first `f"` must pair too. Double quote only: in
            // prose `t'` and `b'` are elisions ("je t'aime"), not prefixes.
            return quote == "\"" && pythonPrefixes.contains(word.lowercased())
        default:
            return false
        }
    }

    private static let pythonPrefixes: Set<String> = ["r", "u", "b", "f", "t", "br", "rb", "fr", "rf", "tr", "rt"]
    private static let rustStringPrefixes: Set<String> = ["r", "b", "br", "c", "cr"]
    private static let cPrefixes: Set<String> = ["L", "u", "U", "u8"]
    private static let cppRawPrefixes: Set<String> = ["R", "LR", "uR", "UR", "u8R"]
    private static let sqlPrefixes: Set<String> = ["n", "e", "b", "x"]

    /// Whether a backspace should delete *two* characters because the caret sits
    /// inside an empty auto-inserted pair (e.g. `(|)`, `[|]`, `"|"`).
    public static func shouldDeletePair(charBefore: Character?, charAfter: Character?) -> Bool {
        guard let before = charBefore, let after = charAfter else { return false }
        if let close = openToClose[before], close == after { return true }
        if quotes.contains(before), before == after { return true }
        return false
    }

    /// A "word" character for the词内-apostrophe rule: letters, digits, and the
    /// underscore. Uses Unicode-aware `Character` predicates so accented letters
    /// (e.g. `naïve'`) also suppress the quote pair.
    static func isWordCharacter(_ c: Character) -> Bool {
        c == "_" || c.isLetter || c.isNumber
    }
}
