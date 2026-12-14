import Foundation
import Testing
@testable import KaruCore

// H3 — the cost of counting bracket depth in the highlighter's checkpoint
// walk over ~10 MB documents (debug build, wall clock). Opt-in:
//
//     KARU_H3_BENCH=1 swift test --filter BracketPairWalkBenchmark
//
// For each language: a fresh store walked from offset 0 to the end with the
// highlighter's resume (`lexicalScanState` / `pythonLexicalState`, counting),
// and — profiled languages — the same walk with the plain scanner closures
// (no counting) for comparison. Best of three. Prints a report; asserts only
// that the walks agree on the lexical state.

private let benchEnabled = ProcessInfo.processInfo.environment["KARU_H3_BENCH"] == "1"

@Suite("BracketPairWalkBenchmark", .enabled(if: benchEnabled), .serialized)
struct BracketPairWalkBenchmarkTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func repeated(_ block: String) -> String {
        String(repeating: block + "\n", count: (10 * 1024 * 1024) / block.utf8.count + 1)
    }

    private static func fixture(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("Tests/Fixtures/M17/" + path), encoding: .utf8)
            .replacingOccurrences(of: "\u{27E8}\\d+\u{27E9}", with: "", options: .regularExpression)
    }

    private static func ms(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
    }

    private static func best(_ body: () -> Void) -> Double {
        let clock = ContinuousClock()
        return (0..<3).map { _ in ms(clock.measure(body)) }.min() ?? 0
    }

    private func generic(_ label: String, _ identifier: String, _ text: String) throws -> String {
        let language = try #require(LanguageRegistry.definition(forIdentifier: identifier))
        let scanner = try #require(language.lexicalScanner)
        let ns = NSMutableString(string: text)
        let end = ns.lineRange(for: NSRange(location: ns.length - 1, length: 0)).location
        var counted = LexicalScanState()
        let tCounted = Self.best {
            var store = CheckpointStore()
            counted = HighlightEngine.lexicalScanState(at: end, in: ns, language: language, checkpoints: &store)
        }
        var plain = LexicalScanState()
        let tPlain = Self.best {
            var store = CheckpointStore()
            plain = HighlightEngine.resumeLexicalState(
                at: end, in: ns, languageIdentifier: identifier, initial: LexicalScanState(), checkpoints: &store,
                unwrap: { if case .generic(let s) = $0 { return s } else { return nil } },
                wrap: { .generic($0) },
                advance: { a, b, state in scanner.advance(ns, from: a, to: b, state: &state) },
                advanceToSafePoint: { a, b, target, state in
                    scanner.advance(ns, from: a, to: b, stoppingAtSafePointFrom: target, state: &state)
                }).state
        }
        #expect(counted.frames == plain.frames)
        return String(format: "%@ (%d units): plain walk %.1f ms, counting walk %.1f ms (depth at end %d)\n",
                      label, ns.length, tPlain, tCounted, counted.bracketDepth)
    }

    @Test func tenMegabyteWalks() throws {
        var report = "## Bracket depth in the checkpoint walk (debug)\n"
        let js = try Self.fixture("completion/scope/js_scope.js") + "\n" + Self.fixture("highlight/javascript.js")
        report += try generic("10 MB JavaScript", "javascript", Self.repeated(js))
        report += try generic("10 MB JSON", "json", Self.repeated(try Self.fixture("highlight/json.json")))
        report += try generic("10 MB C", "c", Self.repeated(try Self.fixture("highlight/c.c")))
        report += try generic("10 MB HTML", "html", Self.repeated(try Self.fixture("highlight/html.html")))

        let python = Self.repeated("""
        def sample_function(a, b, c):
            \"\"\"Auto-generated function for Karu memory benchmark.\"\"\"
            result = a + b + c
            for i in range(10):
                result += i
            return result
        """)
        let py = PythonLanguage.make()
        let ns = NSMutableString(string: python)
        let end = ns.lineRange(for: NSRange(location: ns.length - 1, length: 0)).location
        var state = PythonTokenizer.State()
        let tPython = Self.best {
            var store = CheckpointStore()
            state = HighlightEngine.pythonLexicalState(at: end, in: ns, language: py, checkpoints: &store)
        }
        report += String(format: "10 MB Python (%d units): counting walk %.1f ms (depth at end %d)\n",
                         ns.length, tPython, state.bracketDepth)
        print(report)
        try? report.write(to: Self.root.appendingPathComponent(".build/h3-walk-bench.txt"), atomically: true,
                          encoding: .utf8)
    }
}
