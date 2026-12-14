import AppKit

/// Indent-rainbow colour blocks.
///
/// Split into a pure, testable part (`blocks(forLine:indentWidth:)`) that maps
/// a line's leading whitespace to level-tagged column ranges, and the colour /
/// default-toggle helpers used by the drawing code in `EditorTextView`.
///
/// Following ARCHITECTURE.md §3.2 ("painted, not stored") nothing here retains
/// per-line state; blocks are recomputed for visible lines at draw time.
public enum IndentRainbow {
    /// A contiguous run of leading whitespace assigned to one indent level.
    /// `columnRange` is expressed in character offsets relative to the line
    /// start (each space and each tab counts as one character/column).
    public typealias Block = (level: Int, columnRange: Range<Int>)

    /// Number of distinct colours cycled through.
    public static let colorCount = 5

    /// UserDefaults key backing the on/off toggle.
    public static let enabledKey = "editor.indentRainbow"

    /// Whether the rainbow is enabled by default (reads UserDefaults, defaults
    /// to `true` when unset).
    public static var defaultEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) != nil {
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        return true
    }

    /// Splits the leading whitespace of `line` into indent-level colour blocks.
    ///
    /// Rules:
    /// - A tab is always its own single-column block (one indent level).
    /// - Spaces are grouped into chunks of `indentWidth`; each full chunk is one
    ///   level. A trailing partial chunk (fewer than `indentWidth` spaces before
    ///   a tab or the first non-whitespace character) still forms its own block.
    /// - Non-whitespace ends the scan; the returned ranges never overlap the
    ///   line's content.
    public static func blocks(forLine line: String, indentWidth: Int) -> [Block] {
        let width = max(1, indentWidth)
        let ns = line as NSString
        var result: [Block] = []
        var level = 0
        var col = 0

        // Pending run of spaces not yet flushed into blocks.
        var spaceStart = 0
        var spaceCount = 0

        func flushSpaces() {
            guard spaceCount > 0 else { return }
            var start = spaceStart
            var remaining = spaceCount
            while remaining >= width {
                result.append((level, start..<(start + width)))
                level += 1
                start += width
                remaining -= width
            }
            if remaining > 0 {
                result.append((level, start..<(start + remaining)))
                level += 1
            }
            spaceCount = 0
        }

        loop: while col < ns.length {
            let c = ns.character(at: col)
            switch c {
            case 0x20: // space
                if spaceCount == 0 { spaceStart = col }
                spaceCount += 1
            case 0x09: // tab
                flushSpaces()
                result.append((level, col..<(col + 1)))
                level += 1
            default:
                break loop
            }
            col += 1
        }
        flushSpaces()
        return result
    }

    // MARK: - Indent space dots (VS Code style)

    /// Diameter, in points, of the dot drawn at the centre of each leading
    /// space, as a function of the editor font size so the dots track zoom.
    /// User-calibrated anchors: 12 pt font → 4 pt dot, 18 pt font → 6 pt dot —
    /// a straight `fontSize / 3` line through both.
    public static func dotDiameter(forFontSize fontSize: CGFloat) -> CGFloat {
        fontSize / 3
    }

    /// Column offsets (relative to the line start) of every leading *space*
    /// character. Tabs are deliberately excluded — they carry no dot — and the
    /// scan stops at the first non-whitespace character, so the returned columns
    /// never fall on the line's content. Pure and storage-free: recomputed for
    /// visible lines at draw time (ARCHITECTURE.md §3.2).
    public static func leadingSpaceColumns(forLine line: String) -> [Int] {
        let ns = line as NSString
        var columns: [Int] = []
        var col = 0
        loop: while col < ns.length {
            switch ns.character(at: col) {
            case 0x20: columns.append(col) // space → dot
            case 0x09: break               // tab → no dot, keep scanning
            default: break loop            // content → stop
            }
            col += 1
        }
        return columns
    }

    /// Colour of the indent space dots: a low-contrast label colour that stays
    /// legible — but unobtrusive — in both light and dark appearances.
    public static func dotColor() -> NSColor {
        NSColor.secondaryLabelColor.withAlphaComponent(0.45)
    }

    /// Colour of one indent dot for `level` (T15.10, final form): the rainbow
    /// moved from background fills into the dots themselves. Sized and faded
    /// together — a larger, paler dot reads at a glance without competing with
    /// the text (small+dense was tiring, large+saturated was overpowering).
    public static func dotColor(forLevel level: Int) -> NSColor {
        dotColors[((level % colorCount) + colorCount) % colorCount]
    }

    /// Opacity of the level-coloured indent dots: the user's calibration of
    /// T15.12. (60 % was tried on 2026-12-14 and taken back the same day:
    /// the complaint had been the hues of neighbouring levels, not the
    /// opacity.)
    public static let dotAlpha: CGFloat = 0.40

    // MARK: - Indent guides (H2)

    /// Languages whose blocks end by dedent alone (VS Code's `offSide`): a
    /// blank line before a shallower line belongs to no block there.
    public static let offsideLanguages: Set<String> = ["python", "yaml"]

    /// Colour of the indent guides: VS Code's `editorIndentGuide.background1`
    /// (Dark Modern `#404040`, Light Modern `#D3D3D3`). Neutral on purpose —
    /// the level colours stay in the dots.
    public static let guideColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0x40 / 255.0, green: 0x40 / 255.0, blue: 0x40 / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xD3 / 255.0, green: 0xD3 / 255.0, blue: 0xD3 / 255.0, alpha: 1)
    }

    /// Length (UTF-16 units) of the run of spaces and tabs at the start of
    /// `range` in `text`, and whether nothing but a line break follows it
    /// (a blank line). Reads only the run itself, so a very long line costs
    /// no more than its indentation.
    public static func leadingWhitespace(in text: NSString, lineRange range: NSRange) -> (length: Int, isBlank: Bool) {
        let end = NSMaxRange(range)
        var i = range.location
        while i < end {
            let c = text.character(at: i)
            if c != 0x20 && c != 0x09 { break }
            i += 1
        }
        let isBlank = i == end || text.character(at: i) == 0x0A || text.character(at: i) == 0x0D
        return (i - range.location, isBlank)
    }

    /// Horizontal offsets of a line's indent guides, measured from the left
    /// edge of its first column: one guide at the start of each indent block
    /// of `leading` (the line's leading whitespace; see `blocks`). A space
    /// advances by `spaceAdvance`, a tab to `nextTabStop(x)`.
    public static func guideOffsets(leading: String, indentWidth: Int, spaceAdvance: CGFloat,
                                    nextTabStop: (CGFloat) -> CGFloat) -> [CGFloat] {
        let blocks = blocks(forLine: leading, indentWidth: indentWidth)
        guard !blocks.isEmpty else { return [] }
        let ns = leading as NSString
        var offsets: [CGFloat] = []
        offsets.reserveCapacity(blocks.count)
        var x: CGFloat = 0
        var column = 0
        for block in blocks {
            while column < block.columnRange.lowerBound {
                x = ns.character(at: column) == 0x09 ? nextTabStop(x) : x + spaceAdvance
                column += 1
            }
            offsets.append(x)
        }
        return offsets
    }

    /// Number of guides on a blank line between a content line with `above`
    /// guides and one with `below` (VS Code's rule): a blank line right
    /// after a block opener continues into the block, one before a
    /// shallower line stays in the block that is ending — unless the
    /// language is `offside`, where the block ended with its last content
    /// line. No guides without a content line on both sides.
    public static func guideCount(above: Int?, below: Int?, offside: Bool) -> Int {
        guard let above, let below else { return 0 }
        if above < below { return above + 1 }
        if above == below { return below }
        return offside ? below : below + 1
    }

    /// Base alpha used for the fill of each indent block.
    private static let fillAlpha: CGFloat = 0.16

    /// Alpha used for the 1px separator line drawn at the right edge of each
    /// indent unit — roughly double the fill alpha so the boundary between
    /// consecutive indent levels reads clearly at a glance.
    private static let separatorAlpha: CGFloat = 0.32

    /// The level palette as sRGB hex, one value per appearance: yellow →
    /// purple → green → red → blue. The order is chosen so that **adjacent
    /// levels differ at a glance** (user, 2026-12-14: with the former yellow →
    /// green → teal → blue → purple run one had to count cells) — every
    /// neighbour pair, the wrap from blue back to yellow included, sits far
    /// apart in hue and alternates warm / cool.
    /// Dark: system-colour-like values. Light: deeper values of the same
    /// hues — the system colours' light variants are too pale on a white
    /// page (yellow under 2:1), both for the dots and as text for the
    /// bracket pair colours, which share this palette (each is at least
    /// 4.5:1 on its page). The fourth colour was pink at first; the user
    /// found it too close to the control-keyword colour in the dark
    /// appearance.
    public static let levelPalette: [(dark: UInt32, light: UInt32)] = [
        (0xFFD60A, 0x9A6700),   // yellow
        (0xBF5AF2, 0x8250DF),   // purple
        (0x30D158, 0x1A7F37),   // green
        (0xFF6961, 0xCF222E),   // red (interim: the user is choosing among candidates)
        (0x0A84FF, 0x0969DA),   // blue
    ]

    /// The palette as dynamic colours at `alpha` (the alpha is part of the
    /// dynamic colour: `withAlphaComponent` on one would resolve it once,
    /// under whatever appearance is current at the call).
    private static func dynamicLevelColors(alpha: CGFloat) -> [NSColor] {
        levelPalette.map { pair in
            NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? pair.dark : pair.light
                return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
            }
        }
    }

    private static let levelColors = dynamicLevelColors(alpha: 1)
    private static let dotColors = dynamicLevelColors(alpha: dotAlpha)

    /// The opaque colour of `level` in the 5-colour cycle, resolved per
    /// appearance: the indent dots use it faded (`dotColor(forLevel:)`), the
    /// bracket pair colours as it is.
    public static func levelColor(forLevel level: Int) -> NSColor {
        levelColors[((level % colorCount) + colorCount) % colorCount]
    }

    private static func baseColor(forLevel level: Int) -> NSColor { levelColor(forLevel: level) }

    /// Fill colour for `level`, cycling through a rainbow of system colours at
    /// a low alpha so it stays legible (but not overwhelming) in both light
    /// and dark appearances.
    public static func color(forLevel level: Int) -> NSColor {
        baseColor(forLevel: level).withAlphaComponent(fillAlpha)
    }

    /// Separator colour for the 1px boundary line drawn at the right edge of
    /// `level`'s indent unit. Same hue as `color(forLevel:)` but at roughly
    /// double the alpha, so the width of "one indent" is easy to count even
    /// when several levels share a similar column width.
    public static func separatorColor(forLevel level: Int) -> NSColor {
        baseColor(forLevel: level).withAlphaComponent(separatorAlpha)
    }
}
