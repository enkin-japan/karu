import AppKit
import Foundation
import Testing
@testable import KaruCore

// H3 — bracket pair colours: the depth logic, which brackets count in each
// language, the depth stored with the lexical checkpoints (resumption,
// re-synchronisation after an edit), the painted colours and the setting.

/// Colour slot of a bracket token kind (-1: an excess closer).
private func slot(_ kind: TokenKind) -> Int {
    switch kind {
    case .bracket0: return 0
    case .bracket1: return 1
    case .bracket2: return 2
    case .bracket3: return 3
    case .bracket4: return 4
    case .bracketUnmatched: return -1
    default: return -9
    }
}

/// The bracket tokens of the whole of `text` in `language` from the engine's
/// band pass, as `"(0 [1 ]1 )0"` (`-` for an excess closer).
private func brackets(_ language: String, _ text: String) -> String {
    let def = LanguageRegistry.definition(forIdentifier: language)!
    let ns = text as NSString
    var store = CheckpointStore()
    let bounds = HighlightEngine.BandBounds(start: 0, startMidLine: false, end: ns.length, endMidLine: false)
    let band = HighlightEngine.bandTokens(in: ns, bounds: bounds, language: def, checkpoints: &store, brackets: true)
    return band.brackets.map { token in
        let s = slot(token.kind)
        return ns.substring(with: token.range) + (s < 0 ? "-" : String(s))
    }.joined(separator: " ")
}

/// The depth after `text[0, end)` counted by an independent oracle: every
/// bracket outside `"…"` strings (no escapes) and, with `hashComments`,
/// outside `#` comments to the line end.
private func oracleDepth(_ text: NSString, to end: Int, hashComments: Bool = false) -> Int32 {
    var depth: Int32 = 0
    var inString = false
    var inComment = false
    for i in 0..<end {
        let u = text.character(at: i)
        if inComment {
            if u == 10 { inComment = false }
            continue
        }
        if u == 34 { inString.toggle(); continue }
        if inString { continue }
        if hashComments, u == 35 { inComment = true; continue }
        switch u {
        case 40, 91, 123: depth += 1
        case 41, 93, 125: if depth > 0 { depth -= 1 }
        default: break
        }
    }
    return depth
}

// MARK: - Depth logic

@Suite("BracketPairDepth")
struct BracketPairDepthTests {
    @Test func stepCyclesFiveSlotsAndClampsExcessClosers() {
        var depth: Int32 = 0
        let opens = (0..<7).map { _ in BracketPairs.step(40, depth: &depth) }
        #expect(opens == [0, 1, 2, 3, 4, 0, 1])
        #expect(depth == 7)
        let closes = (0..<7).map { _ in BracketPairs.step(41, depth: &depth) }
        #expect(closes == [1, 0, 4, 3, 2, 1, 0])
        #expect(BracketPairs.step(93, depth: &depth) == -1)
        #expect(depth == 0)
        #expect(BracketPairs.kind(slot: 3) == .bracket3)
        #expect(BracketPairs.kind(slot: -1) == .bracketUnmatched)
        #expect("()[]{}".utf16.allSatisfy(BracketPairs.isBracket))
        #expect(!"<>a \u{FF08}".utf16.contains(where: BracketPairs.isBracket))
    }

    @Test func countMatchesStepOverLongAndShortRuns() {
        // Longer than the stack buffer, with excess closers in it.
        let unit = ")(a[b{c}])((x)"
        let text = String(repeating: unit, count: 500) as NSString
        var counted: Int32 = 0
        BracketPairs.count(in: text, from: 0, to: text.length, depth: &counted)
        var stepped: Int32 = 0
        var reported: [(Int, Int)] = []
        BracketPairs.count(in: text, from: 0, to: text.length, depth: &stepped, sink: { reported.append(($0, $1)) })
        #expect(counted == stepped)
        #expect(counted == oracleDepth(text, to: text.length))
        #expect(reported.count == unit.filter { "()[]{}".contains($0) }.count * 500)
        // Split anywhere: the same depth.
        var split: Int32 = 0
        BracketPairs.count(in: text, from: 0, to: 7, depth: &split)
        BracketPairs.count(in: text, from: 7, to: 4_000, depth: &split)
        BracketPairs.count(in: text, from: 4_000, to: text.length, depth: &split)
        #expect(split == counted)
    }

    @Test func nestedAndSequentialPairs() {
        #expect(brackets("javascript", "f(a[0], {b: (c)});\ng();\n") == "(0 [1 ]1 {1 (2 )2 }1 )0 (0 )0")
    }

    @Test func fiveColourCyclePastDepthFive() {
        #expect(brackets("c", "x = ((((((()))))));\n")
            == "(0 (1 (2 (3 (4 (0 (1 )1 )0 )4 )3 )2 )1 )0")
    }

    @Test func excessClosersStayAtDepthZero() {
        #expect(brackets("javascript", ") x ( ) )\n(]\n") == ")- (0 )0 )- (0 ]0")
    }

    @Test func stringsCommentsTemplatesAndRegexesDoNotCount() {
        let js = """
            a = "(" + '[' + `{ ${ g(1) } }`; // (
            /* ) */ b(/[(]/);

            """
        #expect(brackets("javascript", js) == "(0 )0 (0 )0")
        let c = "int a[2] = {1, 2}; char c = '('; /* { */ f(\"(\", a[0]);\n"
        #expect(brackets("c", c) == "[0 ]0 {0 }0 (0 [1 ]1 )0")
    }

    /// Interpolation delimiters (`${` `}`, Swift `\(` `)`, f-string braces)
    /// keep their colour and do not count; brackets in the expression do.
    @Test func interpolationDelimitersDoNotCount() {
        #expect(brackets("swift", "let s = \"\\(f(x))\" + \"(\"; g()\n") == "(0 )0 (0 )0")
        let python = """
            x = "(" + f"({y[0]!r:>{w}})"  # )
            z = [1, (2)]

            """
        #expect(brackets("python", python) == "[0 ]0 [0 (1 )1 ]0")
        #expect(brackets("typescript", "t = `(${ a[b] })`; (c)\n") == "[0 ]0 (0 )0")
        // JSX: the `{` `}` around an expression are delimiters, children text is not code.
        #expect(brackets("javascript", "const e = <a b={f(1)}>(text) {[2]}</a>;\n") == "(0 )0 [0 ]0")
    }

    /// HTML host text is markup: only the script and style bodies count,
    /// on one counter; Markdown prose likewise, its fences count.
    @Test func embeddedLanguagesFollowTheChildSwitch() {
        let html = """
            <p>(</p>
            <script>
            f(1, [2
            </script>
            <p>)</p>
            <style>
            a[x] { color: red; }
            </style>

            """
        #expect(brackets("html", html) == "(0 [1 [2 ]2 {2 }2")
        let markdown = "Some (text) [link](url)\n\n```js\nf([1])\n```\n\n(more)\n"
        #expect(brackets("markdown", markdown) == "(0 [1 ]1 )0")
    }

    @Test func languagesWithTheSwitchOffColourNothing() {
        #expect(brackets("xml", "<a>(x) [y] {z}</a>\n").isEmpty)
        #expect(brackets("markdown", "(a) [b] {c}\n").isEmpty)
        let markdown = LanguageRegistry.definition(forIdentifier: "markdown")!
        #expect(!markdown.bracketPairColours)
        #expect(!LanguageRegistry.definition(forIdentifier: "html")!.bracketPairColours)
        for id in ["python", "javascript", "typescript", "typescriptreact", "c", "cpp", "csharp", "java", "go",
                   "rust", "swift", "sql", "css", "json", "jsonl", "yaml", "toml"] {
            #expect(LanguageRegistry.definition(forIdentifier: id)?.bracketPairColours == true, "\(id)")
        }
        // Bash: the `)` of a `case` pattern has no opener.
        #expect(LanguageRegistry.definition(forIdentifier: "bash")?.bracketPairColours == false)
        #expect(brackets("bash", "case $x in\n  a|b) echo (1) ;;\nesac\n").isEmpty)
    }

    @Test func mergeReplacesPunctuationOnlyAndFillsGaps() {
        let tokens: [(range: NSRange, kind: TokenKind)] = [
            (NSRange(location: 0, length: 1), .punctuation),        // `{`
            (NSRange(location: 1, length: 5), .string),             // `"(x)"`
            (NSRange(location: 6, length: 3), .punctuation),        // `:[,`
        ]
        let brackets: [(range: NSRange, kind: TokenKind)] = [
            (NSRange(location: 0, length: 1), .bracket0),
            (NSRange(location: 2, length: 1), .bracket1),           // inside the string: dropped
            (NSRange(location: 7, length: 1), .bracket1),
            (NSRange(location: 10, length: 1), .bracketUnmatched),  // in a gap
        ]
        let merged = BracketPairs.merged(tokens, brackets: brackets)
        #expect(merged.map(\.range) == [NSRange(location: 0, length: 1), NSRange(location: 1, length: 5),
                                        NSRange(location: 6, length: 1), NSRange(location: 7, length: 1),
                                        NSRange(location: 8, length: 1), NSRange(location: 10, length: 1)])
        #expect(merged.map(\.kind) == [.bracket0, .string, .punctuation, .bracket1, .punctuation, .bracketUnmatched])
        #expect(BracketPairs.merged(tokens, brackets: []).map(\.range) == tokens.map(\.range))
    }
}

// MARK: - Checkpoints

@Suite("BracketPairCheckpoints")
struct BracketPairCheckpointTests {
    let spacing = CheckpointStore.spacing

    /// About `units` of JavaScript whose depth grows by one at every 997th
    /// line (`if (x) {` left open), with brackets in strings.
    private func growingJavaScript(units: Int) -> String {
        var lines: [String] = []
        var length = 0
        var i = 0
        while length < units {
            let line = i % 997 == 996 ? "if (x) {" : "function f\(i)(a) { return g([a, {b: \"([\"}]); }"
            lines.append(line)
            length += line.utf16.count + 1
            i += 1
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @Test func depthFarIntoALargeDocumentEqualsAScanFromZero() throws {
        let js = try #require(LanguageRegistry.definition(forIdentifier: "javascript"))
        let scanner = try #require(js.lexicalScanner)
        let ns = NSMutableString(string: growingJavaScript(units: 600_000))
        let far = ns.lineRange(for: NSRange(location: ns.length * 9 / 10, length: 0)).location
        var store = CheckpointStore()
        let walked = HighlightEngine.lexicalScanState(at: far, in: ns, language: js, checkpoints: &store)
        #expect(store.entries.count >= 5)
        var direct = LexicalScanState()
        BracketPairs.advance(scanner, in: ns, from: 0, to: far, state: &direct, counting: BracketPairs.Counting(js))
        #expect(walked.bracketDepth == direct.bracketDepth)
        #expect(walked.bracketDepth == oracleDepth(ns, to: far))
        #expect(walked.bracketDepth >= 5)
        // Every checkpoint holds the depth at its offset.
        for entry in store.entries {
            guard case .generic(let state) = entry.state else { Issue.record("not generic"); continue }
            #expect(state.bracketDepth == oracleDepth(ns, to: entry.offset), "entry \(entry.offset)")
        }
        // Resumed from the warm store at another position: the same answer.
        let nearer = ns.lineRange(for: NSRange(location: ns.length / 2, length: 0)).location
        let resumed = HighlightEngine.lexicalScanState(at: nearer, in: ns, language: js, checkpoints: &store)
        #expect(resumed.bracketDepth == oracleDepth(ns, to: nearer))
    }

    /// One long JSON line: checkpoints at in-line safe points carry the depth.
    @Test func depthInsideALongLineCrossesInLineCheckpoints() throws {
        let json = try #require(LanguageRegistry.definition(forIdentifier: "json"))
        var text = "["
        var i = 0
        while text.utf16.count < 400_000 {
            text += i % 100 == 99 ? #"[{"open":"(["},"# : #"{"a":[1,2],"b":"(["},"#
            i += 1
        }
        text += "0]"
        let ns = NSMutableString(string: text)
        var store = CheckpointStore()
        let resumed = HighlightEngine.lexicalScanResume(at: 300_000, in: ns, language: json, checkpoints: &store)
        #expect(resumed.position >= 300_000)
        #expect(store.entries.count >= 3 && store.entries.allSatisfy { $0.offset > 0 })
        #expect(resumed.state.bracketDepth == oracleDepth(ns, to: resumed.position))
        #expect(resumed.state.bracketDepth > 2)
        // The band there paints its brackets from that depth.
        let bounds = HighlightEngine.BandBounds(start: 350_000, startMidLine: true, end: 352_000, endMidLine: true)
        let band = HighlightEngine.bandTokens(in: ns, bounds: bounds, language: json, checkpoints: &store,
                                              brackets: true)
        let first = try #require(band.brackets.first)
        var depth = oracleDepth(ns, to: first.range.location)
        #expect(BracketPairs.kind(slot: BracketPairs.step(ns.character(at: first.range.location), depth: &depth))
                == first.kind)
    }

    @Test func pythonDepthAtLineStartsEqualsOneScan() throws {
        let python = PythonLanguage.make()
        var lines: [String] = []
        for i in 0..<20_000 {
            lines.append(i % 500 == 499 ? "x = f(  # (" : "y\(i) = g([1, {\"a\": \"(\"}])  # )")
        }
        let ns = NSMutableString(string: lines.joined(separator: "\n") + "\n")
        let far = ns.lineRange(for: NSRange(location: ns.length - 100, length: 0)).location
        var store = CheckpointStore()
        let walked = HighlightEngine.pythonLexicalState(at: far, in: ns, language: python, checkpoints: &store)
        #expect(store.entries.count >= 5)
        let once = PythonTokenizer.state(in: ns, before: far, language: python)
        #expect(walked.bracketDepth == once.bracketDepth)
        #expect(walked.bracketDepth == oracleDepth(ns, to: far, hashComments: true))
        #expect(walked.bracketDepth >= 30)
    }

    /// Walks `store` to the end of `text` with the highlighter's counting
    /// closures; the units advanced.
    private func walk(_ store: inout CheckpointStore, _ text: NSString, _ scanner: LexicalScanner,
                      _ counting: BracketPairs.Counting) -> (units: Int, finished: Bool) {
        var units = 0
        let walked = store.walk(toward: text.length, in: text, stepEnd: text.length, initial: LexicalScanState(),
                                unwrap: { if case .generic(let s) = $0 { return s } else { return nil } },
                                wrap: { .generic($0) },
                                advance: { from, to, state in
                                    units += to - from
                                    BracketPairs.advance(scanner, in: text, from: from, to: to, state: &state,
                                                         counting: counting)
                                },
                                advanceToSafePoint: { from, to, target, state in
                                    let reached = BracketPairs.advance(scanner, in: text, from: from, to: to,
                                                                       stoppingAtSafePointFrom: target,
                                                                       state: &state, counting: counting)
                                    units += reached - from
                                    return reached
                                })
        return (units, walked.finished)
    }

    @Test func aBalancePreservingEditIsReconfirmedNotRewalked() throws {
        let js = try #require(LanguageRegistry.definition(forIdentifier: "javascript"))
        let scanner = try #require(js.lexicalScanner)
        let counting = BracketPairs.Counting(js)
        let text = NSMutableString(string: growingJavaScript(units: 1_000_000))
        var store = CheckpointStore()
        _ = walk(&store, text, scanner, counting)
        let built = store.entries.count
        #expect(built >= 10)
        // An auto-closed pair typed near the top: the balance holds.
        text.insert("()", at: 9)
        store.invalidate(editedRange: NSRange(location: 9, length: 2), changeInLength: 2, in: text)
        #expect(store.entries.isEmpty && !store.pending.isEmpty)
        let again = walk(&store, text, scanner, counting)
        #expect(again.finished)
        #expect(again.units <= 2 * spacing, "walked \(again.units) units")
        #expect(store.pending.isEmpty)
        #expect(store.entries.count >= built - 1)
        for entry in store.entries {
            guard case .generic(let state) = entry.state else { continue }
            #expect(state.bracketDepth == oracleDepth(text, to: entry.offset), "entry \(entry.offset)")
        }
    }

    @Test func aLoneOpenerNearTheTopShiftsEveryLaterDepth() throws {
        let js = try #require(LanguageRegistry.definition(forIdentifier: "javascript"))
        let scanner = try #require(js.lexicalScanner)
        let counting = BracketPairs.Counting(js)
        let text = NSMutableString(string: growingJavaScript(units: 1_000_000))
        var store = CheckpointStore()
        _ = walk(&store, text, scanner, counting)
        let far = text.lineRange(for: NSRange(location: text.length - 1_000, length: 0)).location
        let before = HighlightEngine.lexicalScanState(at: far, in: text, language: js, checkpoints: &store)
        text.insert("(", at: 9)
        store.invalidate(editedRange: NSRange(location: 9, length: 1), changeInLength: 1, in: text)
        #expect(!store.pending.isEmpty)
        // No pending entry matches any more (the depth differs at each), so
        // the walk goes over the rest of the document.
        let again = walk(&store, text, scanner, counting)
        #expect(again.finished)
        #expect(again.units > text.length - 3 * spacing, "walked \(again.units) units")
        #expect(store.pending.isEmpty)
        let after = HighlightEngine.lexicalScanState(at: far + 1, in: text, language: js, checkpoints: &store)
        #expect(after.bracketDepth == before.bracketDepth + 1)
        #expect(after.bracketDepth == oracleDepth(text, to: far + 1))
    }
}

// MARK: - Painted colours

@Suite("BracketPairColours", .serialized)
@MainActor
struct BracketPairColourTests {
    typealias Painter = SyntaxPositionRoleTests.Painter
    private let theme = HighlightTheme()

    private func colour(_ kind: TokenKind) -> NSColor? { theme.color(for: kind) }

    /// The offset of the `occurrence`-th (1-based) `piece` in `p`'s text.
    private func offset(_ p: Painter, _ piece: String, occurrence: Int = 1) -> Int {
        var from = 0
        var hit = NSRange(location: NSNotFound, length: 0)
        for _ in 0..<occurrence {
            hit = p.ns.range(of: piece, options: .literal, range: NSRange(location: from, length: p.ns.length - from))
            from = NSMaxRange(hit)
        }
        return hit.location
    }

    /// `text` holds `f(a[0], {k: (c)})` and an excess `)` after it, and a
    /// string `"(["`.
    private func expectPairColours(_ p: Painter, _ label: String) {
        let call = offset(p, "f(")
        let open = call + 1
        let close = offset(p, ")", occurrence: 2)          // f's closer (the first is `(c)`'s)
        #expect(p.colour(at: open) === colour(.bracket0), "\(label): outer opener")
        #expect(p.colour(at: close) === colour(.bracket0), "\(label): outer closer")
        let square = offset(p, "[0]")
        #expect(p.colour(at: square) === colour(.bracket1), "\(label): [")
        #expect(p.colour(at: square + 2) === colour(.bracket1), "\(label): ]")
        let brace = offset(p, "{k")
        #expect(p.colour(at: brace) === colour(.bracket1), "\(label): {")
        let inner = offset(p, "(c)")
        #expect(p.colour(at: inner) === colour(.bracket2), "\(label): inner (")
        #expect(p.colour(at: inner + 2) === colour(.bracket2), "\(label): inner )")
        #expect(colour(.bracket0) !== colour(.bracket1) && colour(.bracket1) !== colour(.bracket2))
        let excess = offset(p, ")!")
        #expect(p.colour(at: excess) === colour(.bracketUnmatched), "\(label): excess )")
        let string = offset(p, "\"([\"")
        #expect(p.colour(at: string + 1) === colour(.string), "\(label): ( in a string")
        #expect(p.colour(at: string + 2) === colour(.string), "\(label): [ in a string")
    }

    @Test func pythonJavaScriptAndCPairsShareAColour() {
        let python = Painter("x = f(a[0], {k: (c)})\ns = \"([\"\n)!\n", language: "python")
        expectPairColours(python, "python")
        let js = Painter("let x = f(a[0], {k: (c)});\nlet s = \"([\";\n)!\n", language: "javascript")
        expectPairColours(js, "javascript")
        let c = Painter("int x = f(a[0], {k: (c)});\nchar *s = \"([\";\n)!\n", language: "c")
        expectPairColours(c, "c")
    }

    @Test func jsonBracketsReplaceThePunctuationColour() {
        let p = Painter("{\"a\": [1, {\"b\": \"([\"}], \"c\": [[]]}\n]\n", language: "json")
        #expect(p.colour(at: 0) === colour(.bracket0))
        let array = offset(p, "[1")
        #expect(p.colour(at: array) === colour(.bracket1))
        let inner = offset(p, "{\"b")
        #expect(p.colour(at: inner) === colour(.bracket2))
        #expect(p.colour(at: offset(p, "}]")) === colour(.bracket2))
        #expect(p.colour(at: offset(p, "}]") + 1) === colour(.bracket1))
        #expect(p.colour(at: offset(p, "[[")) === colour(.bracket1))
        #expect(p.colour(at: offset(p, "[[") + 1) === colour(.bracket2))
        #expect(p.colour(at: offset(p, "]]}")) === colour(.bracket2))
        #expect(p.colour(at: offset(p, "]]}") + 2) === colour(.bracket0))
        // The string's brackets keep the string colour; `:` and `,` stay punctuation.
        let string = offset(p, "\"([\"")
        #expect(p.colour(at: string + 1) === colour(.string))
        #expect(p.colour(at: offset(p, ":")) === colour(.punctuation))
        #expect(p.colour(at: offset(p, ",")) === colour(.punctuation))
        // The excess `]` on its own line.
        #expect(p.colour(at: p.ns.length - 2) === colour(.bracketUnmatched))
    }

    @Test func anEditRepaintsShiftedColoursAndTheSettingRemovesThem() async {
        let p = Painter("a(b[c]);\nd();\n", language: "javascript")
        #expect(p.colour(at: 1) === colour(.bracket0))
        #expect(p.colour(at: 3) === colour(.bracket1))
        #expect(p.colour(at: 10) === colour(.bracket0))
        // A lone `(` typed before them: every later bracket is one deeper.
        p.textView.textStorage!.replaceCharacters(in: NSRange(location: 0, length: 0), with: "(")
        let deadline = Date().addingTimeInterval(5)
        while p.colour(at: 2) !== colour(.bracket1), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(p.colour(at: 0) === colour(.bracket0))
        #expect(p.colour(at: 2) === colour(.bracket1))
        #expect(p.colour(at: 4) === colour(.bracket2))
        #expect(p.colour(at: 6) === colour(.bracket2))
        #expect(p.colour(at: 7) === colour(.bracket1))
        #expect(p.colour(at: 11) === colour(.bracket1))
        // Off: no bracket colours at all; on again: back.
        p.textView.bracketPairColoursEnabled = false
        #expect(!p.engine.bracketPairColoursEnabled)
        for index in [0, 2, 4, 6, 7, 11] { #expect(p.colour(at: index) == nil, "\(index)") }
        p.textView.bracketPairColoursEnabled = true
        #expect(p.colour(at: 4) === colour(.bracket2))
    }
}

// MARK: - Setting

@Suite("BracketPairSetting", .serialized)
@MainActor
struct BracketPairSettingTests {
    private static func view(_ identifier: String, in root: NSView) -> NSView? {
        if root.identifier?.rawValue == identifier { return root }
        for sub in root.subviews {
            if let hit = view(identifier, in: sub) { return hit }
        }
        return nil
    }

    @Test func settingDefaultsOnAndTogglesOpenEditors() throws {
        let defaults = UserDefaults.standard
        let key = BracketPairs.enabledKey
        #expect(key == "editor.bracketPairColours")
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        #expect(BracketPairs.defaultEnabled)
        #expect(EditorTextView().bracketPairColoursEnabled)

        _ = NSApplication.shared
        let p = SyntaxPositionRoleTests.Painter("f(x);\n", language: "javascript")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = p.scrollView
        defer { window.close() }
        let theme = HighlightTheme()
        #expect(p.colour(at: 1) === theme.color(for: .bracket0))

        let page = EditingSettingsPage()
        let button = try #require(Self.view("settings.bracketPairColours", in: page.view) as? NSButton)
        #expect(button.state == .on)
        #expect(button.title == L10n.t(.prefBracketPairColours))
        button.performClick(nil)
        #expect(defaults.object(forKey: key) as? Bool == false)
        #expect(!BracketPairs.defaultEnabled)
        #expect(!p.textView.bracketPairColoursEnabled)
        #expect(!p.engine.bracketPairColoursEnabled)
        #expect(p.colour(at: 1) == nil)
        button.performClick(nil)
        #expect(p.textView.bracketPairColoursEnabled)
        #expect(p.colour(at: 1) === theme.color(for: .bracket0))
    }

    @Test func settingRoundTripsThroughExport() throws {
        let name = "KaruBracketPairTests-\(UUID())"
        let source = TestDefaults.make(name)
        defer { source.removePersistentDomain(forName: name) }
        let targetName = name + "-target"
        let target = TestDefaults.make(targetName)
        defer { target.removePersistentDomain(forName: targetName) }

        #expect(SettingsArchive.boolKeys.contains(BracketPairs.enabledKey))
        source.set(false, forKey: BracketPairs.enabledKey)
        let model = ShortcutSettings(defaults: source)
        let data = try SettingsArchive.export(defaults: source, commands: model.commands)
        #expect(String(decoding: data, as: UTF8.self).contains("\"editor.bracketPairColours\" : false"))
        let targetModel = ShortcutSettings(defaults: target)
        try SettingsArchive.apply(try SettingsArchive.decode(data, commands: targetModel.commands),
                                  defaults: target, shortcuts: targetModel)
        #expect(target.object(forKey: BracketPairs.enabledKey) as? Bool == false)
    }

    @Test func labelIsLocalised() {
        #expect(L10n.string(.prefBracketPairColours, language: .en) == "Color bracket pairs by nesting")
        #expect(L10n.string(.prefBracketPairColours, language: .zhHans) == "括号按配对着色")
        #expect(L10n.string(.prefBracketPairColours, language: .ja) == "括弧を対応ごとに色分けする")
    }
}
