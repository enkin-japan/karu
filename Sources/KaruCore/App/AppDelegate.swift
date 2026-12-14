import AppKit

public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowControllers: [EditorWindowController] = []

    /// The Settings window while it is open; created on demand, brought forward
    /// on later opens, and released after it closes so none of its pages,
    /// sheets or toolchain state stay resident.
    private var preferencesController: PreferencesWindowController?

    /// Sparkle updater (M11). Created in `applicationDidFinishLaunching` only
    /// when running from a bundled .app — the bare test/benchmark binary has no
    /// feed URL or signing key and must not start an updater.
    private var updateController: UpdateController?

    /// "What was open last time" list backing session restore (T14.8). Shared
    /// with every window this delegate creates; injectable so tests can isolate
    /// it in their own UserDefaults suite.
    var sessionStore = SessionStore()

    /// Unsaved-content backup shared by every window (T14.11): what a crash
    /// leaves behind and this delegate hands back at the next launch.
    /// Injectable so tests never touch the user's real drafts.
    var draftStore = DraftStore()

    /// True from the moment termination is approved. Windows consult it while
    /// closing: a close during quit keeps its session entry (so the file
    /// reopens next launch), a close by the user removes it.
    private(set) var isTerminating = false

    /// The always-available scratchpad (T15.1). While hidden this is an empty
    /// shell — a store plus two closures; the panel and its text view only exist
    /// between `show()` and `hide()`. Created lazily so a delegate built by a
    /// test that never launches the app pays nothing for it.
    lazy var scratchpadController = ScratchpadController()

    /// The global hot key that summons the scratchpad. Together with the status
    /// item below it is the only part of the feature that stays resident.
    private let hotKeyCenter = HotKeyCenter()

    /// Menu-bar item: reaches the scratchpad (and a new window / settings) while
    /// Karu has no window on screen — the counterpart of the "keep running after
    /// the last window closes" policy below.
    private var statusItem: NSStatusItem?

    /// KARU_INDEX_FOLDER probe index (diagnostic runs only; M17 T17.12).
    private var diagnosticIndex: WorkspaceIndex?

    public override init() {
        super.init()
        if let path = ProcessInfo.processInfo.environment["KARU_DIAGNOSTIC_DIRECTORY"],
           path.hasPrefix("/") {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            let suite = "dev.enkin.Karu.Diagnostics." + directory.lastPathComponent
            sessionStore = SessionStore(defaults: UserDefaults(suiteName: suite)!)
            // Each benchmark/snapshot starts fresh even when the previous
            // probe intentionally exited without application termination.
            sessionStore.clear()
            sessionStore.markCleanExit()
            draftStore = DraftStore(directory: directory.appendingPathComponent("Drafts"))
            scratchpadController = ScratchpadController(store: ScratchpadStore(
                directory: directory.appendingPathComponent("Scratchpad")))
        }
    }

    /// Applies the user's appearance choice before any window exists: a file
    /// opened from Finder is delivered (`application(_:open:)`) between this
    /// and `applicationDidFinishLaunching`, so applying it there could show
    /// one frame in the system appearance. The diagnostic hooks that force an
    /// appearance (KARU_INDENTTEST, KARU_GHOSTTEST, KARU_SNAPSHOT) assign it
    /// in `applicationDidFinishLaunching`, later, and so still win.
    public func applicationWillFinishLaunching(_ notification: Notification) {
        AppAppearance.applyStored()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if UpdateController.isSupported {
            updateController = UpdateController()
            // An update relaunch must restore the session even though the quit
            // it rides on is otherwise clean (T14.9).
            updateController?.willRelaunchForUpdate = { [sessionStore] in
                sessionStore.markUpdateRelaunch()
            }
        }
        NSApp.mainMenu = MainMenu.build()
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutsDidChange),
                                               name: ShortcutSettings.didChange, object: nil)
        // Run workspaces left behind by a crash (T16.3b). Directory listing
        // only, off the main thread; nothing stays resident.
        DispatchQueue.global(qos: .utility).async {
            RunWorkspace.purgeStale(olderThan: 24 * 60 * 60)
            // Toolchain downloads / extractions interrupted by a quit or crash
            // (T16.5). No install can be running yet at launch.
            ToolchainStore().purgeStaging()
        }
        // Project-folder index (M17 T17.12): loads the stored folders and, with
        // the module on, indexes them on its own utility queue. Diagnostic runs
        // (benchmarks, snapshots) never touch the user's folders; with
        // KARU_INDEX_FOLDER=<absolute path> they index that one folder into
        // <diagnostic dir>/Index with an isolated folder list (memory probes).
        let environment = ProcessInfo.processInfo.environment
        if let diagnostic = environment["KARU_DIAGNOSTIC_DIRECTORY"], diagnostic.hasPrefix("/") {
            if let folder = environment["KARU_INDEX_FOLDER"], folder.hasPrefix("/") {
                let directory = URL(fileURLWithPath: diagnostic, isDirectory: true)
                let suite = "dev.enkin.Karu.Diagnostics.Index." + directory.lastPathComponent
                let defaults = UserDefaults(suiteName: suite)!
                defaults.removePersistentDomain(forName: suite)
                let index = WorkspaceIndex(root: directory, store: ProjectFolderStore(defaults: defaults))
                index.start()
                index.addFolder(URL(fileURLWithPath: folder, isDirectory: true))
                diagnosticIndex = index
            }
        } else {
            WorkspaceIndex.shared.start()
        }
        // Workspace Symbols (T17.14) opens files through the Finder path
        // (de-duplicated against open windows).
        EditorWindowController.fileOpener = { [weak self] url in
            guard let self else { return nil }
            self.openFromFinder(url)
            return self.windowControllers.first { controller in
                controller.currentFileURL.map { UbiquitousFile.sameFile($0, url) } ?? false
            }
        }

        // Restore policy (T14.9, user decision): only an update relaunch or an
        // exit that never marked itself clean (crash / force quit) restores the
        // previous session; a normal quit-and-reopen starts fresh. Decided once
        // here, before any window opens; when not restoring, the leftover list
        // is dropped so stale entries can't resurface after a later crash.
        let shouldRestoreSession = sessionStore.beginSession()
        if !shouldRestoreSession {
            sessionStore.clear()
            // Belt and braces: a clean quit already wiped the drafts, so
            // anything still here is residue that must not resurface (T14.11).
            draftStore.clear()
        }

        // Rebuild the main menu in the new language on a live switch; open
        // windows and the preferences window re-pull their own strings via their
        // own observers.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languageDidChange),
            name: L10n.didChangeNotification,
            object: nil
        )

        // Open any existing file paths passed on the command line (used by
        // scripts/mem-benchmark.sh and handy for `open -a Karu file`);
        // arguments that are not existing files (e.g. -NSDebug flags) are
        // ignored. With no file arguments, start with one untitled window.
        let fileArgs = CommandLine.arguments.dropFirst().filter {
            !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0)
        }
        openStartupDocuments(fileURLs: fileArgs.map { URL(fileURLWithPath: $0) },
                             restoring: shouldRestoreSession)
        NSApp.activate(ignoringOtherApps: true)

        // Benchmark evidence hook (R11, scripts/mem-benchmark.sh):
        // KARU_BENCH_REPORT=<absolute path> writes which document the front
        // window shows and whether it is on screen (DiagnosticHost). Zero
        // cost when unset.
        if let reportPath = environment["KARU_BENCH_REPORT"], reportPath.hasPrefix("/") {
            MainActor.assumeIsolated {
                DiagnosticHost.scheduleBenchReport(to: reportPath) { [weak self] in
                    self?.windowControllers ?? []
                }
            }
        }

        // Scratchpad (T15.1). Installed after the windows exist so the status
        // item's own window can never be mistaken for the editor by the snapshot
        // hook below (it walks `NSApp.windows` in creation order).
        hotKeyCenter.start { [weak self] in
            MainActor.assumeIsolated { self?.scratchpadController.toggle() }
        }
        MainActor.assumeIsolated {
            // Graduating a note hands the new file back here, where it opens in a
            // normal editor window through the same path Finder uses.
            scratchpadController.openInEditor = { [weak self] url in self?.openFromFinder(url) }
        }
        installStatusItem()
        // A rebound hot key must take effect at once (and relabel the status-bar
        // menu, which spells the binding out).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotKeyDidChange),
            name: HotKeyCenter.didChangeNotification,
            object: nil
        )

        // Fold-rendering diagnostics hook (T13.9, used by visual-smoke.sh):
        // KARU_FOLDTEST=all|current[:<line>] performs the fold shortly after
        // launch so KARU_SNAPSHOT captures the folded rendering, and
        // KARU_FOLDTEST_GEO dumps per-line fragment geometry. Fold rendering
        // proved environment-sensitive (the unit rig's typesetter breaks lines
        // at .null glyphs, the app's fuses them), so the regression guard must
        // run the real app. Zero cost when the variables are unset.
        if let foldTest = ProcessInfo.processInfo.environment["KARU_FOLDTEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let controller = self?.windowControllers.first else { return }
                if foldTest == "all" {
                    controller.foldAll(nil)
                } else if foldTest.hasPrefix("current") {
                    if let lineStr = foldTest.split(separator: ":").last, let line = Int(lineStr),
                       let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self) {
                        let ns = tv.string as NSString
                        var offset = 0
                        for _ in 1..<line { offset = ns.range(of: "\n", range: NSRange(location: offset, length: ns.length - offset)).location + 1 }
                        tv.setSelectedRange(NSRange(location: offset, length: 0))
                    }
                    controller.foldCurrentBlock(nil)
                }
                // Geometry dump shortly after the fold, before the snapshot.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self),
                          let lm = tv.layoutManager else { return }
                    let ns = tv.string as NSString
                    var out = ""
                    var idx = 0
                    var line = 1
                    while idx < ns.length {
                        let lineRange = ns.lineRange(for: NSRange(location: idx, length: 0))
                        let g = lm.glyphIndexForCharacter(at: lineRange.location)
                        var eff = NSRange()
                        let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: &eff)
                        let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
                        let fragChars = lm.characterRange(forGlyphRange: eff, actualGlyphRange: nil)
                        out += "L\(line) chars=\(NSStringFromRange(lineRange)) glyph=\(g) fragY=\(frag.origin.y) fragH=\(frag.size.height) usedW=\(used.size.width) fragChars=\(NSStringFromRange(fragChars))\n"
                        idx = NSMaxRange(lineRange)
                        line += 1
                    }
                    try? out.write(toFile: ProcessInfo.processInfo.environment["KARU_FOLDTEST_GEO"] ?? "/tmp/foldgeo.txt",
                                   atomically: true, encoding: .utf8)
                }
            }
        }

        // Scratchpad diagnostics hook (T15.1), same spirit as KARU_FOLDTEST: the
        // panel is a non-activating floating window whose whole point is what it
        // leaves behind (nothing) after hiding, and neither headless unit tests
        // nor a pixel snapshot can show that. KARU_SCRATCHTEST=show dumps the
        // built panel's state; =cycle types into it, hides it, and dumps proof
        // that the panel is gone while the text reached disk. Zero cost unset.
        if let scratchTest = ProcessInfo.processInfo.environment["KARU_SCRATCHTEST"] {
            let outPath = ProcessInfo.processInfo.environment["KARU_SCRATCHTEST_OUT"]
                ?? "/tmp/scratchtest.txt"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                self.scratchpadController.show()
                // KARU_SCRATCHTEST_FINDBAR=1: also open the find bar, so the
                // pixel capture can prove its layout (occlusion / clipping are
                // exactly what unit tests cannot see — T15.5 user reports).
                if ProcessInfo.processInfo.environment["KARU_SCRATCHTEST_FINDBAR"] == "1" {
                    self.scratchpadController.showFindBar()
                }
                if scratchTest == "cycle" {
                    if let tv = self.scratchpadController.diagnosticTextView {
                        tv.string = "scratch-cycle-proof"
                        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
                        tv.insertText(" typed", replacementRange: tv.selectedRange())
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        self.scratchpadController.hide()
                        let visible = NSApp.windows.filter { $0.isVisible }.count
                        var dump = "panelNil=\(self.scratchpadController.diagnosticPanel == nil)\n"
                        var stored = ""
                        if case .text(let text) = self.scratchpadController.store.load() { stored = text }
                        dump += "storeContent=\(String(stored.prefix(80)))\n"
                        dump += "windowsVisible=\(visible)\n"
                        try? dump.write(toFile: outPath, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
                    }
                } else if scratchTest == "save" {
                    // Save-sheet probe (T15.8): the ⌘S dialog used to run
                    // application-modal, and cooperative activation (macOS 14+)
                    // could leave it behind the active app's windows — the pad
                    // now hosts it as its own sheet. Proves the sheet attaches,
                    // becomes key *without* the app activating, and that the
                    // pad survives losing key status to it (unpinned hide guard).
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        self.scratchpadController.diagnosticTextView?.string = "save-probe"
                        self.scratchpadController.graduate()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            let panel = self.scratchpadController.diagnosticPanel
                            let sheet = panel?.attachedSheet
                            var dump = "sheetAttached=\(sheet != nil)\n"
                            dump += "sheetClass=\(sheet.map { String(describing: type(of: $0)) } ?? "nil")\n"
                            dump += "sheetIsKey=\(sheet?.isKeyWindow == true)\n"
                            dump += "sheetFrame=\(sheet?.frame ?? .zero)\n"
                            dump += "panelVisible=\(panel?.isVisible == true)\n"
                            dump += "appActive=\(NSApp.isActive)\n"
                            try? dump.write(toFile: outPath, atomically: true, encoding: .utf8)
                            // A modal sheet session is pending: `terminate` would
                            // hang on it (the KARU_GHOSTTEST lesson), exit hard.
                            exit(0)
                        }
                    }
                } else if scratchTest == "zoom" {
                    // Reproduces the zoom-key routing through the *real* event
                    // path (NSApp.sendEvent → menu / window key-equivalent
                    // matching), which is where the T15.4 bug lived: unit tests
                    // on the view's performKeyEquivalent passed while the menu
                    // stole the key in the running app.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        let editorBefore = EditorFontSettings().fontSize
                        let padBefore = self.scratchpadController.diagnosticTextView?.font?.pointSize ?? -1
                        if let panel = self.scratchpadController.diagnosticPanel,
                           let event = NSEvent.keyEvent(
                               with: .keyDown, location: .zero, modifierFlags: [.command],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: panel.windowNumber, context: nil,
                               characters: "=", charactersIgnoringModifiers: "=",
                               isARepeat: false, keyCode: 24) {
                            NSApp.sendEvent(event)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            var dump = "panelIsKey=\(self.scratchpadController.diagnosticPanel?.isKeyWindow == true)\n"
                            dump += "editorBefore=\(editorBefore) editorAfter=\(EditorFontSettings().fontSize)\n"
                            dump += "padBefore=\(padBefore) padAfter=\(self.scratchpadController.diagnosticTextView?.font?.pointSize ?? -1)\n"
                            try? dump.write(toFile: outPath, atomically: true, encoding: .utf8)
                            NSApp.terminate(nil)
                        }
                    }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        let panel = self.scratchpadController.diagnosticPanel
                        let text = self.scratchpadController.diagnosticTextView?.string ?? ""
                        // Narrow-width probe (T15.4): the find bar's required
                        // width equality used to drag its large intrinsic
                        // minimum onto the window. Asking for 280 and dumping
                        // what layout actually allows proves the minimum from
                        // the outside.
                        if ProcessInfo.processInfo.environment["KARU_SCRATCHTEST_NARROW"] == "1" {
                            panel?.setContentSize(NSSize(width: 280, height: 200))
                            panel?.layoutIfNeeded()
                        }
                        // Optional pixel proof: the pin-button regression (user
                        // report: "no pin visible") showed that what the panel
                        // *contains* and what it *shows* can differ — dump the
                        // real rendering when a path is given.
                        if let pngPath = ProcessInfo.processInfo.environment["KARU_SCRATCHTEST_PNG"],
                           let view = panel?.contentView?.superview ?? panel?.contentView,
                           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: pngPath))
                        }
                        var dump = "panelVisible=\(panel?.isVisible == true)\n"
                        dump += "frameW=\(panel?.frame.width ?? -1)\n"
                        dump += "contentFitting=\(panel?.contentView?.fittingSize ?? .zero)\n"
                        if let sub = panel?.contentView?.subviews {
                            for v in sub { dump += "sub=\(type(of: v)) frame=\(v.frame) hidden=\(v.isHidden) fitting=\(v.fittingSize)\n" }
                        }
                        dump += "title=\(panel?.title ?? "")\n"
                        dump += "titlebarAccessories=\(panel?.titlebarAccessoryViewControllers.count ?? -1)\n"
                        dump += "panelLevel=\(panel?.level.rawValue ?? -1)\n"
                        dump += "styleMask=\(panel?.styleMask.rawValue ?? 0)\n"
                        dump += "textLen=\((text as NSString).length)\n"
                        // Proves the pad's font size is its own (T15.3): it must
                        // follow `scratchpad.fontSize`, not the editor's key.
                        dump += "fontSize=\(self.scratchpadController.diagnosticTextView?.font?.pointSize ?? -1)\n"
                        dump += "text=\(String(text.prefix(80)))\n"
                        dump += "hotkeyStatus=\(self.hotKeyCenter.lastStatus)\n"
                        dump += "hotkeyDisplay=\(self.hotKeyCenter.displayString)\n"
                        dump += "pinned=\(ScratchpadStore.isPinned())\n"
                        try? dump.write(toFile: outPath, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
                    }
                }
            }
        }

        // Link-recursion reproduction hook (T15.10): KARU_LINKTEST=<out-path>
        // reproduces the deterministic crash on a link-rich medium file — the
        // tool-tip refresh re-entered layout from the frame-change notification
        // until the stack overflowed. Fills the first window with ~250 KB of
        // linked lines, lets the detector scan, then resizes the window (the
        // notification storm). The un-fixed build dies before the dump exists;
        // a written dump *is* the pass. Zero cost unset.
        if let linkOut = ProcessInfo.processInfo.environment["KARU_LINKTEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                // ~260 KB on disk, through the *real* open path — the crash
                // needs the incremental layout a `load(url:)` document gets,
                // not a synchronously laid-out injected string.
                let path = NSTemporaryDirectory() + "karu-linktest.md"
                // Sized to *guarantee* layout holes at the 0.3 s scan: past the
                // 512 K noncontiguous threshold (a smaller file can finish
                // laying out before the debounce fires and dodge the bug), and
                // 1 900 links — under the detector's 2 000-link guard, which a
                // first attempt tripped, inadvertently disarming the crash.
                let filler = String(repeating: "中文正文内容一二三四五六七八九十", count: 20)
                let content = (1...1900).map { n in
                    "第\(n)行 https://example.com/page\(n) \(filler)"
                }.joined(separator: "\n")
                try? content.write(toFile: path, atomically: true, encoding: .utf8)
                self.openFromFinder(URL(fileURLWithPath: path))
                // 3 s: past the 0.3 s scan debounce, the tool-tip pass and the
                // layout that pass forces. The un-fixed build never gets here.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    let tv = self.windowControllers.first?.window?.contentView?
                        .firstSubview(ofType: NSTextView.self)
                    var dump = "alive=true\n"
                    dump += "windows=\(self.windowControllers.count)\n"
                    dump += "textLen=\((tv?.string as NSString?)?.length ?? -1)\n"
                    let counts = (tv as? EditorTextView)?.linkDetector?.diagnosticCounts
                    dump += "links=\(counts?.links ?? -1)\n"
                    dump += "toolTipRegions=\(counts?.toolTipRegions ?? -1)\n"
                    dump += "postsFrameNotifications=\(tv?.postsFrameChangedNotifications ?? false)\n"
                    try? dump.write(toFile: linkOut, atomically: true, encoding: .utf8)
                    exit(0)
                }
            }
        }

        // Session-ghost reproduction hook (T15.10): KARU_SESSIONTEST=<out-path>
        // reproduces "hand-closed windows return after a crash restore" — the
        // closing window's resign-key notification used to re-record the entry
        // `windowWillClose` had just removed. Opens two files, closes the *key*
        // window by hand (the will-close → resign-key order is the bug), then
        // exits crash-style (no clean-exit marker) and dumps the surviving
        // session entries: the closed file must not be among them. Zero cost
        // unset.
        if let sessionOut = ProcessInfo.processInfo.environment["KARU_SESSIONTEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                let dir = NSTemporaryDirectory()
                let pathA = dir + "karu-sessiontest-a.txt"
                let pathB = dir + "karu-sessiontest-b.txt"
                try? "content A".write(toFile: pathA, atomically: true, encoding: .utf8)
                try? "content B".write(toFile: pathB, atomically: true, encoding: .utf8)
                self.openFromFinder(URL(fileURLWithPath: pathA))
                self.openFromFinder(URL(fileURLWithPath: pathB))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    // B was opened last, so its window is key — exactly the
                    // window whose close used to resurrect its own entry.
                    let windowsBefore = self.windowControllers.count
                    let target = NSApp.keyWindow
                        ?? self.windowControllers.last?.window
                    let targetWasKey = target?.isKeyWindow == true
                    target?.performClose(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        let paths = self.sessionStore.entries().map(\.path)
                        var dump = "entries=\(paths.count)\n"
                        dump += "windowsBefore=\(windowsBefore) after=\(self.windowControllers.count)\n"
                        dump += "targetWasKey=\(targetWasKey)\n"
                        dump += "closedStillRecorded=\(paths.contains { $0.hasSuffix("karu-sessiontest-b.txt") })\n"
                        dump += "openStillRecorded=\(paths.contains { $0.hasSuffix("karu-sessiontest-a.txt") })\n"
                        try? dump.write(toFile: sessionOut, atomically: true, encoding: .utf8)
                        // Crash-style exit: the clean-exit marker stays false,
                        // so the next launch would restore from these entries.
                        exit(0)
                    }
                }
            }
        }

        // Scroll-strip probe (T15.10, round four): KARU_SCROLLTEST=<out-path>
        // opens the user's gap-reproducing file, page-jumps, then does a series
        // of small scrolls — logging, for every background draw pass, the lazy
        // (`WithoutAdditionalLayout`) versus forced glyph coverage of the dirty
        // rect. Any `equal=false` line is a pass that painted the band short of
        // what the text will occupy. Zero cost unset.
        if let scrollOut = ProcessInfo.processInfo.environment["KARU_SCROLLTEST"] {
            var lines: [String] = []
            EditorTextView.scrollProbeLog = { lines.append($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                // Relative to the working directory (run from the repository root), so
                // no build-machine path is compiled into the app.
                self.openFromFinder(URL(fileURLWithPath: "debug/test.md"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard let controller = self.windowControllers.first,
                          let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self),
                          let scrollView = tv.enclosingScrollView else { return }
                    tv.font = .monospacedSystemFont(ofSize: 20, weight: .regular)
                    let clip = scrollView.contentView
                    var step = 0
                    func scrollOnce() {
                        let page = step == 0 ? clip.bounds.height : 37.0
                        let target = NSPoint(x: 0, y: clip.bounds.origin.y + page)
                        lines.append("--- scroll step \(step) to y=\(target.y)")
                        clip.scroll(to: target)
                        scrollView.reflectScrolledClipView(clip)
                        step += 1
                        if step <= 6 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: scrollOnce)
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                let mismatches = lines.filter { $0.contains("equal=false") }.count
                                var dump = "passes=\(lines.filter { $0.hasPrefix("dirty=") }.count) mismatches=\(mismatches)\n"
                                dump += lines.joined(separator: "\n")
                                try? dump.write(toFile: scrollOut, atomically: true, encoding: .utf8)
                                exit(0)
                            }
                        }
                    }
                    scrollOnce()
                }
            }
        }

        // Stray-dot probe (T15.12): KARU_DOTTEST=<out> + KARU_DOTTEST_FILE=<doc>
        // opens the document, forces a full redraw, and dumps the provenance of
        // every indent dot painted (via `EditorTextView.dotProbeLog`) plus the
        // document's own line/indent map, so painted dots can be diffed against
        // what the text actually contains. Zero cost unset.
        if let dotOut = ProcessInfo.processInfo.environment["KARU_DOTTEST"],
           let dotFile = ProcessInfo.processInfo.environment["KARU_DOTTEST_FILE"] {
            var dotLines: [String] = []
            EditorTextView.dotProbeLog = { dotLines.append($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                self.openFromFinder(URL(fileURLWithPath: dotFile))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard let controller = self.windowControllers.first,
                          let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self)
                    else { return }
                    dotLines.append("--- full redraw pass")
                    tv.needsDisplay = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        let ns = tv.string as NSString
                        var dump = "docLength=\(ns.length)\n"
                        var loc = 0
                        while loc < ns.length {
                            let lr = ns.lineRange(for: NSRange(location: loc, length: 0))
                            let line = ns.substring(with: lr)
                            let spaces = line.prefix(while: { $0 == " " }).count
                            dump += "line lineStart=\(lr.location) len=\(lr.length) leadingSpaces=\(spaces) text=\(line.trimmingCharacters(in: .newlines).prefix(40))\n"
                            if lr.length == 0 { break }
                            loc = lr.location + lr.length
                        }
                        dump += dotLines.joined(separator: "\n") + "\n"
                        try? dump.write(toFile: dotOut, atomically: true, encoding: .utf8)
                        if let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) {
                            tv.cacheDisplay(in: tv.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: dotOut + ".png"))
                        }
                        exit(0)
                    }
                }
            }
        }

        // Indent-rainbow dot probe (T15.10, final form): KARU_INDENTTEST=<out>
        // verifies the level-coloured indent dots render — one saturated dot
        // per leading whitespace character. (The band fills this probe once
        // scanned for seams are gone: the rainbow moved into the dots.) Zero
        // cost unset.
        if let indentOut = ProcessInfo.processInfo.environment["KARU_INDENTTEST"] {
            NSApp.appearance = NSAppearance(named: .aqua)   // deterministic pixels
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let controller = self?.windowControllers.first,
                      let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self)
                else { return }
                tv.font = .monospacedSystemFont(ofSize: 18, weight: .regular)
                // Every third line is indent-only ("  ") — the user's gaps sat
                // at content/blank boundaries; a blank's glyph metrics are the
                // ASCII spaces' own, shorter than the CJK neighbours' fragments.
                tv.string = (1...40).map { $0 % 3 == 0 ? "  " : "  第\($0)行中文内容" }
                    .joined(separator: "\n")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard let layoutManager = tv.layoutManager,
                          let container = tv.textContainer,
                          let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds)
                    else { return }
                    tv.cacheDisplay(in: tv.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: indentOut + ".png"))

                    let origin = tv.textContainerOrigin
                    // The indent band: glyph bounds of the two leading spaces
                    // of line 1 (x extent only — y comes from the fragments).
                    let band = layoutManager.boundingRect(
                        forGlyphRange: layoutManager.glyphRange(
                            forCharacterRange: NSRange(location: 0, length: 2),
                            actualCharacterRange: nil),
                        in: container)
                    let ns = tv.string as NSString
                    let lastFrag = layoutManager.lineFragmentRect(
                        forGlyphAt: layoutManager.glyphIndexForCharacter(at: ns.length - 1),
                        effectiveRange: nil)
                    let firstFrag = layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)

                    let scale = CGFloat(rep.pixelsWide) / tv.bounds.width
                    // Scan the whole indent-column area for saturated pixels:
                    // every leading whitespace char must contribute one
                    // coloured dot (40 lines × 2 spaces → 80 dots).
                    let x0 = Int((band.minX + origin.x) * scale)
                    let x1 = Int((band.maxX + origin.x) * scale)
                    let yTop = Int((firstFrag.minY + origin.y) * scale)
                    let yBottom = Int((lastFrag.maxY + origin.y) * scale)
                    var dotPixels = 0
                    for y in yTop..<yBottom {
                        for x in x0...x1 {
                            if let c = rep.colorAt(x: x, y: y), c.saturationComponent > 0.3 {
                                dotPixels += 1
                            }
                        }
                    }
                    let dump = "dotPixels=\(dotPixels)\n"
                        + "band=\(band) firstFrag=\(firstFrag) lastFrag=\(lastFrag)\n"
                    try? dump.write(toFile: indentOut, atomically: true, encoding: .utf8)
                    exit(0)
                }
            }
        }

        // Ghost-pixel reproduction hook (T15.5): KARU_GHOSTTEST=<out-path>
        // reproduces the user's "select-and-delete leaves ghost text behind"
        // report through real editing — fill the first window with lines,
        // select a multi-line range, delete it, then scan the rendered bitmap
        // below the surviving text for pixels that should not be there. Only a
        // real-app pixel scan can see this class of bug (stale rendering after
        // shrink), same lesson as KARU_FOLDTEST. Zero cost unset.
        if let ghostOut = ProcessInfo.processInfo.environment["KARU_GHOSTTEST"] {
            NSApp.appearance = NSAppearance(named: .aqua)   // deterministic pixels
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let controller = self?.windowControllers.first,
                      let tv = controller.window?.contentView?.firstSubview(ofType: NSTextView.self)
                else { return }
                // Long CJK lines that soft-wrap: the user's ghost was a *wrapped*
                // line's fragment re-drawn below the document end, so wrapping is
                // part of the reproduction, and a drag-style selection (the
                // stillSelecting path) is how the user selects.
                tv.string = (1...8).map { n in
                    "第\(n)行" + String(repeating: "这是一段足够长会被软换行折断的中文文本内容，", count: 4)
                }.joined(separator: "\n")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let ns = tv.string as NSString
                    let start = ns.range(of: "第2行").location + 5
                    let end = ns.range(of: "第6行").location + 8
                    // Mimic a mouse drag: a burst of growing stillSelecting
                    // ranges, then the final settled selection.
                    var mid = start + 10
                    while mid < end {
                        tv.setSelectedRanges([NSValue(range: NSRange(location: start, length: mid - start))],
                                             affinity: .downstream, stillSelecting: true)
                        mid += (end - start) / 6
                    }
                    tv.setSelectedRanges([NSValue(range: NSRange(location: start, length: end - start))],
                                         affinity: .downstream, stillSelecting: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        tv.deleteBackward(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            guard let content = controller.window?.contentView,
                                  let view = content.superview ?? content as NSView?,
                                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                            else { return }
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: ghostOut + ".png"))
                            // The document now ends well inside the top half, so
                            // apart from the status bar at the very bottom the
                            // lower half must be pure background. Count pixels
                            // that are clearly not (dark or saturated) — ghost
                            // glyphs and boxes are both.
                            var suspect = 0
                            let width = rep.pixelsWide, height = rep.pixelsHigh
                            let yStart = Int(Double(height) * 0.55)
                            let yEnd = height - 60   // keep clear of the status bar
                            var y = yStart
                            while y < yEnd {
                                var x = 10
                                while x < width - 25 {   // skip scroller edge
                                    if let c = rep.colorAt(x: x, y: y),
                                       c.brightnessComponent < 0.85 || c.saturationComponent > 0.3 {
                                        suspect += 1
                                    }
                                    x += 3
                                }
                                y += 3
                            }
                            let dump = "ghostPixels=\(suspect)\nscanned=[\(yStart)..\(yEnd)]x[10..\(width - 25)]\ntextLen=\((tv.string as NSString).length)\n"
                            try? dump.write(toFile: ghostOut, atomically: true, encoding: .utf8)
                            // Hard exit, not NSApp.terminate: the injected text
                            // makes the window dirty, and a graceful quit would
                            // hang forever on the unsaved-changes alert (and
                            // leave crash drafts behind for the next launch).
                            exit(0)
                        }
                    }
                }
            }
        }

        // Headless visual-diagnostics hook: KARU_SNAPSHOT=<png-path>
        // renders the first window's content view to a PNG after layout settles
        // and exits. Lets scripts verify real rendering without the screen-
        // recording permission that `screencapture` needs.
        if let snapshotPath = ProcessInfo.processInfo.environment["KARU_SNAPSHOT"] {
            // Deterministic rendering for the pixel checks in visual-smoke.sh:
            // force light appearance so the bright/dark thresholds hold no matter
            // the system theme (auto dark mode at night broke the smoke test).
            // KARU_SNAPSHOT_APPEARANCE=dark opts a diagnostic run into dark mode;
            // =setting leaves the appearance setting applied at launch in place
            // (to check that the stored choice reaches the windows).
            let env = ProcessInfo.processInfo.environment
            if env["KARU_SNAPSHOT_APPEARANCE"] != "setting" {
                NSApp.appearance = NSAppearance(
                    named: env["KARU_SNAPSHOT_APPEARANCE"] == "dark" ? .darkAqua : .aqua)
            }
            // KARU_SNAPSHOT_SCROLLEND=1 scrolls to the document end before the
            // capture — needed to reproduce scrolled-state bugs (titlebar
            // underlap, scroll-edge effects) that never show at offset zero.
            if env["KARU_SNAPSHOT_SCROLLEND"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if let tv = NSApp.windows.first(where: { $0.isVisible })?
                        .contentView?.firstSubview(ofType: NSTextView.self) {
                        tv.scrollToEndOfDocument(nil)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                // Render the theme frame (contentView's superview) when available
                // so the capture includes the titlebar/toolbar — needed to catch
                // titlebar-transparency / content-underlap bugs.
                if let window = NSApp.windows.first(where: { $0.isVisible }),
                   let contentView = window.contentView,
                   let view = contentView.superview ?? contentView as NSView?,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: snapshotPath))
                    // Geometry sidecar (R12): shown document and the text-area /
                    // gutter / first-line rects in snapshot pixels.
                    MainActor.assumeIsolated {
                        DiagnosticHost.writeSnapshotGeometry(window: window, view: view, rep: rep,
                                                             to: snapshotPath + ".json")
                    }
                    // Companion hierarchy dump for frame-level diagnostics.
                    var dump = "windows=\(NSApp.windows.filter { $0.isVisible && $0.contentView != nil }.count)\n"
                    func walk(_ v: NSView, _ depth: Int) {
                        dump += String(repeating: "  ", count: depth)
                        dump += "\(type(of: v)) frame=\(v.frame) hidden=\(v.isHidden)"
                        if let tv = v as? NSTextView {
                            dump += " textLen=\((tv.string as NSString).length)"
                            dump += " container=\(tv.textContainer?.size ?? .zero)"
                            dump += " usedRect=\(tv.layoutManager?.usedRect(for: tv.textContainer!) ?? .zero)"
                        }
                        dump += "\n"
                        for sub in v.subviews { walk(sub, depth + 1) }
                    }
                    walk(view, 0)
                    try? dump.write(toFile: snapshotPath + ".txt", atomically: true, encoding: .utf8)
                }
                NSApp.terminate(nil)
            }
        }
    }

    /// Karu keeps running with no window open (user decision, T15.1): the whole
    /// point of a global scratchpad hot key is that it works when the editor is
    /// out of sight, and quitting on the last close would kill the hot key with
    /// it. The status-bar item is what makes that state navigable.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Clicking the Dock icon of a running-but-windowless Karu must give the user
    /// something to type in; with a window already open, AppKit's own unminimize /
    /// front behaviour is the right one, so it is left alone.
    public func applicationShouldHandleReopen(_ sender: NSApplication,
                                              hasVisibleWindows: Bool) -> Bool {
        guard windowControllers.isEmpty else { return true }
        newDocument(nil)
        return false
    }

    // MARK: - Status-bar item (T15.1)

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "square.and.pencil",
                            accessibilityDescription: L10n.t(.scratchpadTitle))
        image?.isTemplate = true   // tints itself for light / dark menu bars
        item.button?.image = image
        statusItem = item
        rebuildStatusItemMenu()
    }

    /// Built fresh whenever the UI language or the hot key changes — the menu
    /// spells the current binding out next to the scratchpad entry.
    private func rebuildStatusItemMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        let scratchpad = menu.addItem(
            withTitle: "\(L10n.t(.statusScratchpad))  \(hotKeyCenter.displayString)",
            action: #selector(toggleScratchpad(_:)), keyEquivalent: "")
        scratchpad.target = self
        let newWindow = menu.addItem(withTitle: L10n.t(.dockNewWindow),
                                     action: #selector(newWindowFromStatusItem(_:)),
                                     keyEquivalent: "")
        newWindow.target = self
        let settings = menu.addItem(withTitle: L10n.t(.appSettings),
                                    action: #selector(showPreferences(_:)), keyEquivalent: "")
        settings.target = self
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: L10n.t(.appQuit, L10n.appName),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        statusItem.menu = menu
    }

    /// Scratchpad toggle: the View-menu item, the status-bar entry and the global
    /// hot key all land here.
    @objc public func toggleScratchpad(_ sender: Any?) {
        MainActor.assumeIsolated { scratchpadController.toggle() }
    }

    /// Status-bar "New Window": unlike the menu-bar item this can be picked while
    /// Karu is in the background, so it has to activate before opening.
    @objc private func newWindowFromStatusItem(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        newDocument(sender)
    }

    @objc private func hotKeyDidChange() {
        hotKeyCenter.reregister()
        rebuildStatusItemMenu()
    }

    /// Dock icon context menu: a "New Window" entry (a new document *is* a new
    /// window in Karu). Built fresh on every right-click, so it always speaks
    /// the current UI language.
    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: L10n.t(.dockNewWindow),
                     action: #selector(newDocument(_:)),
                     keyEquivalent: "")
        return menu
    }

    // Quit must honor the same unsaved-changes confirmation as closing a window;
    // NSApp.terminate does not consult windowShouldClose on its own.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard scratchpadController.flushIfVisible() else { return .terminateCancel }
        for controller in windowControllers {
            if let window = controller.window, !controller.windowShouldClose(window) {
                return .terminateCancel
            }
        }
        // Quitting for real (⌘Q, or a Sparkle update relaunch). Mark it *before*
        // any window closes, so the closes that follow keep their session
        // entries instead of clearing the list, and take one last caret/scroll
        // snapshot here — AppKit does not reliably send windowWillClose during
        // termination, so this is the only dependable moment (T14.8).
        // Save dialogs above run a nested event loop; the pad may have changed.
        guard scratchpadController.flushIfVisible() else { return .terminateCancel }
        isTerminating = true
        for controller in windowControllers {
            controller.recordSessionState()
        }
        // A quit that reaches this line is deliberate: mark it clean so the
        // next launch starts fresh. If Sparkle set the update-relaunch flag
        // before terminating us, that flag overrides cleanliness and the next
        // launch restores anyway (T14.9).
        sessionStore.markCleanExit()
        // Every window has just passed its unsaved-changes confirmation above —
        // saved, or discarded on purpose — so the crash drafts have done their
        // job and must not resurface next launch (T14.11). A crash never
        // reaches this line, which is exactly what keeps its drafts alive.
        draftStore.clear()
        return .terminateNow
    }

    /// No run process may outlive the app (T16.3b): SIGKILL every live run's
    /// process group. Window closes during termination are not guaranteed.
    public func applicationWillTerminate(_ notification: Notification) {
        CodeRunner.stopAll(force: true)
        ToolchainManager.cancelAllInstalls()
        // KARU_PERFLOG timing log (M17): write whatever is still buffered.
        PerfLog.flush()
    }

    /// All launch routes share the same recovery policy. Explicit opens may
    /// already exist (Finder callbacks arrive before didFinishLaunching).
    func openStartupDocuments(fileURLs: [URL], restoring: Bool) {
        for url in fileURLs { openFromFinder(url) }
        if restoring {
            restoreSession()
            restoreDrafts()
        }
        if windowControllers.isEmpty { newDocument(nil) }
    }

    // MARK: - Session restore (T14.8)

    /// Reopens the files recorded by the previous session, in the order they
    /// were opened, and returns how many windows were restored.
    ///
    /// Entries whose file has since disappeared (moved, deleted, an unmounted
    /// volume) are dropped from the list silently — a restore must never nag on
    /// launch. Only saved documents are involved; untitled drafts are out of
    /// scope for plan A.
    @discardableResult
    func restoreSession() -> Int {
        var restored = 0
        for entry in sessionStore.entries() {
            let url = UbiquitousFile.resolvedURL(for: URL(fileURLWithPath: entry.path))
            guard FileManager.default.fileExists(atPath: url.path) else {
                sessionStore.remove(path: entry.path)
                continue
            }
            if windowController(for: url) != nil { continue }
            let controller = makeController()
            controller.load(url: url)
            controller.restoreSession(caret: entry.caret, scrollY: entry.scrollY)
            controller.showWindow(nil)
            restored += 1
        }
        return restored
    }

    // MARK: - Crash-draft restore (T14.11)

    /// Hands back the unsaved content a crash (or force quit) left behind, and
    /// returns how many drafts were recovered.
    ///
    /// Runs right after `restoreSession()` on a restoring launch, so the windows
    /// for saved files already exist and most drafts only have to be poured into
    /// one. What happens to each draft is decided by `DraftRecovery.decide`
    /// (R07, user decision D4); this method only gathers the facts about the
    /// draft's file and carries the decision out:
    ///   * untitled draft, or its file is gone → a new untitled window carrying
    ///     the content (the draft is the only copy left);
    ///   * the file still holds what the draft was taken against → the file's
    ///     window (already open, or opened now) gets the draft poured in;
    ///   * the file already holds exactly the draft's bytes → nothing to
    ///     recover; the draft is removed and the file opens clean;
    ///   * conflict (the file changed since the draft, or that cannot be ruled
    ///     out) → keep both: the file's window shows the disk version untouched
    ///     and the draft opens beside it as an untitled recovered copy, which
    ///     adopts the draft's id so the draft file keeps protecting that text.
    /// A draft is never deleted unless the disk provably holds the same bytes.
    /// Everything is reported in the status bar: a launch never opens a modal.
    /// The file is read once per draft for its digest; nothing stays resident.
    @discardableResult
    func restoreDrafts() -> Int {
        var restored = 0
        for draft in draftStore.drafts() {
            let url = draft.originalPath.map {
                UbiquitousFile.resolvedURL(for: URL(fileURLWithPath: $0))
            }
            let disk = url.map(Self.diskFacts(at:)) ?? .missing

            switch DraftRecovery.decide(draft: draft, disk: disk) {
            case .recoverAsUntitled:
                let message = draft.originalPath == nil
                    ? L10n.t(.draftRestored) : L10n.t(.draftRestoredAsUntitled)
                openRecoveredUntitled(draft, message: message)
                restored += 1

            case .applyToFile:
                guard let url else { continue }
                let controller = windowController(for: url) ?? openRestoredFile(url)
                // Two drafts for one file: never pour the second over the
                // first's unsaved text — the later one comes back on its own.
                if controller.documentController.isDirty {
                    openRecoveredUntitled(draft, message: L10n.t(.draftRestored))
                } else {
                    controller.applyRecoveredDraft(id: draft.id, content: draft.content)
                    controller.flashStatus(L10n.t(.draftRestored))
                }
                restored += 1

            case .discard:
                guard let url else { continue }
                draftStore.remove(id: draft.id)
                if windowController(for: url) == nil { _ = openRestoredFile(url) }

            case .keepBothAsCopy:
                guard let url else { continue }
                let controller = windowController(for: url) ?? openRestoredFile(url)
                controller.flashStatus(L10n.t(.draftCopyOpenedSeparately))
                // The copy is an untitled document from here on. Re-commit the
                // draft without its file path, so a second crash before the
                // copy's next checkpoint brings it back as untitled instead of
                // judging the same conflict again and opening another copy.
                // Best-effort: on failure the old draft file simply stays.
                draftStore.write(id: draft.id, content: draft.content, originalPath: nil)
                openRecoveredUntitled(
                    draft, message: L10n.t(.draftRestoredAsCopy, url.lastPathComponent))
                restored += 1
            }
        }
        return restored
    }

    /// What `DraftRecovery` needs to know about a draft's file: whether it
    /// exists, the SHA-256 of its bytes (`nil` if it cannot be read) and its
    /// modification date. Streams the file once; keeps nothing.
    private static func diskFacts(at url: URL) -> DraftRecovery.Disk {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        return .present(digest: try? DiskState.read(url).digest,
                        modified: modificationDate(of: url))
    }

    /// Opens a fresh untitled window holding a recovered draft.
    private func openRecoveredUntitled(_ draft: DraftStore.Draft, message: String) {
        let controller = makeController()
        controller.applyRecoveredDraft(id: draft.id, content: draft.content)
        controller.showWindow(nil)
        controller.flashStatus(message)
    }

    /// The already-open window showing `url`, if any.
    private func windowController(for url: URL) -> EditorWindowController? {
        windowControllers.first {
            $0.currentFileURL.map { UbiquitousFile.sameFile($0, url) } ?? false
        }
    }

    /// Opens a window for a draft whose file the session list did not restore
    /// (the window had been closed, or the file arrived some other way), so the
    /// recovered text lands next to its document rather than as an orphan.
    private func openRestoredFile(_ url: URL) -> EditorWindowController {
        let controller = makeController()
        controller.load(url: url)
        controller.showWindow(nil)
        return controller
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
    }

    @MainActor @objc private func shortcutsDidChange() {
        NSApp.mainMenu = MainMenu.build()
        rebuildStatusItemMenu()
    }

    @MainActor @objc private func languageDidChange() {
        ShortcutSettings.shared.reloadTitles()
        NSApp.mainMenu = MainMenu.build()
        rebuildStatusItemMenu()
    }

    @objc public func newDocument(_ sender: Any?) {
        let controller = makeController()
        controller.showWindow(nil)
    }

    @objc public func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let controller = makeController()
            controller.load(url: url)
            controller.showWindow(nil)
        }
    }

    /// Finder / LaunchServices entry point (double-click, Open With, drag onto
    /// Dock icon). Without this — and CFBundleDocumentTypes in Info.plist —
    /// files could only be opened from inside the app, which shipped as the
    /// "saved a file but can't reopen it" bug.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            openFromFinder(url)
        }
    }

    /// Opens (or re-fronts) a single URL arriving from Finder/LaunchServices.
    /// Handles three things beyond a plain load (T10.4):
    ///   1. `.name.icloud` placeholder → real file URL.
    ///   2. De-duplication: if a window is already open (or mid-download) for
    ///      the same file, bring it forward instead of opening a duplicate —
    ///      this kills the "two identical windows" report, including the extra
    ///      `open` event LaunchServices re-sends after a download finishes.
    ///   3. A not-yet-synced iCloud item opens a window immediately in a
    ///      "(Downloading…)" state and loads once the download lands, rather
    ///      than opening a blank/failed window that needs a second double-click.
    /// Internal rather than private: the scratchpad hands graduated files back
    /// through this same path, so a note that just became a document opens
    /// exactly like one double-clicked in Finder.
    func openFromFinder(_ rawURL: URL) {
        let url = UbiquitousFile.resolvedURL(for: rawURL)

        // De-duplicate against an already-open (or downloading) window.
        if let existing = windowControllers.first(where: {
            guard let open = $0.currentFileURL else { return false }
            return UbiquitousFile.sameFile(open, url)
        }) {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }

        // Reuse a single pristine untitled window (fresh launch case) instead of
        // leaving it orphaned next to the opened document; otherwise open a new
        // one. A window mid-download is not pristine, so it is never reused here.
        let controller: EditorWindowController
        if windowControllers.count == 1,
           let only = windowControllers.first, only.isPristineUntitled {
            controller = only
        } else {
            controller = makeController()
        }

        if shouldDownloadBeforeOpening(rawURL: rawURL, resolved: url) {
            controller.beginDownloading(url: url)
        } else {
            controller.load(url: url)
        }
        controller.showWindow(nil)
    }

    /// Whether `url` must be pulled down from iCloud before it can be read.
    /// A `.icloud` placeholder means the real file is not on disk yet, so it
    /// always needs downloading; otherwise consult the item's resource values.
    private func shouldDownloadBeforeOpening(rawURL: URL, resolved: URL) -> Bool {
        if UbiquitousFile.isPlaceholder(rawURL) { return true }
        guard let values = try? resolved.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        else { return false }
        return UbiquitousFile.needsDownload(
            isUbiquitous: values.isUbiquitousItem ?? false,
            status: values.ubiquitousItemDownloadingStatus)
    }

    /// Menu target for "Check for Updates…". No-ops (beep) in unbundled runs
    /// where the updater cannot exist.
    @objc public func checkForUpdates(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let updateController else { NSSound.beep(); return }
            updateController.checkForUpdates(sender)
        }
    }

    // MARK: - View ▸ Zoom (global editor font size)

    /// The editor font size is a global setting, so zoom lives here: each command
    /// updates the shared `EditorFontSettings` key, which broadcasts the change to
    /// every open window and the preferences panel.
    @objc public func zoomIn(_ sender: Any?) {
        if zoomTargetsScratchpad(.zoomIn) { return }
        applyZoom(.increase)
    }

    @objc public func zoomOut(_ sender: Any?) {
        if zoomTargetsScratchpad(.zoomOut) { return }
        applyZoom(.decrease)
    }

    /// Restores the default editor font size (⌘0).
    @objc public func actualSize(_ sender: Any?) {
        if zoomTargetsScratchpad(.actualSize) { return }
        EditorFontSettings().setFontSize(FontZoom.defaultSize)
    }

    /// Sends a zoom command to the scratchpad when the pad is the key window,
    /// and reports whether it did. The pad's text view claims the zoom keys in
    /// its own `performKeyEquivalent`, but menu key-equivalent matching can win
    /// that race (View ▸ Zoom carries the same keys) — and then the *shared*
    /// editor size moved under a key scratchpad, which is exactly the coupling
    /// T15.3 was meant to end (user report, T15.4). Routing by key window here
    /// makes the decoupling hold no matter which layer wins the keystroke.
    private func zoomTargetsScratchpad(_ command: ScratchpadController.ZoomCommand) -> Bool {
        MainActor.assumeIsolated {
            guard scratchpadController.isKeyPanel else { return false }
            scratchpadController.zoom(command)
            return true
        }
    }

    private func applyZoom(_ direction: FontZoom.Direction) {
        let current = EditorFontSettings().fontSize
        EditorFontSettings().setFontSize(FontZoom.step(current: current, direction: direction))
    }

    @objc public func showPreferences(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let preferencesController: PreferencesWindowController
        if let existing = self.preferencesController {
            preferencesController = existing
        } else {
            preferencesController = PreferencesWindowController()
            preferencesController.onClose = { [weak self, weak preferencesController] in
                // Drop it on the next turn: not inside its own delegate callback.
                DispatchQueue.main.async {
                    guard let self, let closed = preferencesController,
                          self.preferencesController === closed,
                          closed.window?.isVisible != true else { return }
                    self.preferencesController = nil
                }
            }
            self.preferencesController = preferencesController
        }
        preferencesController.showWindow(nil)
        if let window = preferencesController.window {
            // The panel must land in front of the editor no matter what: follow
            // the user to the active Space (it may have been left open on
            // another one) and force it above the key editor window — plain
            // makeKeyAndOrderFront alone left it stacked behind (user bug).
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
    }

    private func makeController() -> EditorWindowController {
        let controller = EditorWindowController()
        // Session restore (T14.8): every window shares this delegate's store and
        // asks it whether a close is "the user closed it" or "the app is
        // quitting" — the two mean opposite things for the restore list.
        controller.sessionStore = sessionStore
        controller.isAppTerminating = { [weak self] in self?.isTerminating ?? false }
        // Crash drafts (T14.11): one shared store, so a window's unsaved content
        // ends up where this delegate looks for it at the next launch.
        controller.draftStore = draftStore
        // Every window shares one frame-autosave slot, so a second window would
        // restore to exactly the first one's frame and hide it completely.
        // Cascade it down-right from the most recent window instead, wrapping
        // back to the screen's top-left when it would fall off the visible area.
        if let previous = windowControllers.last?.window, let window = controller.window {
            var topLeft = NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24)
            if let screen = previous.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                if topLeft.x + window.frame.width > visible.maxX
                    || topLeft.y - window.frame.height < visible.minY {
                    topLeft = NSPoint(x: visible.minX + 24, y: visible.maxY - 24)
                }
            }
            window.setFrameTopLeftPoint(topLeft)
        }
        controller.onClose = { [weak self, weak controller] in
            self?.windowControllers.removeAll { $0 === controller }
        }
        windowControllers.append(controller)
        return controller
    }
}

private extension NSView {
    /// Depth-first search for the first descendant of the given type — used by
    /// the snapshot diagnostics hook to find the editor text view.
    func firstSubview<T: NSView>(ofType type: T.Type) -> T? {
        for sub in subviews {
            if let hit = sub as? T { return hit }
            if let hit = sub.firstSubview(ofType: type) { return hit }
        }
        return nil
    }
}
