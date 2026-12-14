import AppKit

// MARK: - Pure indent logic

/// A single text replacement describing an indent operation.
///
/// `range` and `selection` use UTF-16 offsets (NSString semantics) so the
/// result maps directly onto `NSTextView` ranges.
public struct IndentEdit: Equatable {
    /// Range in the original text to replace.
    public var range: NSRange
    /// Text to substitute for `range`.
    public var replacement: String
    /// Selection to install after the edit is applied.
    public var selection: NSRange

    public init(range: NSRange, replacement: String, selection: NSRange) {
        self.range = range
        self.replacement = replacement
        self.selection = selection
    }
}

/// Pure, NSTextView-independent implementation of the editor's indentation
/// behaviour. Every entry point takes the document string plus the current
/// selection and returns an `IndentEdit`; `EditorTextView` is a thin wrapper
/// that feeds these results through the undo-aware text mutation path.
public enum IndentEngine {
    /// Tab key: with an empty selection, insert one indent unit at the caret;
    /// with a non-empty selection, prepend one indent unit to each affected
    /// line.
    public static func tab(text: String, selection: NSRange, width: Int, usesSpaces: Bool) -> IndentEdit {
        let unit = indentUnit(width: width, usesSpaces: usesSpaces)
        let ns = text as NSString
        if selection.length == 0 {
            let unitLen = (unit as NSString).length
            return IndentEdit(
                range: NSRange(location: selection.location, length: 0),
                replacement: unit,
                selection: NSRange(location: selection.location + unitLen, length: 0)
            )
        }
        return indentLines(ns: ns, selection: selection, unit: unit)
    }

    /// Shift-Tab key: remove up to one indent level from the start of each
    /// affected line (one leading tab, or up to `width` leading spaces).
    public static func shiftTab(text: String, selection: NSRange, width: Int, usesSpaces: Bool) -> IndentEdit {
        let ns = text as NSString
        let block = ns.lineRange(for: selection)
        var result = ""
        for line in splitLines(ns.substring(with: block)) {
            result += removeLeadingIndent(line, width: width)
        }
        let newLen = (result as NSString).length
        return IndentEdit(
            range: block,
            replacement: result,
            selection: NSRange(location: block.location, length: newLen)
        )
    }

    /// Return key: insert a newline that inherits the current line's leading
    /// whitespace, plus one extra indent level when the text before the caret
    /// ends with an opening bracket or colon.
    ///
    /// - An opener directly followed by its closer (`{|}`, `[|]`, `(|)`)
    ///   expands to three lines in one edit: the caret lands on an indented
    ///   middle line and the closer drops to its own line at the original indent.
    /// - `languageIdentifier`: `nil` means "unknown" and keeps the colon rule.
    ///   Plain text (`""`, the app's real Plain Text id) and Markdown skip the
    ///   colon rule — `Note:` in prose is not a block opener.
    public static func newline(text: String, selection: NSRange, width: Int, usesSpaces: Bool,
                               languageIdentifier: String? = nil) -> IndentEdit {
        let ns = text as NSString
        let unit = indentUnit(width: width, usesSpaces: usesSpaces)
        let caretLine = ns.lineRange(for: NSRange(location: selection.location, length: 0))
        let lineString = ns.substring(with: caretLine)
        let leading = leadingWhitespace(of: lineString)

        let beforeLen = selection.location - caretLine.location
        let before = ns.substring(with: NSRange(location: caretLine.location, length: beforeLen))
        let trimmed = trimTrailingWhitespace(before)

        // Bracket expansion: only when the closer sits immediately after the
        // caret/selection (`{| }` keeps the plain behaviour).
        let afterIndex = selection.location + selection.length
        if let last = trimmed.last, let close = AutoClosePairs.openToClose[last],
           afterIndex < ns.length,
           ns.substring(with: NSRange(location: afterIndex, length: 1)) == String(close) {
            let firstPart = "\n" + leading + unit
            let replacement = firstPart + "\n" + leading
            return IndentEdit(
                range: selection,
                replacement: replacement,
                selection: NSRange(location: selection.location + (firstPart as NSString).length, length: 0)
            )
        }

        let colonOpens: Bool
        switch languageIdentifier?.lowercased() {
        case nil: colonOpens = true
        case "markdown": colonOpens = false
        // Plain Text is prose (`Note:`) or code not classified yet: an untitled
        // buffer is ranked only after about three lines, and `def f():` on its
        // first line must still indent.
        case "": colonOpens = startsWithPythonBlockKeyword(trimmed)
        default: colonOpens = true
        }
        var newIndent = leading
        if let last = trimmed.last, "{[(".contains(last) || (last == ":" && colonOpens) {
            newIndent += unit
        }

        let replacement = "\n" + newIndent
        let repLen = (replacement as NSString).length
        return IndentEdit(
            range: selection,
            replacement: replacement,
            selection: NSRange(location: selection.location + repLen, length: 0)
        )
    }

    // MARK: Helpers

    private static let pythonBlockKeywords: Set<Substring> = [
        "def", "class", "if", "elif", "else", "for", "while", "try", "except",
        "finally", "with", "match", "case", "async",
    ]

    /// Whether `line`'s first word is a Python compound-statement keyword
    /// (case-sensitive, so the prose "For example:" does not match).
    static func startsWithPythonBlockKeyword(_ line: String) -> Bool {
        let body = line.drop { $0 == " " || $0 == "\t" }
        return pythonBlockKeywords.contains(body.prefix { $0.isLetter || $0 == "_" })
    }

    /// One indentation unit: `width` spaces, or a single tab.
    public static func indentUnit(width: Int, usesSpaces: Bool) -> String {
        usesSpaces ? String(repeating: " ", count: max(0, width)) : "\t"
    }

    private static func indentLines(ns: NSString, selection: NSRange, unit: String) -> IndentEdit {
        let block = ns.lineRange(for: selection)
        var result = ""
        for line in splitLines(ns.substring(with: block)) {
            result += lineHasContent(line) ? unit + line : line
        }
        let newLen = (result as NSString).length
        return IndentEdit(
            range: block,
            replacement: result,
            selection: NSRange(location: block.location, length: newLen)
        )
    }

    /// Splits a block of text into lines, each retaining its line terminator.
    private static func splitLines(_ text: String) -> [String] {
        let ns = text as NSString
        var lines: [String] = []
        var index = 0
        while index < ns.length {
            let range = ns.lineRange(for: NSRange(location: index, length: 0))
            lines.append(ns.substring(with: range))
            index = range.location + range.length
        }
        return lines
    }

    /// Removes at most one indent level from the front of `line`.
    private static func removeLeadingIndent(_ line: String, width: Int) -> String {
        let ns = line as NSString
        if ns.length > 0, ns.substring(to: 1) == "\t" {
            return ns.substring(from: 1)
        }
        var removed = 0
        while removed < ns.length && removed < width {
            if ns.substring(with: NSRange(location: removed, length: 1)) == " " {
                removed += 1
            } else {
                break
            }
        }
        return ns.substring(from: removed)
    }

    /// True when the line contains any character other than its terminator.
    private static func lineHasContent(_ line: String) -> Bool {
        let ns = line as NSString
        var length = ns.length
        while length > 0 {
            let c = ns.substring(with: NSRange(location: length - 1, length: 1))
            if c == "\n" || c == "\r" { length -= 1 } else { break }
        }
        return length > 0
    }

    /// Leading run of spaces / tabs in `line`.
    private static func leadingWhitespace(of line: String) -> String {
        let ns = line as NSString
        var end = 0
        while end < ns.length {
            let c = ns.substring(with: NSRange(location: end, length: 1))
            if c == " " || c == "\t" { end += 1 } else { break }
        }
        return ns.substring(to: end)
    }

    private static func trimTrailingWhitespace(_ text: String) -> String {
        let ns = text as NSString
        var end = ns.length
        while end > 0 {
            let c = ns.substring(with: NSRange(location: end - 1, length: 1))
            if c == " " || c == "\t" || c == "\n" || c == "\r" { end -= 1 } else { break }
        }
        return ns.substring(to: end)
    }
}

// MARK: - NSTextView subclass

/// Editor text view enforcing the "plain text is the only truth" rule and the
/// project's Tab / Shift-Tab / auto-indent behaviour. All text mutation goes
/// through the undo-aware `insertText(_:replacementRange:)` path; the view
/// itself holds no indent logic beyond dispatching to `IndentEngine`.
public final class EditorTextView: NSTextView {
    /// Diagnostics tap for the KARU_SCROLLTEST hook (see `drawBackground`).
    /// Always nil in production.
    public static var scrollProbeLog: ((String) -> Void)?

    /// Diagnostics tap for the KARU_DOTTEST hook: one line per indent dot the
    /// draw pass paints, with its provenance. Always nil in production.
    public static var dotProbeLog: ((String) -> Void)?

    /// Indentation configuration source (per-language widths, spaces vs tabs).
    public var indentSettings = IndentSettings()

    /// Language identifier used to look up the indent width (e.g. "html").
    public var languageIdentifier: String = ""

    /// Indent unit inferred from the document's actual content by
    /// `IndentDetector`, or `nil` when detection was inconclusive. Set by
    /// `EditorWindowController` on open / language change (never per keystroke).
    /// Takes precedence over the language default but yields to an explicit
    /// UserDefaults width override.
    public var detectedIndentUnit: Int? {
        didSet {
            guard oldValue != detectedIndentUnit else { return }
            needsDisplay = true
        }
    }

    /// Line height of every Karu text surface (editor windows and the
    /// scratchpad), as a multiple of the font's natural line height.
    public static let lineHeightMultiple: CGFloat = 1.15

    /// Loosens `textView`'s line spacing to `lineHeightMultiple`. Applied via
    /// the *default* paragraph style + typing attributes only — never written
    /// into the text storage — so the "don't pre-store per-line attributes"
    /// rule (ARCHITECTURE.md §3) holds and highlighting's temporary attributes
    /// stay untouched.
    @MainActor
    public static func applyLineSpacing(to textView: NSTextView) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = lineHeightMultiple
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes[.paragraphStyle] = paragraph
    }

    /// Indent width to use for rainbow drawing and the Tab key, honouring the
    /// VS Code-style precedence: explicit UserDefaults override →
    /// content-detected unit → built-in language default.
    public var effectiveIndentWidth: Int {
        if !indentSettings.hasExplicitWidth(for: languageIdentifier),
           let detected = detectedIndentUnit {
            return detected
        }
        return indentSettings.width(for: languageIdentifier)
    }

    /// Optional completion popup hook. Held weakly and consulted only in
    /// `keyDown` / `mouseDown`; when unset (or inactive) it adds no per-keystroke
    /// cost beyond a nil / bool check.
    public weak var completionKeyHandler: CompletionKeyHandler?

    /// URL cache consulted on ⌘-click (T15.6). Weak: owned by the window
    /// controller, which registers it on the text storage observer hub. When
    /// `nil` a ⌘-click is just a click.
    public weak var linkDetector: LinkDetector?

    /// Fired for each in-progress selection change while the mouse is still
    /// dragging. AppKit tracks a drag via `stillSelecting: true`, which
    /// suppresses `NSTextView.didChangeSelectionNotification` until mouse-up —
    /// so without this hook the status bar's selection count only appears after
    /// release. The window controller wires this to a status-bar-only refresh.
    public var liveSelectionChanged: (() -> Void)?

    public override func setSelectedRanges(_ ranges: [NSValue],
                                           affinity: NSSelectionAffinity,
                                           stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if stillSelecting { liveSelectionChanged?() }
    }

    /// Folding layer queried while drawing the collapsed-block background
    /// highlight. Weak: owned by the window controller. When `nil` the editor
    /// draws no fold decorations. Nothing is stored per line — the folded header
    /// set is re-queried each draw (it is tiny), keeping to the "painted, not
    /// resident" rule.
    public weak var foldProvider: FoldStatusProviding?

    /// Shared newline index, used only to map a folded header's 1-based line
    /// number to its character offset so the background bar can be placed.
    /// Weak: owned by the window controller / gutter.
    public weak var lineIndex: LineIndex?

    /// Whether indent-rainbow blocks are drawn. Defaults from UserDefaults key
    /// `editor.indentRainbow` (on when unset). Toggling triggers a redraw.
    public var indentRainbowEnabled: Bool = IndentRainbow.defaultEnabled {
        didSet {
            guard oldValue != indentRainbowEnabled else { return }
            needsDisplay = true
        }
    }

    /// Whether the highlighter colours brackets by pair depth (H3). Defaults
    /// from UserDefaults key `editor.bracketPairColours` (on when unset).
    /// A change is posted (`BracketPairs.didChangeNotification`, this view as
    /// the object) for this view's `HighlightEngine`, which repaints.
    public var bracketPairColoursEnabled: Bool = BracketPairs.defaultEnabled {
        didSet {
            guard oldValue != bracketPairColoursEnabled else { return }
            NotificationCenter.default.post(name: BracketPairs.didChangeNotification, object: self)
        }
    }

    /// Whether auto-closing brackets / quotes and selection-wrapping are active.
    /// Defaults from UserDefaults key `editor.autoClosePairs` (on when unset).
    /// Pure state flag — no redraw needed, it only gates the input overrides.
    public var autoClosePairsEnabled: Bool = AutoClosePairs.defaultEnabled

    // MARK: Caret scroll margin (G3)

    /// Whether keyboard / programmatic scrolling keeps a third of the viewport
    /// below the caret and two lines above it, with a third of the viewport of
    /// blank space after the last line. Defaults from UserDefaults key
    /// `editor.caretScrollMargin` (on when unset). Off is AppKit's plain
    /// behaviour: no extra scrolling, no extra space.
    public var caretScrollMarginEnabled: Bool = CaretScrollMargin.defaultEnabled {
        didSet {
            guard oldValue != caretScrollMarginEnabled else { return }
            updateBottomOverscroll()
        }
    }

    /// True between mouse-down and mouse-up in this view: clicks, drag
    /// selection and autoscroll keep AppKit's minimal scrolling.
    private var isTrackingMouse = false

    /// Blank space currently added after the last line, in points (even, so
    /// it splits into two whole halves). The text container inset is
    /// symmetric — its height pads both top and bottom of the frame — so the
    /// space is added as `appliedOverscroll / 2` to the inset height and the
    /// same half is taken back off `textContainerOrigin`: the text stays where
    /// it was and only the bottom padding grows. The gutter, indent dots and
    /// every other decoration position themselves from `textContainerOrigin`.
    private(set) var appliedOverscroll: CGFloat = 0

    public override var textContainerOrigin: NSPoint {
        let origin = super.textContainerOrigin
        guard appliedOverscroll > 0 else { return origin }
        return NSPoint(x: origin.x, y: origin.y - appliedOverscroll / 2)
    }

    /// Scrolls `range` visible the AppKit way, then — for keyboard edits,
    /// arrow keys and programmatic jumps — extends the target downward by a
    /// third of the viewport and upward by two lines (one each in a viewport
    /// under six lines) and scrolls that visible too. Only the target range's
    /// own line fragments are queried; AppKit's call has already laid them out.
    /// Falls back to the plain behaviour while the mouse is down, when the
    /// range plus margins is taller than the viewport, and while an input
    /// method is composing. AppKit calls this from inside `setMarkedText`; on
    /// a text view still on TextKit 2, reading `layoutManager` there converts
    /// it to TextKit 1 mid-composition and drops the marked text, so the
    /// commit is inserted a second time. The app's editor is on TextKit 1
    /// from window setup, but composition is left alone regardless; the
    /// commit's own scroll applies the margin once the marked text is gone.
    public override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        guard caretScrollMarginEnabled, !isTrackingMouse, !hasMarkedText() else { return }
        // The scroll view's insets can change without the clip view's frame
        // changing; a no-op when the space already fits.
        updateBottomOverscroll()
        guard let shown = unobscuredClipRect, let target = lineRect(for: range) else { return }
        let visible = visibleRect
        let viewport = NSRect(x: visible.minX, y: shown.minY, width: visible.width, height: shown.height)
        guard let rect = CaretScrollMargin.scrollRect(target: target, visible: viewport,
                                                      lineHeight: marginLineHeight) else { return }
        scrollToVisible(rect)
    }

    /// The clip view's bounds less its content insets, in this view's
    /// coordinates: what the user can actually see. macOS 26 gives the
    /// editor's scroll view a 16 pt bottom inset on its own (`bounds` and
    /// `documentVisibleRect` both still include it), and AppKit's own
    /// scrolling, `scrollToVisible` included, keeps content clear of it.
    private var unobscuredClipRect: NSRect? {
        guard let clip = enclosingScrollView?.contentView else { return nil }
        let insets = clip.contentInsets
        var rect = clip.bounds
        rect.origin.y += insets.top
        rect.size.height = max(0, rect.height - insets.top - insets.bottom)
        return rect
    }

    /// One line's height for the margins: the font's line height at the
    /// editor's line spacing.
    private var marginLineHeight: CGFloat {
        guard let layoutManager, let font else { return 0 }
        return (layoutManager.defaultLineHeight(for: font) * Self.lineHeightMultiple).rounded(.up)
    }

    /// View-space rect spanning the line fragments of `range`'s first and last
    /// characters (the extra fragment for a caret after a final newline).
    /// Character-indexed queries only: no whole-document glyph count.
    private func lineRect(for range: NSRange) -> NSRect? {
        guard let layoutManager else { return nil }
        let length = (string as NSString).length
        let start = min(max(0, range.location), length)
        let end = min(max(start, NSMaxRange(range) - 1), length)
        guard var rect = fragmentRect(atCharacter: start, length: length, layoutManager: layoutManager) else {
            return nil
        }
        if end != start, let last = fragmentRect(atCharacter: end, length: length, layoutManager: layoutManager) {
            rect = rect.union(last)
        }
        let origin = textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func fragmentRect(atCharacter index: Int, length: Int, layoutManager: NSLayoutManager) -> NSRect? {
        if index < length {
            let glyph = layoutManager.glyphIndexForCharacter(at: index)
            return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        // Caret at the very end: the empty last line after a trailing newline
        // (or of an empty document) is the extra fragment; otherwise the end
        // sits on the last character's line.
        let extra = layoutManager.extraLineFragmentRect
        if !extra.isEmpty { return extra }
        guard length > 0 else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: length - 1)
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    /// Re-sizes the blank space after the last line to a third of the
    /// viewport (zero when the setting is off). Called when the clip view's
    /// size changes (window resize, run panel, find bar) and on toggling.
    func updateBottomOverscroll() {
        // `viewportHeight`: the clip view's own height, which the frame is
        // compared with below. `shownHeight`: less the scroll view's content
        // insets — the part a third of which stays free.
        let viewportHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        let shownHeight = unobscuredClipRect?.height ?? 0
        let wanted = caretScrollMarginEnabled ? CaretScrollMargin.bottomOverscroll(visibleHeight: shownHeight) : 0
        let diff = wanted - appliedOverscroll
        guard diff != 0 else { return }
        let inset = textContainerInset
        let baseHeight = inset.height - appliedOverscroll / 2
        appliedOverscroll = wanted
        // Setting the inset invalidates the cached container origin; the
        // override above then takes the added half back off.
        textContainerInset = NSSize(width: inset.width, height: baseHeight + wanted / 2)
        // The inset does not resize the frame by itself. Grow / shrink it by
        // the difference, as the next layout pass would; when the frame was
        // only as tall as the viewport (a short document) let AppKit size it
        // from the text instead, so a document that fits stays unscrollable
        // unless the added space really pushes it past the viewport.
        let oldHeight = frame.height
        setFrameSize(NSSize(width: frame.width, height: max(0, oldHeight + diff)))
        if oldHeight <= viewportHeight + 0.5 || frame.height <= viewportHeight + 0.5 {
            sizeToFit()
        }
        needsDisplay = true
    }

    public override func viewWillMove(toSuperview newSuperview: NSView?) {
        if let clip = superview as? NSClipView {
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: clip)
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipFrameDidChange(_:)),
                                               name: NSView.frameDidChangeNotification, object: clip)
        updateBottomOverscroll()
    }

    @objc private func clipFrameDidChange(_ note: Notification) {
        updateBottomOverscroll()
    }

    // MARK: Indent rainbow drawing

    /// A frame-size change means the layout geometry moved underneath pixels
    /// that were painted for the previous geometry (T15.10, round three): the
    /// user's screen held indent bands at one line pitch and text at another —
    /// two layout generations composited together. TextKit re-invalidates the
    /// *glyph* regions after a layout shift, but background decorations painted
    /// outside them (the rainbow's leading-area rows) are not covered, so any
    /// geometry change now repaints the whole visible area. Cheap: AppKit only
    /// ever draws the visible portion, and a height change is a low-frequency
    /// event (an added line, a re-wrap) that already redraws most of it.
    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    /// Completes layout for everything about to be drawn *before* any draw pass
    /// reads it (T15.10, round four). The KARU_SCROLLTEST probe caught draw
    /// passes running while the dirty region's layout was still incomplete: the
    /// lazy (`WithoutAdditionalLayout`) walk then paints the band short of what
    /// the text will occupy, and the shortfall is never repainted — the user's
    /// "perfect on open, gaps appear as I scroll, they move with more
    /// scrolling". `viewWillDraw` is the sanctioned place to perform layout;
    /// covering the prepared-content overdraw region keeps layer tiles honest
    /// too.
    public override func viewWillDraw() {
        if let layoutManager, let container = textContainer {
            // Expanded by a generous margin: `ensureLayout(forBoundingRect:)`
            // stops at the rect's edge, while the draw pass includes the line
            // *straddling* it — the probe measured exactly that one-line
            // shortfall. 200 pt ≈ eight lines of slack; layout clamps to the
            // text end, so over-asking costs nothing.
            let target = preparedContentRect.union(visibleRect).insetBy(dx: 0, dy: -200)
            layoutManager.ensureLayout(forBoundingRect: target, in: container)
        }
        super.viewWillDraw()
    }

    /// Draws the indent-rainbow dots behind the visible text. Viewport-only:
    /// only the lines intersecting `rect` are recomputed and painted (nothing
    /// is stored per line). Layout queries in every draw helper use the
    /// `WithoutAdditionalLayout` variants: triggering layout *inside* a draw
    /// pass can shift fragments that were already painted this cycle without
    /// AppKit knowing to repaint them (documented TextKit guidance). By the
    /// time any of them runs, `viewWillDraw` has completed layout for the whole
    /// drawable area, so the lazy queries are complete *and* nothing can shift
    /// mid-draw.
    public override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        // Fold highlights draw independently of the indent rainbow toggle.
        drawFoldedHeaders(in: rect)
        // Invisible / dangerous-character warning boxes: always on, storage-free,
        // viewport-only (drawn every frame from a fresh scan).
        drawUnicodeAlerts(in: rect)
        // CSS colour swatches: storage-free, viewport-only, CSS-only.
        drawColorSwatches(in: rect)
        guard indentRainbowEnabled,
              let layoutManager,
              let container = textContainer else { return }

        let ns = string as NSString
        guard ns.length > 0 else { return }

        let width = effectiveIndentWidth
        let origin = textContainerOrigin

        // Character range covering the dirty rect, expanded to whole lines.
        let glyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let endChar = min(charRange.location + charRange.length, ns.length)

        // Scroll-probe instrumentation (KARU_SCROLLTEST): compares what this
        // pass can see without triggering layout against what full layout would
        // give — a mismatch during a scroll strip means the band is painted
        // short. Nil in production; costs one optional check.
        if let log = EditorTextView.scrollProbeLog {
            let forcing = layoutManager.glyphRange(forBoundingRect: rect, in: container)
            let fChars = layoutManager.characterRange(forGlyphRange: forcing, actualGlyphRange: nil)
            let boundsY = enclosingScrollView?.contentView.bounds.origin.y ?? -1
            log("dirty=\(rect) boundsY=\(boundsY) lazy=\(charRange) forced=\(fChars) equal=\(NSEqualRanges(charRange, fChars))")
        }

        drawIndentGuides(from: charRange.location, to: endChar, ns: ns,
                         layoutManager: layoutManager, container: container)

        // Level-coloured indent dots — the rainbow's final form (T15.10, user
        // decision after four rounds against background fills). An area fill
        // spans the whole line fragment, including the leading rows *between*
        // glyph areas — exactly the region AppKit's invalidation machinery
        // does not guarantee to repaint in step with the text, which is where
        // every generation of hairline gap came from. A dot lives inside its
        // own glyph's cell: same region, same invalidation, same redraw as the
        // text itself, so the entire artifact class is structurally gone.
        // Every leading whitespace character gets one dot in its level's
        // colour — spaces *and* tabs (tabs used to rely on the fill alone).
        let diameter = IndentRainbow.dotDiameter(forFontSize: font?.pointSize ?? NSFont.systemFontSize)
        var loc = ns.lineRange(for: NSRange(location: min(charRange.location, ns.length - 1), length: 0)).location
        // `<` is load-bearing (T15.12): with `<=`, a document without a trailing
        // newline gets one extra iteration at loc == ns.length, where lineRange
        // re-resolves to the last line but `loc + column` reaches past the end —
        // the glyph mapping clamps those ranges to the final character, stacking
        // every indent column's dot right after the last glyph as one stray dot.
        while loc < endChar {
            let lineRange = ns.lineRange(for: NSRange(location: loc, length: 0))
            // Folded-away lines collapse to zero-height fragments; painting
            // their indent dots would squeeze stray marks onto the fold
            // boundary row.
            if let foldProvider, let lineIndex,
               foldProvider.isLineHidden(lineIndex.lineNumber(forOffset: loc)) {
                let next = lineRange.location + lineRange.length
                if next <= loc { break }
                loc = next
                continue
            }
            // Only the leading whitespace is read (a 10 MB single-line file
            // would otherwise be copied on every draw pass).
            let leading = ns.substring(with: NSRange(
                location: lineRange.location,
                length: min(IndentRainbow.leadingWhitespace(in: ns, lineRange: lineRange).length,
                            Self.indentScanLimit)))
            for block in IndentRainbow.blocks(forLine: leading, indentWidth: width) {
                IndentRainbow.dotColor(forLevel: block.level).setFill()
                for column in block.columnRange {
                    let charRange = NSRange(location: loc + column, length: 1)
                    let gRange = layoutManager.glyphRange(forCharacterRange: charRange,
                                                          actualCharacterRange: nil)
                    var charRect = layoutManager.boundingRect(forGlyphRange: gRange, in: container)
                    charRect.origin.x += origin.x
                    charRect.origin.y += origin.y
                    let dotRect = NSRect(x: charRect.midX - diameter / 2,
                                         y: charRect.midY - diameter / 2,
                                         width: diameter, height: diameter)
                    if let log = EditorTextView.dotProbeLog {
                        log("dot lineStart=\(lineRange.location) col=\(column) level=\(block.level) rect=\(dotRect)")
                    }
                    NSBezierPath(ovalIn: dotRect).fill()
                }
            }

            let next = lineRange.location + lineRange.length
            if next <= loc { break } // guard against zero-length final line
            loc = next
        }
    }

    /// Leading whitespace read per line for the dots and the guides: deeper
    /// indentation than this is not decorated.
    static let indentScanLimit = 512

    /// Lines searched on either side of a blank line for the content lines
    /// that decide its guides (`IndentRainbow.guideCount`).
    static let indentGuideNeighbourLimit = 200

    /// Horizontal offsets of the indent guides of the line at `lineRange`
    /// from the left edge of the first column, or nil for a blank line.
    /// Arithmetic only (space advance and the paragraph style's tab stops):
    /// no layout query, so it is safe for lines outside the laid-out area.
    func indentGuideOffsets(ofLine lineRange: NSRange, in ns: NSString) -> [CGFloat]? {
        let lead = IndentRainbow.leadingWhitespace(in: ns, lineRange: lineRange)
        if lead.isBlank { return nil }
        guard lead.length > 0, let font else { return [] }
        let leading = ns.substring(with: NSRange(location: lineRange.location,
                                                 length: min(lead.length, Self.indentScanLimit)))
        let style = defaultParagraphStyle ?? NSParagraphStyle.default
        let stops = style.tabStops.map(\.location)
        let interval = style.defaultTabInterval > 0 ? style.defaultTabInterval : 28
        return IndentRainbow.guideOffsets(
            leading: leading, indentWidth: effectiveIndentWidth,
            spaceAdvance: (" " as NSString).size(withAttributes: [.font: font]).width,
            nextTabStop: { x in
                stops.first(where: { $0 > x + 0.001 }) ?? (floor(x / interval + 0.001) + 1) * interval
            })
    }

    /// Draws the indent guides (H2, docs/REFERENCE-COLOURS-AND-BRACKETS-PLAN.md):
    /// a one-point neutral vertical line at the left edge of each indent
    /// level of every line in `start..<endChar` (whole lines), VS Code style.
    /// A blank line takes its guides from the content lines around it
    /// (`IndentRainbow.guideCount`), so a guide runs through the blank lines
    /// of a block.
    ///
    /// Storage-free and viewport-only like the dots. A guide that continues
    /// over consecutive lines is filled as **one** rectangle, so there is no
    /// seam between rows inside a draw pass, and it spans whole line
    /// fragments (the folded-header bar's geometry). Horizontal positions are
    /// arithmetic; the only layout queries are the lines' fragment rects, in
    /// the `withoutAdditionalLayout` form (`viewWillDraw` has laid the area
    /// out).
    private func drawIndentGuides(from start: Int, to endChar: Int, ns: NSString,
                                  layoutManager: NSLayoutManager, container: NSTextContainer) {
        guard ns.length > 0, start < endChar else { return }
        let origin = textContainerOrigin
        let left = origin.x + container.lineFragmentPadding
        let offside = IndentRainbow.offsideLanguages.contains(languageIdentifier.lowercased())
        IndentRainbow.guideColor.setFill()

        // Guides still open at the previous line: x and the y they start at.
        var runs: [(x: CGFloat, top: CGFloat)] = []
        var bottom: CGFloat = 0
        func close(from index: Int) {
            guard index < runs.count else { return }
            for run in runs[index...] where bottom > run.top {
                let rect = NSRect(x: run.x, y: run.top, width: 1, height: bottom - run.top)
                backingAlignedRect(rect, options: [.alignMinXNearest, .alignWidthNearest,
                                                   .alignMinYNearest, .alignMaxYNearest]).fill()
            }
            runs.removeSubrange(index...)
        }

        // Nearest content lines around the current position, for blank lines.
        var above: [CGFloat]?
        var aboveKnown = false
        var below: [CGFloat]?
        var belowValidBefore = -1   // `below` describes the first content line at or after this offset
        func contentAbove(_ loc: Int) -> [CGFloat]? {
            var at = loc
            for _ in 0..<Self.indentGuideNeighbourLimit where at > 0 {
                let range = ns.lineRange(for: NSRange(location: at - 1, length: 0))
                if let offsets = indentGuideOffsets(ofLine: range, in: ns) { return offsets }
                at = range.location
            }
            return nil
        }
        func contentBelow(_ loc: Int) -> (offsets: [CGFloat]?, at: Int) {
            var at = loc
            for _ in 0..<Self.indentGuideNeighbourLimit where at < ns.length {
                let range = ns.lineRange(for: NSRange(location: at, length: 0))
                if let offsets = indentGuideOffsets(ofLine: range, in: ns) { return (offsets, range.location) }
                let next = NSMaxRange(range)
                if next <= at { break }
                at = next
            }
            return (nil, at)
        }

        var loc = ns.lineRange(for: NSRange(location: min(start, ns.length - 1), length: 0)).location
        while loc < endChar {
            let lineRange = ns.lineRange(for: NSRange(location: loc, length: 0))
            let next = NSMaxRange(lineRange)
            defer { loc = next }
            if next <= loc { break }

            var offsets: [CGFloat]
            if let own = indentGuideOffsets(ofLine: lineRange, in: ns) {
                offsets = own
                above = own
                aboveKnown = true
            } else {
                if !aboveKnown {
                    above = contentAbove(loc)
                    aboveKnown = true
                }
                if loc >= belowValidBefore {
                    let found = contentBelow(next)
                    below = found.offsets
                    belowValidBefore = found.at
                }
                let count = IndentRainbow.guideCount(above: above?.count, below: below?.count, offside: offside)
                let source = (above?.count ?? 0) >= count ? above : below
                offsets = Array((source ?? []).prefix(count))
            }

            // Folded-away lines are zero-height fragments: no guide, and the
            // guides above them end there.
            if let foldProvider, let lineIndex,
               foldProvider.isLineHidden(lineIndex.lineNumber(forOffset: loc)) {
                close(from: 0)
                continue
            }

            let firstGlyph = layoutManager.glyphIndexForCharacter(at: lineRange.location)
            let lastGlyph = layoutManager.glyphIndexForCharacter(at: max(lineRange.location, next - 1))
            let firstRect = layoutManager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil,
                                                           withoutAdditionalLayout: true)
            let lastRect = lastGlyph == firstGlyph ? firstRect
                : layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil,
                                                 withoutAdditionalLayout: true)
            let top = firstRect.minY + origin.y
            let lineBottom = lastRect.maxY + origin.y
            guard lineBottom > top else {
                close(from: 0)
                continue
            }

            // Keep the guides that continue at the same x from the row right
            // above; end the others and open the new ones.
            var keep = 0
            if abs(top - bottom) < 0.5 {
                while keep < min(runs.count, offsets.count), abs(runs[keep].x - (left + offsets[keep])) < 0.01 {
                    keep += 1
                }
            }
            close(from: keep)
            for offset in offsets[keep...] { runs.append((left + offset, top)) }
            bottom = lineBottom
        }
        close(from: 0)
    }

    /// Paints a faint accent-coloured bar across every currently-folded header
    /// line intersecting `rect`, with a trailing "⋯" indicator (VS Code style)
    /// just past the end of the header text. Viewport-only and
    /// storage-free: the (tiny) folded-header set is re-queried each draw and
    /// each bar is positioned from the shared `LineIndex` + layout manager;
    /// nothing is retained. Same safe path as the indent rainbow — this is the
    /// text view's own `drawBackground`, never a sibling view's `draw` override.
    private func drawFoldedHeaders(in rect: NSRect) {
        guard let provider = foldProvider,
              let lineIndex,
              let layoutManager,
              textContainer != nil else { return }
        let headers = provider.foldedHeaderLines()
        guard !headers.isEmpty else { return }

        let ns = string as NSString
        guard ns.length > 0 else { return }
        let origin = textContainerOrigin
        let barColor = NSColor.controlAccentColor.withAlphaComponent(0.08)
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]

        for header in headers where header >= 1 && header <= lineIndex.lineCount {
            // A header can itself be hidden inside a wider fold (fold-all nests);
            // its fragment is zero-height, so bar and "⋯" would smear onto the
            // fold boundary row.
            guard provider.isLineHidden(header) == false else { continue }
            let lineStart = lineIndex.offsetRange(ofLine: header).lowerBound
            // A folded header always has hidden lines below it, so it is never
            // the final empty line; still guard defensively.
            guard lineStart < ns.length else { continue }

            let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineStart)
            let fragRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            var barRect = fragRect
            barRect.origin.x = origin.x
            barRect.origin.y += origin.y
            guard barRect.intersects(rect) else { continue }

            // Full-width bar.
            barRect.origin.x = bounds.minX
            barRect.size.width = bounds.width
            barColor.setFill()
            barRect.fill()

            // "⋯" hint just past the header text.
            let usedRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let hint = "\u{22EF}" as NSString  // ⋯
            let hintSize = hint.size(withAttributes: hintAttrs)
            let hintX = usedRect.maxX + origin.x + 12
            let hintY = fragRect.midY + origin.y - hintSize.height / 2
            hint.draw(at: NSPoint(x: hintX, y: hintY), withAttributes: hintAttrs)
        }
    }

    // MARK: Invisible / dangerous character alerts (T12.10)

    /// Orange warning-box stroke, resolved per appearance (a touch brighter in
    /// dark mode so it reads over a dark page).
    private static let unicodeAlertColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.24, alpha: 0.95)
            : NSColor(srgbRed: 0.85, green: 0.45, blue: 0.0, alpha: 0.95)
    }

    /// Draws a rounded orange stroke box around every invisible / dangerous
    /// character in the dirty rect. Viewport-only and storage-free: the visible
    /// character range is scanned fresh (`UnicodeAlert.scan`) each draw and each
    /// box is positioned from the layout manager; nothing is retained. Zero-width
    /// characters (glyph width 0) get a minimum 4pt box so the mark is visible.
    private func drawUnicodeAlerts(in rect: NSRect) {
        guard let layoutManager, let container = textContainer else { return }
        let ns = string as NSString
        guard ns.length > 0 else { return }

        let glyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let hits = UnicodeAlert.scan(text: string, range: charRange)
        guard !hits.isEmpty else { return }

        let origin = textContainerOrigin
        Self.unicodeAlertColor.setStroke()
        for hit in hits {
            let gRange = layoutManager.glyphRange(forCharacterRange: hit.range, actualCharacterRange: nil)
            var box = layoutManager.boundingRect(forGlyphRange: gRange, in: container)
            box.origin.x += origin.x
            box.origin.y += origin.y
            // Zero-width scalars render as an empty rect; give them a visible width.
            if box.width < 4 {
                box.origin.x -= (4 - box.width) / 2
                box.size.width = 4
            }
            let framed = box.insetBy(dx: 0.5, dy: 0.5)
            guard framed.width > 0, framed.height > 0 else { continue }
            let path = NSBezierPath(roundedRect: framed, xRadius: 2, yRadius: 2)
            path.lineWidth = 1
            path.stroke()
        }
    }

    // MARK: CSS colour swatches (T12.15)

    /// Paints an 8×8pt rounded swatch just before every CSS colour literal in the
    /// dirty rect, but only while the CSS language is active. Viewport-only and
    /// storage-free: the visible character range is scanned fresh
    /// (`ColorDecorator.colorMatches`) each draw and each swatch is positioned
    /// from the layout manager; nothing is retained. A 0.5pt separator stroke
    /// keeps white / transparent swatches legible over the page.
    private func drawColorSwatches(in rect: NSRect) {
        guard languageIdentifier == "css",
              let layoutManager, let container = textContainer else { return }
        let ns = string as NSString
        guard ns.length > 0 else { return }

        let glyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let matches = ColorDecorator.colorMatches(in: string, range: charRange)
        guard !matches.isEmpty else { return }

        let origin = textContainerOrigin
        let size: CGFloat = 8
        for match in matches {
            let gRange = layoutManager.glyphRange(forCharacterRange: match.range, actualCharacterRange: nil)
            var box = layoutManager.boundingRect(forGlyphRange: gRange, in: container)
            box.origin.x += origin.x
            box.origin.y += origin.y
            let swatch = NSRect(x: box.minX - size - 2,
                                y: box.midY - size / 2,
                                width: size, height: size)
            guard swatch.width > 0, swatch.height > 0 else { continue }
            let path = NSBezierPath(roundedRect: swatch, xRadius: 2, yRadius: 2)
            NSColor(srgbRed: match.color.r, green: match.color.g,
                    blue: match.color.b, alpha: match.color.a).setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }

    // MARK: Format Document chord

    /// Pure predicate for the Format Document chord (⌥⇧F). Factored out so it
    /// can be unit-tested without a live event.
    ///
    /// AppKit's menu matching for Option-bearing key equivalents is unreliable
    /// (the event's `characters` are already remapped by Option, e.g. "Ï"), so
    /// the chord can slip past the menu and land in `keyDown` as literal text.
    /// We match on `charactersIgnoringModifiers`, which still reflects Shift —
    /// hence the `lowercased()` comparison against "f".
    static func isFormatDocumentChord(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> Bool {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.option), flags.contains(.shift),
              !flags.contains(.command), !flags.contains(.control) else {
            return false
        }
        return charactersIgnoringModifiers?.lowercased() == "f"
    }

    // MARK: Line-operation chords

    /// Pure predicate mapping an Option-bearing arrow chord to the matching line
    /// operation, or `nil` when it is not one. Like the Format Document chord,
    /// Option-without-Command equivalents are unreliable through AppKit's menu
    /// matching (T12.1), so these are intercepted in `keyDown` instead — the menu
    /// items exist only for discoverability.
    ///
    /// `⌥↑` / `⌥↓` move lines; `⌥⇧↑` / `⌥⇧↓` copy lines. Any chord carrying
    /// Command or Control returns `nil` (⌘⇧K, Delete Line, is a reliable menu
    /// equivalent and needs no interception). Arrow keys arrive with the
    /// function-key scalars U+F700 (up) / U+F701 (down) in
    /// `charactersIgnoringModifiers`.
    static func lineOperationChord(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers chars: String?
    ) -> Selector? {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.option),
              !flags.contains(.command), !flags.contains(.control) else {
            return nil
        }
        guard let scalar = chars?.unicodeScalars.first else { return nil }
        let shift = flags.contains(.shift)
        switch scalar {
        case UnicodeScalar(NSUpArrowFunctionKey)!:
            return shift ? #selector(EditorWindowController.copyLinesUp(_:))
                         : #selector(EditorWindowController.moveLinesUp(_:))
        case UnicodeScalar(NSDownArrowFunctionKey)!:
            return shift ? #selector(EditorWindowController.copyLinesDown(_:))
                         : #selector(EditorWindowController.moveLinesDown(_:))
        default:
            return nil
        }
    }

    /// ⌘⏎ (VS Code "Insert Line Below"): plain Command + Return with none of
    /// Option / Control / Shift, regardless of where the caret sits on the line.
    /// Return arrives as "\r" in `charactersIgnoringModifiers`; the keypad Enter
    /// key sends U+0003 and is accepted as the same gesture.
    static func isInsertLineBelowChord(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers chars: String?
    ) -> Bool {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command),
              !flags.contains(.option), !flags.contains(.control), !flags.contains(.shift) else {
            return false
        }
        return chars == "\r" || chars == "\u{3}"
    }

    // MARK: Fold chord (⌘K prefix, VS Code style)

    /// One decision of the ⌘K fold-chord state machine.
    enum ChordStep: Equatable {
        /// ⌘K pressed with no prefix active — arm the prefix and swallow the key.
        case enterPrefix
        /// ⌘K ⌘0 — fold the whole document.
        case foldAll
        /// ⌘K ⌘J — unfold the whole document.
        case unfoldAll
        /// Not a chord key: clear any prefix and let normal handling run.
        case cancelAndHandle
        /// Esc while the prefix is armed: clear it and swallow the key.
        case cancelAndSwallow
    }

    /// Pure state machine for the VS Code-style ⌘K prefix chord (hold ⌘, press K,
    /// then 0 to fold-all or J to unfold-all). Factored out so every branch is
    /// unit-testable without a live event.
    ///
    /// - `prefixActive`: whether ⌘K has already armed the prefix.
    /// - `modifiers` / `charactersIgnoringModifiers`: the incoming key event.
    static func chordStep(
        prefixActive: Bool,
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers chars: String?
    ) -> ChordStep {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        // A plain ⌘ + <letter/digit> with none of Option / Control / Shift.
        let isCleanCommand = flags.contains(.command)
            && !flags.contains(.option) && !flags.contains(.control) && !flags.contains(.shift)
        let key = chars?.lowercased()

        guard prefixActive else {
            return (isCleanCommand && key == "k") ? .enterPrefix : .cancelAndHandle
        }
        // Prefix armed.
        if chars == "\u{1B}" { return .cancelAndSwallow } // Esc
        if isCleanCommand {
            if key == "0" { return .foldAll }
            if key == "j" { return .unfoldAll }
        }
        return .cancelAndHandle
    }

    /// Whether the ⌘K fold-chord prefix is currently armed. Transient (a single
    /// Bool), reset the moment the next key resolves the chord.
    // `lazy`: NSTextView.init(frame:) chains to init(frame:textContainer:), and Swift
    // runs inline property initialisers once per designated initialiser, so a
    // plain `let` here was created twice and the first instance leaked (F13).
    private lazy var shortcutRouter = ShortcutRouter()

    public override func resignFirstResponder() -> Bool {
        shortcutRouter.reset()
        let resigned = super.resignFirstResponder()
        // The editor lost focus (find bar, title rename…): close the popup.
        if resigned { completionKeyHandler?.dismissCompletion() }
        return resigned
    }

    private func handleFoldChord(_ event: NSEvent, preferMenu: Bool = false) -> Bool {
        guard !hasMarkedText() else { return false }
        return shortcutRouter.handle(event, scope: .editor, sender: self, preferMenu: preferMenu) { [weak self] command in
            // Show Completions is this view's own action (M17 T17.6): run it
            // here rather than through the responder chain.
            guard let self, command.action == "showCompletions:" else { return false }
            self.showCompletions(nil)
            return true
        }
    }

    /// The chord's second key, ⌘0, doubles as View ▸ Actual Size's menu key
    /// equivalent — and menu matching runs during the key-equivalent pass,
    /// *before* `keyDown` ever fires. So with the prefix armed, ⌘0 was eaten by
    /// the menu (resetting the font) and the chord never completed (user bug,
    /// 2026-07-28). Views get the key-equivalent pass ahead of the menu, so the
    /// chord machine must run here; `keyDown` keeps its own copy for keys that
    /// never enter this pass (plain Esc). Without the prefix armed, ⌘0 / ⌘J
    /// fall through unchanged — Actual Size keeps working.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only when the editor itself has focus — a ⌘K typed into the find bar
        // must not arm the fold prefix.
        if window?.firstResponder === self, handleFoldChord(event, preferMenu: true) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Completion key routing

    /// Give an active completion popup first refusal on navigation keys, then
    /// let the normal input path run and notify the popup of the keystroke so it
    /// can open / refilter / dismiss. Zero overhead when no handler is attached.
    ///
    /// Input-method composition owns every key (M17 T17.6, plan §5.6): while
    /// the view has marked text nothing is intercepted — arrows, Return, Tab,
    /// Esc, Space and digits all reach the input method — and the key that
    /// commits the composition does not trigger a popup. A key that *starts*
    /// a composition closes the popup instead of refreshing it.
    public override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            completionKeyHandler?.dismissCompletion()
            passKeyDownToSuper(event)
            return
        }
        if let handler = completionKeyHandler,
           handler.isCompletionActive, handler.handleCompletionKeyDown(event) { return }
        if handleFoldChord(event) { return }
        passKeyDownToSuper(event)
        if hasMarkedText() {
            completionKeyHandler?.dismissCompletion()
        } else {
            completionKeyHandler?.textViewDidInsertKey(event)
        }
    }

    /// Tests only: replaces `super.keyDown` (the input-method / key-binding
    /// path) so a test can observe that a key was passed through, or play
    /// the input method's part, independent of the machine's input source.
    var superKeyDownForTesting: ((NSEvent) -> Void)?

    private func passKeyDownToSuper(_ event: NSEvent) {
        if let hook = superKeyDownForTesting { hook(event) } else { super.keyDown(with: event) }
    }

    /// Composition started or changed: no completion popup may cover the
    /// input method's candidate window (plan §1 IME defect).
    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if hasMarkedText() { completionKeyHandler?.dismissCompletion() }
    }

    // MARK: Manual completion (M17 T17.6, plan §5.1)

    /// The current event, for telling a plain Esc apart (tests inject one).
    var currentEventProvider: () -> NSEvent? = { NSApp?.currentEvent }

    /// A key-down of Esc without ⌘ / ⌥ / ⌃ / ⇧.
    static func isPlainEscape(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown, event.keyCode == 53 else { return false }
        return event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }

    /// AppKit's completion action (⌥⎋, F5) opens Karu's list, never the
    /// system's word list. A plain Esc never becomes a request even where a
    /// key binding routes it here (plan §14.5): it only closes an open popup.
    public override func complete(_ sender: Any?) {
        if Self.isPlainEscape(currentEventProvider()) {
            completionKeyHandler?.dismissCompletion()
            return
        }
        requestManualCompletion()
    }

    /// Edit ▸ Show Completions (rebindable in the shortcut settings).
    @objc public func showCompletions(_ sender: Any?) {
        requestManualCompletion()
    }

    private func requestManualCompletion() {
        // Never during composition: the input method owns the caret area.
        guard !hasMarkedText(), isEditable else { return }
        completionKeyHandler?.requestManualCompletion()
    }

    public override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(showCompletions(_:)) {
            return isEditable && completionKeyHandler?.isCompletionAvailable == true
        }
        return super.validateMenuItem(menuItem)
    }

    // MARK: Logical line start / end (⌘← / ⌘→, T14.2)

    /// Target offset for ⌘← with VS Code Home semantics: first press goes to
    /// the line's first non-whitespace character; pressing there again toggles
    /// to column 0. "Line" is the *logical* line (paragraph), so soft wrapping
    /// from a narrow window never changes where the caret lands.
    static func smartLineStart(text: String, caret: Int) -> Int {
        let ns = text as NSString
        let clamped = max(0, min(caret, ns.length))
        let line = ns.lineRange(for: NSRange(location: clamped, length: 0))
        var firstNonWS = line.location
        while firstNonWS < line.location + line.length {
            let c = ns.character(at: firstNonWS)
            if c == 0x20 || c == 0x09 { firstNonWS += 1 } else { break }
        }
        return clamped == firstNonWS ? line.location : firstNonWS
    }

    /// Target offset for ⌘→: the logical line's end, before its terminator.
    static func smartLineEnd(text: String, caret: Int) -> Int {
        let ns = text as NSString
        let clamped = max(0, min(caret, ns.length))
        let line = ns.lineRange(for: NSRange(location: clamped, length: 0))
        var end = line.location + line.length
        while end > line.location {
            let c = ns.character(at: end - 1)
            if c == 0x0A || c == 0x0D { end -= 1 } else { break }
        }
        return end
    }

    // ⌘←/⌘→ default to the *visual* line ends, so a soft-wrapped long line
    // sends the caret mid-content depending on window width (user feedback).
    // Route them to the logical line instead; the ⇧ variants extend the
    // selection from its non-moving end to the same targets.

    public override func moveToLeftEndOfLine(_ sender: Any?) {
        let target = Self.smartLineStart(text: string, caret: selectedRange().location)
        setSelectedRange(NSRange(location: target, length: 0))
        scrollRangeToVisible(NSRange(location: target, length: 0))
    }

    public override func moveToRightEndOfLine(_ sender: Any?) {
        let caret = selectedRange()
        let target = Self.smartLineEnd(text: string, caret: caret.location + caret.length)
        setSelectedRange(NSRange(location: target, length: 0))
        scrollRangeToVisible(NSRange(location: target, length: 0))
    }

    public override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        let selection = selectedRange()
        let target = Self.smartLineStart(text: string, caret: selection.location)
        let upper = selection.location + selection.length
        setSelectedRange(NSRange(location: min(target, upper), length: max(0, upper - target)))
    }

    public override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) {
        let selection = selectedRange()
        let target = Self.smartLineEnd(text: string, caret: selection.location + selection.length)
        setSelectedRange(NSRange(location: selection.location,
                                 length: max(0, target - selection.location)))
    }

    /// Clicking in the text dismisses an open completion popup — and a ⌘-click
    /// that lands on a detected URL opens it instead of moving the caret
    /// (T15.6). Every other click, ⌘ or not, behaves exactly as before: the
    /// detector only answers for a point inside a link's own glyphs.
    public override func mouseDown(with event: NSEvent) {
        completionKeyHandler?.dismissCompletion()
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let url = linkDetector?.url(atPoint: convert(event.locationInWindow, from: nil)) {
            NSWorkspace.shared.open(url)
            return
        }
        // AppKit tracks the click / drag inside `super.mouseDown` until
        // mouse-up; scrolling during it keeps the plain behaviour (G3).
        let wasTracking = isTrackingMouse
        isTrackingMouse = true
        defer { isTrackingMouse = wasTracking }
        if let hook = superMouseDownForTesting { hook(event) } else { super.mouseDown(with: event) }
    }

    /// Tests only: replaces `super.mouseDown` (AppKit's tracking loop, which
    /// waits for a real mouse-up) so a test can play its part.
    var superMouseDownForTesting: ((NSEvent) -> Void)?

    // MARK: Plain-text paste & drop

    /// True only while `paste(_:)` posts its text-did-change notification.
    private(set) var isPasting = false

    /// Always coerce pasted content to plain text, discarding rich attributes.
    public override func paste(_ sender: Any?) {
        // Explicit plain-text paste. Delegating to `pasteAsPlainText` broke on
        // macOS 26 beta (26A5388g): combined with our `readablePasteboardTypes`
        // restriction its internal type negotiation resolves to nothing and the
        // paste silently no-ops (user bug, 2026-07-22). Reading the pasteboard
        // ourselves and inserting through the undo channel removes the
        // dependency on that private pipeline entirely — and "plain text is the
        // only truth" is enforced by construction.
        let pb = NSPasteboard.general
        let plain = pb.string(forType: .string)
            ?? (pb.readObjects(forClasses: [NSAttributedString.self], options: nil)?
                    .first as? NSAttributedString)?.string
        guard let plain, !plain.isEmpty else { NSSound.beep(); return }
        let target = selectedRange()
        guard shouldChangeText(in: target, replacementString: plain) else { return }
        textStorage?.replaceCharacters(
            in: target, with: NSAttributedString(string: plain, attributes: typingAttributes))
        // Lets the window's change handler tell a paste from typing (a paste
        // is ranked for a language at once, typing after a pause).
        isPasting = true
        didChangeText()
        isPasting = false
        setSelectedRange(NSRange(location: target.location + (plain as NSString).length, length: 0))
        // Replacing storage directly skips AppKit's own post-paste scroll: a
        // multi-line paste at the bottom edge left the caret out of view.
        scrollRangeToVisible(selectedRange())
    }

    /// Restrict paste *and* drag-and-drop reads to plain strings so rich text
    /// can never enter the storage.
    public override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    // MARK: Auto-close pairs (T12.6)

    /// Intercepts single-character insertion to auto-close brackets / quotes,
    /// wrap a selection, or step over an existing closer.
    ///
    /// Guards first (falling straight through to `super`) when: auto-close is
    /// off, an input method is mid-composition (`hasMarkedText()` — CJK input
    /// must never be disturbed), the payload is not exactly one character, or the
    /// character is not one we pair. Every mutation goes through the undo-aware
    /// `shouldChangeText` → `replaceCharacters` → `didChangeText` channel so the
    /// change coalesces into the undo stack and fires the usual notifications.
    /// Longest caret-line prefix (UTF-16 units) handed to `AutoClosePairs.decide`.
    static let linePrefixLimit = 4_096

    public override func insertText(_ string: Any, replacementRange: NSRange) {
        // Extract the committed plain string from either payload form.
        let typed: String
        if let s = string as? String {
            typed = s
        } else if let attributed = string as? NSAttributedString {
            typed = attributed.string
        } else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }

        guard autoClosePairsEnabled, !hasMarkedText(), typed.count == 1 else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }

        // The range this insertion targets: an explicit replacement range if the
        // caller gave one, otherwise the current selection.
        let ns = self.string as NSString
        let target = (replacementRange.location != NSNotFound) ? replacementRange : selectedRange()
        let hasSelection = target.length > 0
        let before = character(at: target.location - 1, in: ns)
        let after = character(at: target.location + target.length, in: ns)

        // The caret line's text before the caret feeds the string-state and
        // prefix rules; only quotes need it, and never beyond this one line.
        // A caret further than `linePrefixLimit` into its line (a minified
        // file, single-line JSON) gets no prefix: `decide` then judges by the
        // adjacent characters alone instead of scanning megabytes per keystroke.
        var linePrefix: String?
        if !hasSelection, let ch = typed.first, AutoClosePairs.quotes.contains(ch),
           target.location <= ns.length {
            let lineStart = ns.lineRange(for: NSRange(location: target.location, length: 0)).location
            if target.location - lineStart <= Self.linePrefixLimit {
                linePrefix = ns.substring(with: NSRange(location: lineStart, length: target.location - lineStart))
            }
        }

        let decision = AutoClosePairs.decide(typed: typed,
                                             charBefore: before,
                                             charAfter: after,
                                             hasSelection: hasSelection,
                                             charBefore2: character(at: target.location - 2, in: ns),
                                             languageIdentifier: languageIdentifier,
                                             linePrefix: linePrefix)
        switch decision {
        case .passthrough:
            super.insertText(string, replacementRange: replacementRange)

        case .insertPair(let text, let caretOffset):
            guard shouldChangeText(in: target, replacementString: text) else { return }
            // Insert *attributed* text carrying typingAttributes: a plain-string
            // replaceCharacters inherits attributes from the preceding character,
            // and at the start of an empty document there is nothing to inherit —
            // the pair (and everything typed after it) fell back to the layout
            // manager's tiny default font (user bug: "[]" at document start).
            textStorage?.replaceCharacters(
                in: target, with: NSAttributedString(string: text, attributes: typingAttributes))
            didChangeText()
            setSelectedRange(NSRange(location: target.location + caretOffset, length: 0))

        case .wrap(let prefix, let suffix):
            let selected = ns.substring(with: target)
            let replacement = prefix + selected + suffix
            guard shouldChangeText(in: target, replacementString: replacement) else { return }
            textStorage?.replaceCharacters(
                in: target, with: NSAttributedString(string: replacement, attributes: typingAttributes))
            didChangeText()
            // Keep the original text selected, now sitting inside the delimiters.
            let inner = NSRange(location: target.location + (prefix as NSString).length,
                                length: (selected as NSString).length)
            setSelectedRange(inner)

        case .stepOver:
            // The closer is already there — just advance the caret past it.
            setSelectedRange(NSRange(location: target.location + 1, length: 0))
        }
    }

    /// Deletes both halves of an empty auto-inserted pair when backspacing with
    /// the caret between them (e.g. `(|)` → `|`). Guards identically to
    /// `insertText` (off / composing / non-caret selection) before consulting the
    /// pure `AutoClosePairs.shouldDeletePair` predicate.
    /// Range one backspace should delete when the caret sits in a line's
    /// leading spaces, or `nil` when default (single-character) handling
    /// applies. VS Code semantics (T14.10, user spec): the remaining indent
    /// snaps to the next lower multiple of `width` — with width 4, an
    /// 11-column indent deletes to 8, then 4, then 0 (and 9 → 8, not 5).
    /// Only pure-space prefixes qualify; a tab (or any text) before the caret
    /// falls back to the default so a tab deletes as itself.
    static func indentBackspaceRange(text: String, caret: Int, width: Int) -> NSRange? {
        guard width > 1 else { return nil }
        let ns = text as NSString
        guard caret > 0, caret <= ns.length else { return nil }
        let lineStart = ns.lineRange(for: NSRange(location: caret, length: 0)).location
        let column = caret - lineStart
        guard column > 0 else { return nil }
        for i in lineStart..<caret where ns.character(at: i) != 0x20 {
            return nil
        }
        let target = ((column - 1) / width) * width
        return NSRange(location: lineStart + target, length: column - target)
    }

    public override func deleteBackward(_ sender: Any?) {
        // Indent-aware backspace runs first (independent of the auto-close
        // toggle): a caret in leading spaces snaps back one indent level.
        if !hasMarkedText() {
            let selection = selectedRange()
            if selection.length == 0,
               let indentRange = Self.indentBackspaceRange(text: string,
                                                           caret: selection.location,
                                                           width: effectiveIndentWidth),
               indentRange.length > 1 {
                guard shouldChangeText(in: indentRange, replacementString: "") else { return }
                textStorage?.replaceCharacters(in: indentRange, with: "")
                didChangeText()
                setSelectedRange(NSRange(location: indentRange.location, length: 0))
                return
            }
        }
        guard autoClosePairsEnabled, !hasMarkedText() else {
            super.deleteBackward(sender)
            return
        }
        let selection = selectedRange()
        guard selection.length == 0, selection.location > 0 else {
            super.deleteBackward(sender)
            return
        }
        let ns = self.string as NSString
        let before = character(at: selection.location - 1, in: ns)
        let after = character(at: selection.location, in: ns)
        guard AutoClosePairs.shouldDeletePair(charBefore: before, charAfter: after) else {
            super.deleteBackward(sender)
            return
        }
        let pairRange = NSRange(location: selection.location - 1, length: 2)
        guard shouldChangeText(in: pairRange, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: pairRange, with: "")
        didChangeText()
        setSelectedRange(NSRange(location: pairRange.location, length: 0))
    }

    /// The `Character` at UTF-16 `index`, or `nil` when out of bounds. Used only
    /// to compare against ASCII brackets / quotes, so a lone surrogate half
    /// (decoded to U+FFFD) simply never matches.
    private func character(at index: Int, in ns: NSString) -> Character? {
        guard index >= 0, index < ns.length else { return nil }
        return Character(ns.substring(with: NSRange(location: index, length: 1)))
    }

    // MARK: Indentation key handling

    public override func insertTab(_ sender: Any?) {
        apply(IndentEngine.tab(
            text: string,
            selection: selectedRange(),
            width: currentWidth,
            usesSpaces: indentSettings.usesSpaces
        ))
    }

    public override func insertBacktab(_ sender: Any?) {
        apply(IndentEngine.shiftTab(
            text: string,
            selection: selectedRange(),
            width: currentWidth,
            usesSpaces: indentSettings.usesSpaces
        ))
    }

    public override func insertNewline(_ sender: Any?) {
        apply(IndentEngine.newline(
            text: string,
            selection: selectedRange(),
            width: currentWidth,
            usesSpaces: indentSettings.usesSpaces,
            languageIdentifier: languageIdentifier
        ))
    }

    // MARK: Applying edits

    private var currentWidth: Int {
        effectiveIndentWidth
    }

    /// Applies an `IndentEdit` through the standard input path so the change is
    /// coalesced into the undo stack and fires the usual change notifications.
    private func apply(_ edit: IndentEdit) {
        insertText(edit.replacement, replacementRange: edit.range)
        setSelectedRange(edit.selection)
    }
}
