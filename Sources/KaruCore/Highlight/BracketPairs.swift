import Foundation

/// Bracket pair colours (H3): `(` `)` `[` `]` `{` `}` in code are coloured by
/// nesting depth, cycling through `colorCount` colours; a closer met at depth
/// 0 is the excess-closer colour, drawn bold.
///
/// **What counts.** A bracket inside a *code* segment as the lexical layer
/// sees it — the generic scanner's `.code` runs, `PythonTokenizer`'s code and
/// f-string field expressions — of a language whose switch is on
/// (`LanguageDefinition.bracketPairColours`; in an embedded body the child's
/// switch decides). Strings, comments, atoms (regex literals, character
/// literals, JSX tags and text), line-block bodies and interpolation
/// delimiters never count. One counter per document; a single depth, not a
/// stack, so `(]` is not diagnosed and unclosed openers are not marked.
///
/// **Depth source** (ARCHITECTURE.md §3, viewport-only): the depth reached
/// at each lexical checkpoint is stored with its state
/// (`LexicalScanState.bracketDepth`, `PythonTokenizer.State.bracketDepth`);
/// the highlighter's walk counts while it advances (`advance`), so a band
/// resumes with the depth at its start and colours only its own brackets
/// (`tokens`). Nothing per character or per line is kept: bracket tokens are
/// transient like every other token.
public enum BracketPairs {
    /// UserDefaults key of the Settings › Editing toggle.
    public static let enabledKey = "editor.bracketPairColours"

    /// Posted by an `EditorTextView` (the object) when its
    /// `bracketPairColoursEnabled` changes; its highlighter repaints.
    public static let didChangeNotification = Notification.Name("KaruBracketPairColoursDidChange")

    /// Whether bracket pair colours are on (reads UserDefaults, `true` when unset).
    public static var defaultEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) != nil {
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        return true
    }

    /// Number of depth colours cycled through (the indent rainbow's palette).
    public static let colorCount = 5

    /// Languages whose host text is prose or markup, where brackets are not
    /// coloured (their embedded code — HTML `<script>` / `<style>`, Markdown
    /// fences — follows the child's switch).
    ///
    /// Bash is off as well: the `)` that ends a `case` pattern (`a|b)`) has
    /// no opener, so with a single counter it would be an excess closer
    /// when at depth 0 and would close the wrong bracket anywhere else,
    /// shifting every colour after it.
    static let uncolouredLanguages: Set<String> = ["markdown", "html", "xml", "bash"]

    /// Whether brackets of the language `identifier` are coloured. Decided by
    /// identifier, so an embedded child's switch is known without building
    /// its definition.
    public static func colours(languageIdentifier identifier: String) -> Bool {
        !uncolouredLanguages.contains(identifier)
    }

    /// Receives a counted bracket: its offset and colour slot (`step`).
    typealias Sink = (_ offset: Int, _ slot: Int) -> Void

    // `(` `)` 0x28 0x29 (below 64); `[` `]` `{` `}` 0x5B 0x5D 0x7B 0x7D.
    private static let lowMask: UInt64 = 1 << 40 | 1 << 41
    private static let highMask: UInt64 = 1 << (91 - 64) | 1 << (93 - 64) | 1 << (123 - 64) | 1 << (125 - 64)

    /// `u` is one of `( ) [ ] { }`.
    @inline(__always)
    static func isBracket(_ u: unichar) -> Bool {
        u < 64 ? (lowMask >> UInt64(u)) & 1 != 0 : u < 128 && (highMask >> UInt64(u - 64)) & 1 != 0
    }

    /// Applies the bracket `u` to `depth` and returns its colour slot: for
    /// an opener `depth mod colorCount` before it, for a closer the slot of
    /// the opener it closes (so a pair shares a colour), or -1 for a closer
    /// at depth 0, which leaves the depth at 0 (an excess closer).
    @inline(__always)
    static func step(_ u: unichar, depth: inout Int32) -> Int {
        if u == 40 || u == 91 || u == 123 {
            let slot = Int(depth % Int32(colorCount))
            if depth < Int32.max { depth += 1 }
            return slot
        }
        guard depth > 0 else { return -1 }
        depth -= 1
        return Int(depth % Int32(colorCount))
    }

    /// The token kind of colour slot `slot` (`step`).
    static func kind(slot: Int) -> TokenKind {
        switch slot {
        case 0: return .bracket0
        case 1: return .bracket1
        case 2: return .bracket2
        case 3: return .bracket3
        case 4: return .bracket4
        default: return .bracketUnmatched
        }
    }

    /// Per ASCII unit: +1 for an opener, -1 for a closer, 0 otherwise.
    private static let deltas: UnsafeMutablePointer<Int8> = {
        let table = UnsafeMutablePointer<Int8>.allocate(capacity: 128)
        table.initialize(repeating: 0, count: 128)
        for u in [40, 91, 123] { table[u] = 1 }
        for u in [41, 93, 125] { table[u] = -1 }
        return table
    }()

    /// Counts the brackets of `text[from, to)` (all of it code) into
    /// `depth`, reporting each to `sink` when given. Without a sink the loop
    /// reads the units through a stack buffer and a lookup table, with no
    /// calls per unit, so it stays cheap in a debug build too (the walk runs
    /// it over every code unit of the document).
    static func count(in text: NSString, from: Int, to: Int, depth: inout Int32, sink: Sink? = nil) {
        guard to > from else { return }
        if let sink {
            for i in from..<to {
                let u = text.character(at: i)
                guard isBracket(u) else { continue }
                let slot = step(u, depth: &depth)
                sink(i, slot)
            }
            return
        }
        let table = deltas
        var d = depth
        if to - from <= 32 {
            var i = from
            while i < to {
                let u = text.character(at: i)
                if u < 128 {
                    let v = table[Int(u)]
                    if v > 0 {
                        if d < Int32.max { d &+= 1 }
                    } else if v < 0, d > 0 {
                        d &-= 1
                    }
                }
                i &+= 1
            }
            depth = d
            return
        }
        let chunk = 2_048
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: chunk) { buffer in
            guard let base = buffer.baseAddress else { return }
            var start = from
            while start < to {
                let n = min(chunk, to - start)
                text.getCharacters(base, range: NSRange(location: start, length: n))
                var k = 0
                while k < n {
                    let u = base[k]
                    if u < 128 {
                        let v = table[Int(u)]
                        if v > 0 {
                            if d < Int32.max { d &+= 1 }
                        } else if v < 0, d > 0 {
                            d &-= 1
                        }
                    }
                    k &+= 1
                }
                start &+= n
            }
        }
        depth = d
    }

    // MARK: - Generic scanner

    /// Which languages of a document count brackets (`colours`): the host's
    /// switch and each embedded language's, by embed index − 1.
    public struct Counting: Sendable, Equatable {
        let host: Bool
        let embeds: [Bool]

        public init(_ definition: LanguageDefinition) {
            host = definition.bracketPairColours
            embeds = definition.lexicalProfile?.embeds.map { BracketPairs.colours(languageIdentifier: $0.identifier) }
                ?? []
        }

        /// Some language of the document counts.
        var isActive: Bool { host || embeds.contains(true) }

        /// Language `language` (0 for the host, else embed index + 1) counts.
        @inline(__always)
        func counts(_ language: Int) -> Bool {
            language == 0 ? host : language <= embeds.count && embeds[language - 1]
        }
    }

    /// `scanner.advance` over `[from, to)`, also counting the brackets of the
    /// code runs of counting languages into `state.bracketDepth`. A document
    /// where nothing counts advances plainly.
    static func advance(_ scanner: LexicalScanner, in text: NSString, from: Int, to: Int,
                        state: inout LexicalScanState, counting: Counting) {
        guard counting.isActive else {
            scanner.advance(text, from: from, to: to, state: &state)
            return
        }
        var depth = state.bracketDepth
        if counting.embeds.isEmpty {
            scanner.segments(text, from: from, to: to, state: &state) { range, kind in
                if kind == .code { count(in: text, from: range.location, to: NSMaxRange(range), depth: &depth) }
            }
        } else {
            scanner.segments(text, from: from, to: to, state: &state, languages: { range, kind, language in
                if kind == .code, counting.counts(language) {
                    count(in: text, from: range.location, to: NSMaxRange(range), depth: &depth)
                }
            })
        }
        state.bracketDepth = depth
    }

    /// `scanner.advance(…stoppingAtSafePointFrom:…)`, counting like `advance`;
    /// returns the safe point reached.
    static func advance(_ scanner: LexicalScanner, in text: NSString, from: Int, to: Int,
                        stoppingAtSafePointFrom target: Int, state: inout LexicalScanState,
                        counting: Counting) -> Int {
        guard counting.isActive else {
            return scanner.advance(text, from: from, to: to, stoppingAtSafePointFrom: target, state: &state)
        }
        var depth = state.bracketDepth
        let reached: Int
        if counting.embeds.isEmpty {
            reached = scanner.segments(text, from: from, to: to, stoppingAtSafePointFrom: target,
                                       state: &state) { range, kind in
                if kind == .code { count(in: text, from: range.location, to: NSMaxRange(range), depth: &depth) }
            }
        } else {
            reached = scanner.segments(text, from: from, to: to, stoppingAtSafePointFrom: target, state: &state,
                                       languages: { range, kind, language in
                if kind == .code, counting.counts(language) {
                    count(in: text, from: range.location, to: NSMaxRange(range), depth: &depth)
                }
            })
        }
        state.bracketDepth = depth
        return reached
    }

    /// The bracket tokens of `[from, to)` (`to` a line start, a safe point
    /// or the document end) starting from `state` (the state at `from`,
    /// with its depth), keeping those at or after `paintFrom`: one unit
    /// each, ascending, of the kind of their slot.
    static func tokens(_ scanner: LexicalScanner, in text: NSString, from: Int, to: Int, state: LexicalScanState,
                       counting: Counting, paintFrom: Int) -> [(range: NSRange, kind: TokenKind)] {
        guard counting.isActive, to > from else { return [] }
        var out: [(range: NSRange, kind: TokenKind)] = []
        var depth = state.bracketDepth
        var probe = state
        let sink: Sink = { offset, slot in
            if offset >= paintFrom { out.append((NSRange(location: offset, length: 1), kind(slot: slot))) }
        }
        scanner.segments(text, from: from, to: to, state: &probe, languages: { range, segment, language in
            if segment == .code, counting.counts(language) {
                count(in: text, from: range.location, to: NSMaxRange(range), depth: &depth, sink: sink)
            }
        })
        return out
    }

    // MARK: - Merging

    /// `tokens` (ascending, non-overlapping) with the bracket tokens
    /// `brackets` (ascending, one unit each) laid over them: a bracket in a
    /// gap is added; one covered by a `.punctuation` token (JSON) replaces
    /// that unit of it; one covered by any other token is dropped (the token
    /// keeps its colour).
    static func merged(_ tokens: [(range: NSRange, kind: TokenKind)],
                       brackets: [(range: NSRange, kind: TokenKind)]) -> [(range: NSRange, kind: TokenKind)] {
        guard !brackets.isEmpty else { return tokens }
        var out: [(range: NSRange, kind: TokenKind)] = []
        out.reserveCapacity(tokens.count + brackets.count)
        var b = 0
        for token in tokens {
            let start = token.range.location
            let end = NSMaxRange(token.range)
            // Brackets before this token: in a gap.
            while b < brackets.count, brackets[b].range.location < start {
                out.append(brackets[b])
                b += 1
            }
            guard b < brackets.count, brackets[b].range.location < end else {
                out.append(token)
                continue
            }
            guard token.kind == .punctuation else {
                // Covered by a token that keeps its colour.
                while b < brackets.count, brackets[b].range.location < end { b += 1 }
                out.append(token)
                continue
            }
            // Punctuation: split it around each bracket inside.
            var pos = start
            while b < brackets.count, brackets[b].range.location < end {
                let at = brackets[b].range.location
                if at > pos { out.append((NSRange(location: pos, length: at - pos), token.kind)) }
                out.append(brackets[b])
                pos = at + 1
                b += 1
            }
            if end > pos { out.append((NSRange(location: pos, length: end - pos), token.kind)) }
        }
        while b < brackets.count {
            out.append(brackets[b])
            b += 1
        }
        return out
    }
}

extension LanguageDefinition {
    /// Whether this language colours bracket pairs (H3): off for Markdown,
    /// HTML and XML / plist, whose host text is prose or markup, on for every
    /// other language (`BracketPairs.colours(languageIdentifier:)`).
    public var bracketPairColours: Bool { BracketPairs.colours(languageIdentifier: identifier) }
}
