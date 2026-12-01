import AppKit
import Testing
@testable import KaruCore

// G3 caret scroll margin: real editor windows (EditorWindowController, its
// scroll view, gutter and status bar), driven through the same action methods
// the key bindings call.

@MainActor
private final class MarginHarness {
    let controller: EditorWindowController
    let window: NSWindow
    let textView: EditorTextView
    let scrollView: NSScrollView

    /// Bottom content insets the window tests run with: none, and the 16 pt
    /// macOS 26 gives the editor's scroll view on its own (first seen on CI).
    nonisolated static let insets: [CGFloat] = [0, 16]

    /// `bottomInset` nil keeps whatever the system applies; a value pins the
    /// scroll view's bottom content inset to it.
    init(lines: Int = 300, contentHeight: CGFloat = 400, enabled: Bool = true, bottomInset: CGFloat? = nil) {
        _ = NSApplication.shared
        controller = EditorWindowController()
        window = controller.window!
        window.setContentSize(NSSize(width: 600, height: contentHeight))
        textView = controller.textViewForTesting as! EditorTextView
        scrollView = textView.enclosingScrollView!
        if let bottomInset {
            var insets = scrollView.contentInsets
            insets.bottom = bottomInset
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = insets
        }
        textView.caretScrollMarginEnabled = enabled
        textView.string = (1...lines).map { "line \($0)" }.joined(separator: "\n")
        settle()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
    }

    func close() { window.close() }

    func settle() {
        window.layoutIfNeeded()
        if let lm = textView.layoutManager, let tc = textView.textContainer { lm.ensureLayout(for: tc) }
    }

    /// The visible part of the document: the clip view's bounds less its
    /// content insets.
    var clip: NSRect { Self.unobscured(scrollView) }
    static func unobscured(_ scrollView: NSScrollView) -> NSRect {
        let insets = scrollView.contentView.contentInsets
        var rect = scrollView.contentView.bounds
        rect.origin.y += insets.top
        rect.size.height -= insets.top + insets.bottom
        return rect
    }
    var length: Int { (textView.string as NSString).length }
    /// For failure messages: what the scroll view looks like on this system.
    var geometry: String {
        "bounds \(scrollView.contentView.bounds) shown \(clip) insets \(scrollView.contentView.contentInsets) frame \(textView.frame)"
    }

    /// Height of one line fragment.
    var lineHeight: CGFloat {
        let lm = textView.layoutManager!
        return lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height
    }

    /// The caret's line fragment in text-view coordinates.
    var caretRect: NSRect {
        let lm = textView.layoutManager!
        let location = textView.selectedRange().location
        let rect: NSRect
        if location < length {
            rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: location), effectiveRange: nil)
        } else if !lm.extraLineFragmentRect.isEmpty {
            rect = lm.extraLineFragmentRect
        } else {
            rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: length - 1), effectiveRange: nil)
        }
        let origin = textView.textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Largest scroll offset the clip view allows.
    var maxScrollY: CGFloat {
        let clipView = scrollView.contentView
        let far = NSRect(origin: NSPoint(x: clipView.bounds.minX, y: 1e7), size: clipView.bounds.size)
        return clipView.constrainBoundsRect(far).minY
    }

    /// The G3 bound: caret bottom no lower than two thirds of the viewport
    /// plus one line.
    func caretWithinTwoThirds(_ slack: CGFloat = 0.5) -> Bool {
        caretRect.maxY <= clip.minY + clip.height * 2 / 3 + lineHeight + slack
    }

    func caretFullyVisible() -> Bool {
        caretRect.minY >= clip.minY - 0.5 && caretRect.maxY <= clip.maxY + 0.5
    }
}

/// AppKit's own behaviour for comparison: a plain `NSTextView` configured like
/// the editor (font, inset, line spacing), in a scroll view of the same size.
@MainActor
private final class ControlHarness {
    let window: NSWindow
    let textView: NSTextView
    let scrollView: NSScrollView

    init(matching editor: MarginHarness) {
        let size = editor.scrollView.frame.size
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        textView = NSTextView(frame: NSRect(origin: .zero, size: editor.textView.frame.size))
        textView.isRichText = false
        textView.font = editor.textView.font
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 6, height: 8)
        EditorTextView.applyLineSpacing(to: textView)
        scrollView.documentView = textView
        window.contentView = scrollView
        // Same content insets as the editor's scroll view has on this system
        // (none on macOS 27, a bottom inset on macOS 26); left to itself this
        // one would get the window's bottom-corner safe area instead.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = editor.scrollView.contentView.contentInsets
        scrollView.contentView.contentInsets = editor.scrollView.contentView.contentInsets
        textView.string = editor.textView.string
        textView.layoutManager!.ensureLayout(for: textView.textContainer!)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
    }

    var clip: NSRect { MarginHarness.unobscured(scrollView) }
}

@Suite("Caret scroll margin", .serialized)
@MainActor
struct CaretScrollMarginTests {

    // MARK: Pure geometry

    @Test func marginsFollowTheViewportSize() {
        let normal = CaretScrollMargin.margins(visibleHeight: 600, lineHeight: 20)
        #expect(normal.above == 40)
        #expect(normal.below == 200)
        // Under six lines: one line each way.
        let small = CaretScrollMargin.margins(visibleHeight: 100, lineHeight: 20)
        #expect(small.above == 20 && small.below == 20)
        #expect(CaretScrollMargin.bottomOverscroll(visibleHeight: 378) == 126)
        #expect(CaretScrollMargin.bottomOverscroll(visibleHeight: 400) == 132)
        #expect(CaretScrollMargin.bottomOverscroll(visibleHeight: 0) == 0)
        // A range taller than the viewport minus the margins: AppKit's behaviour.
        let visible = CGRect(x: 0, y: 0, width: 100, height: 600)
        #expect(CaretScrollMargin.scrollRect(target: CGRect(x: 0, y: 1000, width: 50, height: 400),
                                             visible: visible, lineHeight: 20) == nil)
        let rect = CaretScrollMargin.scrollRect(target: CGRect(x: 30, y: 1000, width: 5, height: 20),
                                                visible: visible, lineHeight: 20)
        #expect(rect == CGRect(x: 0, y: 960, width: 100, height: 260))
    }

    // MARK: Keyboard paths

    @Test(arguments: MarginHarness.insets) func returnAtTheEndKeepsTheCaretOffTheBottom(inset: CGFloat) {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        h.textView.moveToEndOfDocument(nil)
        for i in 0..<25 {
            h.textView.insertNewline(nil)
            #expect(h.caretWithinTwoThirds(), "Return \(i): caret \(h.caretRect) clip \(h.clip)")
            #expect(h.caretFullyVisible(), "Return \(i)")
        }
        // Typing on the new last line keeps the bound too.
        h.textView.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(h.caretWithinTwoThirds())
    }

    /// An input method composing at the document end: the marked text is
    /// replaced by the commit exactly once, and the commit gets the margin.
    /// (The failure the `hasMarkedText` guard prevents needs a text view still
    /// on TextKit 2; `CompletionIMETests.theKeyThatCommitsDoesNotOpenAPopup`
    /// has one and fails without the guard.)
    @Test(arguments: MarginHarness.insets) func compositionIsNotDisturbedAndTheCommitGetsTheMargin(inset: CGFloat) {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        h.textView.moveToEndOfDocument(nil)
        h.textView.insertNewline(nil)
        let before = h.textView.string
        let none = NSRange(location: NSNotFound, length: 0)
        h.textView.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0), replacementRange: none)
        #expect(h.textView.hasMarkedText())
        #expect(h.textView.string == before + "ceshi")
        h.textView.insertText("测试", replacementRange: none)
        #expect(!h.textView.hasMarkedText())
        #expect(h.textView.string == before + "测试")
        #expect(h.caretWithinTwoThirds())
        #expect(h.caretFullyVisible())
    }

    @Test(arguments: MarginHarness.insets) func moveToEndOfDocumentLeavesTheLastLineAtTwoThirds(inset: CGFloat) {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        h.textView.moveToEndOfDocument(nil)
        #expect(h.caretWithinTwoThirds(), "caret \(h.caretRect) clip \(h.clip)")
        // Not stuck to the bottom edge: about a third of the viewport below it.
        #expect(h.clip.maxY - h.caretRect.maxY >= h.clip.height / 3 - 2)
        #expect(h.caretFullyVisible())
    }

    @Test(arguments: MarginHarness.insets) func movingWithinTheUpperTwoThirdsDoesNotScroll(inset: CGFloat) {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        #expect(h.clip.minY == 0)
        // Down to the last line whose bottom edge is still above the
        // two-thirds line (the text starts 8 pt down): the view must stay put.
        let rows = Int((h.clip.height * 2 / 3 - 8) / h.lineHeight) - 1
        for _ in 0..<rows {
            h.textView.moveDown(nil)
            #expect(h.clip.minY == 0, "caret \(h.caretRect) \(h.geometry)")
        }
        // Further down, the view follows with the caret at two thirds.
        for _ in 0..<20 {
            h.textView.moveDown(nil)
            #expect(h.caretWithinTwoThirds())
        }
        #expect(h.clip.minY > 0)
    }

    @Test(arguments: MarginHarness.insets) func movingUpKeepsTwoLinesAboveTheCaret(inset: CGFloat) {
        let h = MarginHarness(lines: 120, bottomInset: inset)
        defer { h.close() }
        h.textView.moveToEndOfDocument(nil)
        var steps = 0
        while h.textView.selectedRange().location > 0, steps < 200 {
            h.textView.moveUp(nil)
            steps += 1
            if h.clip.minY > 0.5 {
                #expect(h.caretRect.minY - h.clip.minY >= 2 * h.lineHeight - 0.5,
                        "step \(steps): caret \(h.caretRect) clip \(h.clip)")
            }
            #expect(h.caretFullyVisible())
        }
        #expect(h.clip.minY == 0)
    }

    @Test(arguments: MarginHarness.insets) func findStyleJumpLandsWithinTwoThirds(inset: CGFloat) {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        let ns = h.textView.string as NSString
        let target = ns.range(of: "line 200")
        h.textView.setSelectedRange(target)
        h.textView.scrollRangeToVisible(target)
        #expect(h.caretWithinTwoThirds(), "caret \(h.caretRect) clip \(h.clip)")
        #expect(h.caretFullyVisible())
        // And back up: two lines stay above it.
        let up = ns.range(of: "line 20\n")
        h.textView.setSelectedRange(up)
        h.textView.scrollRangeToVisible(up)
        #expect(h.caretRect.minY - h.clip.minY >= 2 * h.lineHeight - 0.5)
    }

    @Test func tinyWindowKeepsTheCaretVisible() {
        let h = MarginHarness(contentHeight: 22 + 4 * 19)
        defer { h.close() }
        #expect(h.clip.height < 6 * h.lineHeight, "clip \(h.clip)")
        h.textView.moveToEndOfDocument(nil)
        #expect(h.caretFullyVisible())
        for i in 0..<10 {
            h.textView.insertNewline(nil)
            h.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(h.caretFullyVisible(), "step \(i): caret \(h.caretRect) clip \(h.clip)")
        }
        // Moving up through the middle of the document stays visible as well.
        for _ in 0..<15 {
            h.textView.moveUp(nil)
            #expect(h.caretFullyVisible())
        }
    }

    // MARK: Mouse

    /// A click on the bottom line: AppKit's tracking loop (played by the test
    /// hook, since a test process cannot feed it a real mouse-up) places the
    /// caret and scrolls it visible. With the mouse down nothing is extended,
    /// so the view stays put; the same call from the keyboard would scroll.
    @Test(arguments: MarginHarness.insets) func clickingTheBottomLineDoesNotScroll(inset: CGFloat) throws {
        let h = MarginHarness(bottomInset: inset)
        defer { h.close() }
        let lh = h.lineHeight
        let origin = h.textView.textContainerOrigin
        // The last fully visible line.
        let row = Int((h.clip.maxY - origin.y) / lh) - 1
        let y = origin.y + (CGFloat(row) + 0.5) * lh
        #expect(y + lh / 2 <= h.clip.maxY)
        let before = h.clip.origin
        let textView = h.textView
        textView.superMouseDownForTesting = { _ in
            let lm = textView.layoutManager!
            let glyph = lm.glyphIndex(for: NSPoint(x: 20 - origin.x, y: y - origin.y), in: textView.textContainer!)
            let index = lm.characterIndexForGlyph(at: glyph)
            let caret = NSRange(location: index, length: 0)
            textView.setSelectedRange(caret)
            textView.scrollRangeToVisible(caret)
        }
        defer { textView.superMouseDownForTesting = nil }
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: textView.convert(NSPoint(x: 20, y: y), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        textView.mouseDown(with: down)
        let ns = textView.string as NSString
        let clickedLine = ns.lineRange(for: NSRange(location: textView.selectedRange().location, length: 0))
        #expect(ns.substring(with: clickedLine).hasPrefix("line \(row + 1)"))
        #expect(h.clip.origin == before, "\(h.geometry)")
        // The same caret reached from the keyboard keeps a third below it.
        textView.scrollRangeToVisible(textView.selectedRange())
        #expect(h.clip.minY > before.y)
        #expect(h.caretWithinTwoThirds())
    }

    // MARK: Setting off = AppKit's behaviour

    @Test(arguments: MarginHarness.insets) func offMatchesPlainTextViewScrolling(inset: CGFloat) {
        let h = MarginHarness(enabled: false, bottomInset: inset)
        defer { h.close() }
        let c = ControlHarness(matching: h)
        defer { c.window.close() }
        #expect(h.textView.appliedOverscroll == 0)
        #expect(h.textView.textContainerInset == NSSize(width: 6, height: 8))
        #expect(h.clip.height == c.clip.height)

        var log: [(String, CGFloat, CGFloat)] = []
        func step(_ name: String, _ body: (NSTextView) -> Void) {
            body(h.textView)
            body(c.textView)
            log.append((name, h.clip.minY, c.clip.minY))
        }
        for _ in 0..<30 { step("down") { $0.moveDown(nil) } }
        for _ in 0..<10 { step("up") { $0.moveUp(nil) } }
        step("end") { $0.moveToEndOfDocument(nil) }
        for _ in 0..<5 { step("return") { $0.insertNewline(nil) } }
        for _ in 0..<40 { step("up") { $0.moveUp(nil) } }
        step("jump") { tv in
            let r = (tv.string as NSString).range(of: "line 150")
            tv.setSelectedRange(r)
            tv.scrollRangeToVisible(r)
        }
        step("top") { $0.moveToBeginningOfDocument(nil) }
        for entry in log {
            #expect(entry.1 == entry.2, "\(entry.0): editor \(entry.1) control \(entry.2)")
        }
        // No extra space: the furthest offset shows the last line at the bottom.
        let used = h.textView.layoutManager!.usedRect(for: h.textView.textContainer!).height
        #expect(abs(h.maxScrollY - (used + 16 - h.clip.height)) < 0.5)
        #expect(abs(h.textView.frame.height - c.textView.frame.height) < 0.5)
    }

    @Test(arguments: MarginHarness.insets) func onAddsAThirdOfTheViewportAfterTheLastLine(inset: CGFloat) {
        let h = MarginHarness(enabled: false, bottomInset: inset)
        defer { h.close() }
        let offMax = h.maxScrollY
        h.textView.caretScrollMarginEnabled = true
        h.settle()
        #expect(abs(h.maxScrollY - offMax - h.clip.height / 3) <= 2, "\(h.maxScrollY) vs \(offMax)")
        // The text itself did not move.
        #expect(h.textView.textContainerOrigin == NSPoint(x: 6, y: 8))
        // At the furthest offset the last line sits at two thirds (less the
        // 8 pt bottom padding the editor always had).
        h.textView.scrollToEndOfDocument(nil)
        let lastLine = h.textView.layoutManager!.usedRect(for: h.textView.textContainer!).maxY + 8
        #expect(abs((lastLine - h.clip.minY) - (h.clip.height * 2 / 3 - 8)) <= 2)

        // Resizing the window follows.
        h.window.setContentSize(NSSize(width: 600, height: 700))
        h.settle()
        let used = h.textView.layoutManager!.usedRect(for: h.textView.textContainer!).height
        #expect(abs(h.maxScrollY - (used + 16 + h.clip.height / 3 - h.clip.height)) <= 2,
                "clip \(h.clip) max \(h.maxScrollY)")

        // Off again: exactly the plain extent.
        h.textView.caretScrollMarginEnabled = false
        h.settle()
        #expect(h.textView.textContainerInset == NSSize(width: 6, height: 8))
        #expect(abs(h.maxScrollY - (used + 16 - h.clip.height)) < 0.5)
    }

    @Test func shortDocumentStaysUnscrolledWhenItFits() {
        let h = MarginHarness(lines: 3)
        defer { h.close() }
        #expect(h.maxScrollY == 0)
        h.textView.moveToEndOfDocument(nil)
        h.textView.insertNewline(nil)
        #expect(h.clip.minY == 0)
    }

    // MARK: Opening

    @Test func openingADocumentDoesNotScroll() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KaruMargin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("long.txt")
        try (1...400).map { "row \($0)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let controller = EditorWindowController()
        defer { controller.window?.close() }
        controller.window?.setContentSize(NSSize(width: 600, height: 400))
        let textView = controller.textViewForTesting as! EditorTextView
        textView.caretScrollMarginEnabled = true
        controller.load(url: url)
        controller.window?.layoutIfNeeded()
        controller.window?.displayIfNeeded()
        #expect(textView.enclosingScrollView?.contentView.bounds.minY == 0)
        #expect(textView.appliedOverscroll > 0)
        // Restoring a session at the top stays at the top too.
        controller.restoreSession(caret: 0, scrollY: 0)
        #expect(textView.enclosingScrollView?.contentView.bounds.minY == 0)
    }

    // MARK: Settings

    @Test func settingDefaultsOnAndTogglesOpenWindows() throws {
        let defaults = UserDefaults.standard
        let key = CaretScrollMargin.enabledKey
        #expect(key == "editor.caretScrollMargin")
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        #expect(CaretScrollMargin.defaultEnabled)
        #expect(EditorTextView().caretScrollMarginEnabled)

        let h = MarginHarness()
        defer { h.close() }
        let page = EditingSettingsPage()
        let button = try #require(Self.view("settings.caretScrollMargin", in: page.view) as? NSButton)
        #expect(button.state == .on)
        #expect(button.title == L10n.t(.prefCaretScrollMargin))
        button.performClick(nil)
        #expect(defaults.object(forKey: key) as? Bool == false)
        #expect(!CaretScrollMargin.defaultEnabled)
        #expect(!h.textView.caretScrollMarginEnabled)
        #expect(h.textView.appliedOverscroll == 0)
        button.performClick(nil)
        #expect(h.textView.caretScrollMarginEnabled)
        #expect(h.textView.appliedOverscroll > 0)
    }

    @Test func settingRoundTripsThroughExport() throws {
        let name = "KaruCaretMarginTests-\(UUID())"
        let source = TestDefaults.make(name)
        defer { source.removePersistentDomain(forName: name) }
        let targetName = name + "-target"
        let target = TestDefaults.make(targetName)
        defer { target.removePersistentDomain(forName: targetName) }

        #expect(SettingsArchive.boolKeys.contains(CaretScrollMargin.enabledKey))
        source.set(false, forKey: CaretScrollMargin.enabledKey)
        let model = ShortcutSettings(defaults: source)
        let data = try SettingsArchive.export(defaults: source, commands: model.commands)
        #expect(String(decoding: data, as: UTF8.self).contains("\"editor.caretScrollMargin\" : false"))
        let targetModel = ShortcutSettings(defaults: target)
        try SettingsArchive.apply(try SettingsArchive.decode(data, commands: targetModel.commands),
                                  defaults: target, shortcuts: targetModel)
        #expect(target.object(forKey: CaretScrollMargin.enabledKey) as? Bool == false)
    }

    @Test func labelIsLocalised() {
        #expect(L10n.string(.prefCaretScrollMargin, language: .en) == "Keep space below the cursor while typing")
        #expect(L10n.string(.prefCaretScrollMargin, language: .zhHans) == "键入时在光标下方保留空间")
        #expect(L10n.string(.prefCaretScrollMargin, language: .ja) == "入力中はカーソルの下に余白を保つ")
    }

    private static func view(_ identifier: String, in root: NSView) -> NSView? {
        if root.identifier?.rawValue == identifier { return root }
        for sub in root.subviews {
            if let hit = view(identifier, in: sub) { return hit }
        }
        return nil
    }
}
