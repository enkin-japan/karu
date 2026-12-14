import AppKit
import Foundation
import Testing
@testable import KaruCore

// H2 (docs/REFERENCE-COLOURS-AND-BRACKETS-PLAN.md): indent guides — the pure
// geometry in `IndentRainbow`, the arithmetic positions against real glyph
// positions, and the painted pixels of a small document.

// MARK: - Pure helpers

@Suite("IndentGuideGeometry")
struct IndentGuideGeometryTests {
    private func offsets(_ leading: String, width: Int = 4) -> [CGFloat] {
        // Space advance 10, tab stops every 28.
        IndentRainbow.guideOffsets(leading: leading, indentWidth: width, spaceAdvance: 10,
                                   nextTabStop: { (floor($0 / 28 + 0.001) + 1) * 28 })
    }

    @Test func oneGuideAtTheStartOfEachIndentBlock() {
        #expect(offsets("") == [])
        #expect(offsets("    ") == [0])
        #expect(offsets("        ") == [0, 40])
        #expect(offsets("    ", width: 2) == [0, 20])
        // A partial block still has its guide (VS Code: ceil(indent / size)).
        #expect(offsets("      ") == [0, 40])
    }

    @Test func tabsAdvanceToTheNextTabStop() {
        #expect(offsets("\t") == [0])
        #expect(offsets("\t\t\t") == [0, 28, 56])
        // Two spaces then a tab: the spaces are one (partial) block, the tab the next.
        #expect(offsets("  \t") == [0, 20])
        // A tab then spaces: the spaces start at the tab stop.
        #expect(offsets("\t        ") == [0, 28, 68])
    }

    @Test func leadingWhitespaceStopsAtContentAndKnowsBlankLines() {
        let text = "    x\n\t \n\nend" as NSString
        func lead(_ line: Int) -> (Int, Bool) {
            var range = text.lineRange(for: NSRange(location: 0, length: 0))
            for _ in 0..<line { range = text.lineRange(for: NSRange(location: NSMaxRange(range), length: 0)) }
            let r = IndentRainbow.leadingWhitespace(in: text, lineRange: range)
            return (r.length, r.isBlank)
        }
        #expect(lead(0) == (4, false))
        #expect(lead(1) == (2, true))    // whitespace only
        #expect(lead(2) == (0, true))    // empty
        #expect(lead(3) == (0, false))   // last line, no line break
        let crlf = "  \r\nx" as NSString
        let r = IndentRainbow.leadingWhitespace(in: crlf, lineRange: crlf.lineRange(for: NSRange(location: 0, length: 0)))
        #expect(r.length == 2 && r.isBlank)
    }

    /// VS Code's rule for the blank lines of a block.
    @Test func blankLinesTakeTheirGuidesFromTheLinesAroundThem() {
        // Right after a block opener: into the block.
        #expect(IndentRainbow.guideCount(above: 0, below: 1, offside: false) == 1)
        #expect(IndentRainbow.guideCount(above: 1, below: 3, offside: true) == 2)
        // Inside a block.
        #expect(IndentRainbow.guideCount(above: 2, below: 2, offside: false) == 2)
        // Before a shallower line: a brace language is still in the block
        // (the closing brace follows), an offside language has left it.
        #expect(IndentRainbow.guideCount(above: 2, below: 0, offside: false) == 1)
        #expect(IndentRainbow.guideCount(above: 2, below: 0, offside: true) == 0)
        // No content line on one side: nothing.
        #expect(IndentRainbow.guideCount(above: nil, below: 2, offside: false) == 0)
        #expect(IndentRainbow.guideCount(above: 2, below: nil, offside: false) == 0)
    }

}

// MARK: - Palette

@Suite("IndentLevelPalette")
@MainActor
struct IndentLevelPaletteTests {
    private func resolved(_ color: NSColor, _ name: NSAppearance.Name) -> (hex: UInt32, alpha: CGFloat) {
        var out: NSColor?
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { out = color.usingColorSpace(.sRGB) }
        let c = out!
        func byte(_ v: CGFloat) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return (byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent), c.alphaComponent)
    }

    /// Five colours per appearance, cycling; the dots are the same colours
    /// at 60 % in both appearances.
    @Test func levelColoursResolvePerAppearanceAndCycle() {
        #expect(IndentRainbow.levelPalette.count == IndentRainbow.colorCount)
        for level in 0..<12 {
            let pair = IndentRainbow.levelPalette[level % 5]
            #expect(resolved(IndentRainbow.levelColor(forLevel: level), .darkAqua).hex == pair.dark, "dark \(level)")
            #expect(resolved(IndentRainbow.levelColor(forLevel: level), .aqua).hex == pair.light, "light \(level)")
            let dot = resolved(IndentRainbow.dotColor(forLevel: level), .aqua)
            #expect(dot.hex == pair.light && abs(dot.alpha - 0.60) < 0.001, "dot \(level)")
            #expect(resolved(IndentRainbow.dotColor(forLevel: level), .darkAqua).hex == pair.dark)
        }
        #expect(IndentRainbow.dotAlpha == 0.60)
    }

    /// The light values are readable as text on white (the bracket pair
    /// colours use them): WCAG contrast of at least 4.5.
    @Test func lightColoursReachTextContrastOnWhite() {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ v: UInt32) -> Double {
                let c = Double(v) / 255
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel((hex >> 16) & 0xFF) + 0.7152 * channel((hex >> 8) & 0xFF) + 0.0722 * channel(hex & 0xFF)
        }
        for pair in IndentRainbow.levelPalette {
            #expect(1.05 / (luminance(pair.light) + 0.05) >= 4.5, "light \(String(pair.light, radix: 16))")
            // Dark values on the Dark Modern page (#1F1F1F).
            #expect((luminance(pair.dark) + 0.05) / (luminance(0x1F1F1F) + 0.05) >= 4.5, "dark \(String(pair.dark, radix: 16))")
        }
    }
}

// MARK: - Against layout and pixels

@Suite("IndentGuidePainting", .serialized)
@MainActor
struct IndentGuidePaintingTests {
    @MainActor
    final class Harness {
        let controller: EditorWindowController
        let window: NSWindow
        let textView: EditorTextView

        init(_ text: String, language: String = "python", indentWidth: Int = 4) {
            _ = NSApplication.shared
            controller = EditorWindowController()
            window = controller.window!
            window.setContentSize(NSSize(width: 600, height: 500))
            window.appearance = NSAppearance(named: .aqua)
            textView = controller.textViewForTesting as! EditorTextView
            textView.languageIdentifier = language
            textView.detectedIndentUnit = indentWidth
            textView.indentRainbowEnabled = true
            textView.string = text
            settle()
        }

        func close() { window.close() }

        func settle() {
            window.layoutIfNeeded()
            if let lm = textView.layoutManager, let tc = textView.textContainer { lm.ensureLayout(for: tc) }
        }

        var ns: NSString { textView.string as NSString }

        func lineRange(_ line: Int) -> NSRange {
            var range = ns.lineRange(for: NSRange(location: 0, length: 0))
            for _ in 0..<line { range = ns.lineRange(for: NSRange(location: NSMaxRange(range), length: 0)) }
            return range
        }

        /// View-space rect of line `line`'s fragment.
        func lineRect(_ line: Int) -> NSRect {
            let lm = textView.layoutManager!
            let glyph = lm.glyphIndexForCharacter(at: lineRange(line).location)
            return lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                .offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        }

        /// View-space x of the left edge of the character at `column` of `line`.
        func glyphX(line: Int, column: Int) -> CGFloat {
            let lm = textView.layoutManager!
            let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: lineRange(line).location + column, length: 1),
                                       actualCharacterRange: nil)
            return lm.boundingRect(forGlyphRange: glyphs, in: textView.textContainer!).minX
                + textView.textContainerOrigin.x
        }

        var left: CGFloat { textView.textContainerOrigin.x + textView.textContainer!.lineFragmentPadding }

        /// The text view rendered at 1×, rows top to bottom.
        func render() -> NSBitmapImageRep {
            let rep = textView.bitmapImageRepForCachingDisplay(in: textView.bounds)!
            textView.cacheDisplay(in: textView.bounds, to: rep)
            return rep
        }
    }

    /// Whether the pixel is the light-appearance guide grey (`#D3D3D3`).
    private func isGuide(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Bool {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
        func near(_ v: CGFloat) -> Bool { abs(v - 0xD3 / 255.0) < 0.04 }
        return near(c.redComponent) && near(c.greenComponent) && near(c.blueComponent)
    }

    /// The arithmetic guide positions are where layout puts the characters,
    /// for spaces and for tabs.
    @Test func arithmeticOffsetsMatchGlyphPositions() {
        let h = Harness("        deep\n\t\t\ttabs\n  \t  mixed\nflat\n")
        defer { h.close() }
        // Line 0: two blocks of four spaces.
        let spaces = h.textView.indentGuideOffsets(ofLine: h.lineRange(0), in: h.ns)!
        #expect(spaces.count == 2)
        #expect(abs(h.left + spaces[0] - h.glyphX(line: 0, column: 0)) < 0.01)
        #expect(abs(h.left + spaces[1] - h.glyphX(line: 0, column: 4)) < 0.01)
        // Line 1: three tabs.
        let tabs = h.textView.indentGuideOffsets(ofLine: h.lineRange(1), in: h.ns)!
        #expect(tabs.count == 3)
        for column in 0..<3 {
            #expect(abs(h.left + tabs[column] - h.glyphX(line: 1, column: column)) < 0.01, "tab \(column)")
        }
        // Line 2: two spaces, a tab, two spaces — blocks start at columns 0, 2, 3.
        let mixed = h.textView.indentGuideOffsets(ofLine: h.lineRange(2), in: h.ns)!
        #expect(mixed.count == 3)
        for (index, column) in [0, 2, 3].enumerated() {
            #expect(abs(h.left + mixed[index] - h.glyphX(line: 2, column: column)) < 0.01, "mixed \(column)")
        }
        #expect(h.textView.indentGuideOffsets(ofLine: h.lineRange(3), in: h.ns)! == [])
    }

    /// A guide is one unbroken column of pixels from the first line of its
    /// block to the last, through the blank line inside the block, and stops
    /// with the block.
    @Test func aGuideRunsUnbrokenThroughItsBlock() {
        let h = Harness("""
            def f():
                a = 1

                if a:
                    b = 2
                return a
            x = 1
            """)
        defer { h.close() }
        let rep = h.render()
        let x0 = Int(h.left.rounded())                                  // level 0, column 0
        let x1 = Int(h.glyphX(line: 4, column: 4).rounded())            // level 1, column 4
        // Level 0: lines 1…5 (the blank line 2 included), every pixel row.
        let top = Int(h.lineRect(1).minY.rounded()), bottom = Int(h.lineRect(5).maxY.rounded())
        #expect(bottom - top > 60)
        for y in top..<bottom {
            #expect(isGuide(rep, x: x0, y: y), "level 0 broken at row \(y)")
        }
        // Not on the header line above, nor on the top-level line below.
        #expect(!isGuide(rep, x: x0, y: Int(h.lineRect(0).midY)))
        #expect(!isGuide(rep, x: x0, y: Int(h.lineRect(6).midY)))
        // Level 1: only the nested line 4.
        for y in Int(h.lineRect(4).minY.rounded())..<Int(h.lineRect(4).maxY.rounded()) {
            #expect(isGuide(rep, x: x1, y: y), "level 1 broken at row \(y)")
        }
        #expect(!isGuide(rep, x: x1, y: Int(h.lineRect(3).midY)))
        #expect(!isGuide(rep, x: x1, y: Int(h.lineRect(5).midY)))
    }

    /// Offside languages end a block at its last content line; brace
    /// languages keep the guide through a blank line before the closer.
    @Test func blankLineBeforeAShallowerLineFollowsTheLanguage() {
        let source = "a {\n    b\n\n}\n"
        for (language, expected) in [("javascript", true), ("python", false)] {
            let h = Harness(source, language: language)
            defer { h.close() }
            let rep = h.render()
            let x0 = Int(h.left.rounded())
            #expect(isGuide(rep, x: x0, y: Int(h.lineRect(1).midY)), "\(language) body")
            #expect(isGuide(rep, x: x0, y: Int(h.lineRect(2).midY)) == expected, "\(language) blank")
            #expect(!isGuide(rep, x: x0, y: Int(h.lineRect(3).midY)), "\(language) closer")
        }
    }

    /// The guides follow the indent-rainbow toggle.
    @Test func noGuidesWhenTheRainbowIsOff() {
        let h = Harness("def f():\n    a = 1\n    b = 2\n")
        defer { h.close() }
        let x0 = Int(h.left.rounded()), y = Int(h.lineRect(1).midY)
        #expect(isGuide(h.render(), x: x0, y: y))
        h.textView.indentRainbowEnabled = false
        #expect(!isGuide(h.render(), x: x0, y: y))
    }
}
