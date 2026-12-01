import Foundation

// M17 T17.13 — import resolution (plan §9): which file an import names, its
// export summary, and when that summary is stale. Nothing here executes a
// program; files are only read.
//
// **Threading.** All lookup, reading and parsing runs on one serial,
// utility-QoS queue of its own (`queue`, a sibling of `WorkspaceIndex`'s
// indexing queue: a long index walk never delays an import, and an import
// never holds up indexing). Only finished summaries hop to the main thread
// (an inbox drained by one `DispatchQueue.main.async`), where they are
// merged into the LRU and the overlay the evaluators read. While a summary
// is pending the evaluator answers with what it already knows (unknown →
// usage evidence); when it arrives, `didUpdateNotification` is posted and a
// completion popup still at the same caret / version refreshes
// (`CompletionController`), otherwise the next keystroke uses it.
//
// **Module keys.** An imported module is an overlay module of the type
// tables: Python `§<context>:<dotted.name>`, JS / TS `§<context>:<file path>`.
// A context is a project folder (or none) with the Run-selected
// interpreter; context ids are unique per process, so two services never
// collide in the shared tables' caches. Standard-library Python names keep
// their plain names and resolve to the built-in typeshed tables first — no
// disk access at all.
//
// **No project folder** (G5, decisions U1 / D3). A saved file outside every
// project folder, while the cross-file index module is on
// (`Configuration.implicitRoots`), gets an *implicit root*
// (`ImplicitProjectRoot`: the nearest directory with a project marker
// within 6 levels above it, else its own directory; never the home
// directory, `/` or a volume root) and resolves exactly as inside a project
// folder of that path. The root is looked up lazily on the queue, and only
// when a lookup needs it (`ImportScope.resolveRoot`): standard-library
// Python names and Node built-ins never do, so a document importing only
// those reads nothing near it. Reading there may raise macOS's per-folder
// privacy prompt ("Documents", "Desktop", "Downloads"); the queue blocks
// while it is up, the main thread never waits for it. Denied reads are "not
// found" and are not retried before `refreshImplicitRoots()`. An unsaved
// buffer, a document directly in a boundary directory, or the module off:
// only the built-in stubs and path ③ (the interpreter's own stdlib /
// site-packages); the document's directory is never read. JS / TS imports
// then stay unknown.
//
// **The document's directory first** (G5 round 2). An absolute Python
// import (not a standard-library name) of a document below its root is
// looked up in the document's directory before ① — `sys.path[0]` of the
// script Run starts. Per (context, directory, top-level name) the queue
// answers whether that name is a regular module / package there
// (`pythonDirectories`); if so, it is keyed in the directory's own context
// (`Context.directory`, searched directory → ① → ② → ③), else in the
// root's, so root modules stay shared and two directories never share an
// answer. Relative imports stay anchored at the root. Implicit roots are
// bounded (`implicitRootLimit`, least recently used evicted with all of
// their state); project-folder contexts are never evicted.
//
// **Invalidation.** Project files: the project folder's FSEvents stream
// (`WorkspaceIndex.addFileChangeListener`) drops a changed file's summary
// and every "not found" answer of that folder. site-packages / node_modules
// / interpreter files, and every file under an implicit root: no resident
// watcher — a summary in use is revalidated against the recorded mtimes
// (file, package directory, site-packages / node_modules directory) at most
// every `revalidationInterval` seconds, on the queue. Implicit roots'
// "not found" answers and listings are dropped by `refreshImplicitRoots()`
// (an editor window becoming key, which includes the app becoming active),
// and their roots are then looked up again on next use.
//
// **Import statements (T17.16).** `importCompletions` (ImportCompletion.swift)
// answers the caret inside an import statement: standard-library table
// names, directory listings (`ImportListing`, built on the queue, cached in
// the same LRU under `<context>#…` keys and validated by directory mtimes)
// and the export summaries above. Python contexts carry the document's
// nearest venv (walking up from its directory to the project root; found on
// the queue, rechecked against the walked directories' mtimes), so two
// documents under different venvs never share a module key.
//
// **Module toggles.** `typeInference` off (or completion off, which drops
// all inference state) releases everything: summaries, states, contexts,
// the worker's caches. `crossFileIndex` off releases everything too, and
// afterwards documents resolve as if outside every project folder (project
// folders are only known while the index is on) and without implicit roots:
// stdlib stubs and path ③ keep working, ① / ② and JS / TS packages do not.
@MainActor
public final class ImportService {
    public static let didUpdateNotification = Notification.Name("KaruImportServiceDidUpdate")

    /// The app's service (wired by `EditorWindowController`).
    public static let shared = ImportService()

    /// App-wide summary budget (plan §11 item ③).
    public nonisolated static let summaryByteLimit = 8 * 1024 * 1024
    /// A single module over this keeps only its names (a quarter of the
    /// budget: the TypeScript compiler's 9 k-line declaration file fits).
    public nonisolated static let moduleByteLimit = 2 * 1024 * 1024
    /// Source files over this are summarised as names only (plan §9).
    public nonisolated static let namesOnlySourceBytes = 2 * 1024 * 1024
    /// Source files over this are not read at all (R09: checked with `stat`
    /// before reading; four times `moduleByteLimit`): such a module is
    /// unavailable, like an unreadable one.
    public nonisolated static let readByteLimit = 4 * moduleByteLimit
    /// Re-export / dependency chains loaded with a module, and followed by
    /// lookups through imported modules (plan §9: `__init__` re-exports ≤ 3).
    nonisolated static let reexportDepth = 3
    /// Modules one job reads at most (the rest load on demand).
    nonisolated static let modulesPerJob = 48

    public struct Configuration {
        public var fileSystem: ImportFileSystem
        /// The project folder containing a document path (nil: none).
        public var projectFolder: @MainActor (String) -> String?
        /// The Run-selected interpreter (read when a context is created).
        public var interpreter: @MainActor () -> PythonInterpreterDiscovery
        /// A top-level module name of the built-in standard-library table.
        public var isStdlib: @Sendable (String) -> Bool
        /// Every module name of that table (import-statement completion, T17.16).
        public var stdlibModuleNames: @Sendable () -> [String]
        public var revalidationInterval: TimeInterval
        public var moduleSettings: ModuleSettings?
        public var center: NotificationCenter
        /// FSEvents source for project files (nil: none).
        public var workspace: WorkspaceIndex?
        public var byteLimit: Int
        public var moduleByteLimit: Int
        /// Source files over this many bytes are never read (R09).
        public var readByteLimit: Int
        /// Whether a saved document outside every project folder gets an
        /// implicit root (G5; the app: the cross-file index module is on).
        /// Off by default.
        public var implicitRoots: @MainActor () -> Bool
        /// The user's home directory: never probed, never an implicit root.
        public var homeDirectory: String
        /// Implicit roots kept at most (least recently used evicted).
        public var implicitRootLimit: Int

        public init(fileSystem: ImportFileSystem = SystemImportFileSystem(),
                    projectFolder: @escaping @MainActor (String) -> String?,
                    interpreter: @escaping @MainActor () -> PythonInterpreterDiscovery,
                    isStdlib: @escaping @Sendable (String) -> Bool = { TypeTableStore.shared.hasPythonModule($0) },
                    stdlibModuleNames: @escaping @Sendable () -> [String] = { TypeTableStore.shared.pythonModuleNames() },
                    revalidationInterval: TimeInterval = 2, moduleSettings: ModuleSettings? = nil,
                    center: NotificationCenter = .default, workspace: WorkspaceIndex? = nil,
                    byteLimit: Int = ImportService.summaryByteLimit,
                    moduleByteLimit: Int = ImportService.moduleByteLimit,
                    readByteLimit: Int = ImportService.readByteLimit,
                    implicitRoots: @escaping @MainActor () -> Bool = { false },
                    homeDirectory: String = NSHomeDirectory(), implicitRootLimit: Int = 8) {
            self.fileSystem = fileSystem
            self.projectFolder = projectFolder
            self.interpreter = interpreter
            self.isStdlib = isStdlib
            self.stdlibModuleNames = stdlibModuleNames
            self.revalidationInterval = revalidationInterval
            self.moduleSettings = moduleSettings
            self.center = center
            self.workspace = workspace
            self.byteLimit = byteLimit
            self.moduleByteLimit = moduleByteLimit
            self.readByteLimit = readByteLimit
            self.implicitRoots = implicitRoots
            self.homeDirectory = homeDirectory
            self.implicitRootLimit = implicitRootLimit
        }

        /// The app's: `WorkspaceIndex.shared`, Run settings, the real disk;
        /// implicit roots while the cross-file index module is on.
        public static var app: Configuration {
            let modules = ModuleSettings()
            return Configuration(projectFolder: { WorkspaceIndex.shared.projectFolder(containing: $0) },
                                 interpreter: { PythonInterpreterDiscovery.runSelected() },
                                 moduleSettings: modules, workspace: .shared,
                                 implicitRoots: { modules.isEnabled(.crossFileIndex) })
        }
    }

    public struct Statistics: Equatable {
        public var jobs = 0
        public var loadedModules = 0
        public var missingModules = 0
        public var invalidations = 0
        public var revalidations = 0
        /// Loaded modules the summary cache could not keep even names-only
        /// (R08); answered as missing until their files change.
        public var rejectedModules = 0
        /// Source files over `readByteLimit`, skipped without reading (R09).
        public var oversizedFiles = 0
        public var generation: UInt64 = 0
    }

    // MARK: State

    let configuration: Configuration
    let cache: ImportSummaryCache
    let queue = DispatchQueue(label: "dev.enkin.Karu.imports", qos: .utility, autoreleaseFrequency: .workItem)
    private let worker: ImportWorker
    private let inbox = ImportInbox()

    enum State { case loading, missing }
    /// Module keys being loaded or known missing (loaded ones are in `cache`).
    private var states: [String: State] = [:]
    /// JS / TS `importer \0 specifier` → module key (nil: not found / pending).
    private var specifiers: [String: SpecifierState] = [:]
    enum SpecifierState: Equatable { case loading, resolved(String), missing }

    /// A project folder (or none), the venv Python lookups use in it (T17.16:
    /// the nearest one to the document; JS / TS contexts have none) and the
    /// Run-selected interpreter.
    final class Context {
        let id: Int
        let prefix: String
        let projectRoot: String?
        let venv: String?
        let interpreter: PythonInterpreterDiscovery
        /// `projectRoot` is an implicit root (G5): no FSEvents; its files are
        /// revalidated by mtime, its "not found" answers dropped by
        /// `refreshImplicitRoots()`.
        let isImplicit: Bool
        /// A document directory below `projectRoot` searched before it (G5
        /// round 2: `sys.path[0]` of a script run from there). Only modules
        /// found there, and what they import, are keyed in such a context.
        let directory: String?
        init(id: Int, projectRoot: String?, venv: String? = nil, interpreter: PythonInterpreterDiscovery,
             isImplicit: Bool = false, directory: String? = nil) {
            self.id = id
            self.prefix = "§\(id):"
            self.projectRoot = projectRoot
            self.venv = venv
            self.interpreter = interpreter
            self.isImplicit = isImplicit
            self.directory = directory
        }
        var snapshot: ImportContextSnapshot {
            ImportContextSnapshot(id: id, prefix: prefix, projectRoot: projectRoot, venv: venv, interpreter: interpreter,
                                  directory: directory)
        }
    }
    /// Keyed by `projectRoot \0 venv \0 directory` (`\u{1}` first for an implicit root).
    private var contexts: [String: Context] = [:]
    private var contextsByID: [Int: Context] = [:]
    private static var nextContextID = 1

    /// The nearest venv of each document directory inside a project folder
    /// (T17.16; `probe` nil while the queue looks for it).
    private struct VenvEntry {
        let root: String
        var probe: PythonVenvProbe?
        /// Below an implicit root (G5): an answer without validators (every
        /// `stat` failed, e.g. access denied) is not rechecked until
        /// `refreshImplicitRoots()`.
        var isImplicit = false
    }
    private var venvs: [String: VenvEntry] = [:]
    private var pendingVenvChecks = Set<String>()
    private var venvValidated: [String: TimeInterval] = [:]

    /// The implicit root of each document directory looked up so far (G5).
    enum RootLookup: Equatable {
        /// The queue is looking for it.
        case looking
        /// Found (nil: none — a boundary directory); `stale`: looked up again
        /// on next use (after `refreshImplicitRoots()`), answering with this
        /// one meanwhile.
        case known(String?, stale: Bool)
    }
    private var implicitRoots: [String: RootLookup] = [:]
    private var pendingRootChecks = Set<String>()
    /// Implicit roots by last use (G5 round 2: at most
    /// `Configuration.implicitRootLimit`; the least recently used one is
    /// evicted with every context, summary and answer of it).
    private var implicitRootUse: [String: UInt64] = [:]
    private var useTick: UInt64 = 0

    /// Whether a top-level Python module name is in a document's directory
    /// (G5 round 2), keyed `<context id> \0 <directory> \0 <head>`.
    enum DirectoryLookup: Equatable {
        case looking
        /// `validators`: the directory's mtime (rechecked now and then below
        /// an implicit root; FSEvents drop it in a project folder).
        case known(inDirectory: Bool, validators: [String: Double])
    }
    private var pythonDirectories: [String: DirectoryLookup] = [:]
    private var directoryChecked: [String: TimeInterval] = [:]
    /// The standard-library table's module names (T17.16 listings), read once.
    private var stdlibNames: [String]?

    private var pending: [ImportJobItem] = []
    private var pendingRevalidation = Set<String>()
    private var lastValidated: [String: TimeInterval] = [:]
    /// What a "not found" answer outside the project folder depends on
    /// (site-packages directories' mtimes): revalidated like summaries.
    private var missingValidators: [String: [String: Double]] = [:]
    /// Project modules dropped by a file event whose re-read is on its way.
    private var awaitingRefresh = Set<String>()
    /// When the queue finished reading each loaded module (diagnostics, tests).
    private(set) var loadedAt: [String: TimeInterval] = [:]
    private var listenerToken: UUID?
    private var observers: [NSObjectProtocol] = []
    private var tables: [WeakTables] = []
    private struct WeakTables {
        weak var python: PythonTypeTables?
        weak var script: ScriptTypeTables?
    }

    /// Bumped whenever summaries change (arrive, are invalidated, released).
    public private(set) var generation: UInt64 = 0
    /// Loads scheduled so far (a request that scheduled one is pending).
    private(set) var requestCount = 0
    public private(set) var statistics = Statistics()

    public init(configuration: Configuration? = nil) {
        let config = configuration ?? .app
        self.configuration = config
        cache = ImportSummaryCache(byteLimit: config.byteLimit, moduleByteLimit: config.moduleByteLimit)
        worker = ImportWorker(fs: config.fileSystem, isStdlib: config.isStdlib, readByteLimit: config.readByteLimit)
        observers.append(config.center.addObserver(forName: ModuleSettings.didChangeNotification, object: nil,
                                                    queue: nil) { [weak self] note in
            guard let raw = note.object as? String,
                  raw == FeatureModule.typeInference.rawValue || raw == FeatureModule.crossFileIndex.rawValue
                    || raw == FeatureModule.completion.rawValue else { return }
            Self.onMain {
                guard let self, let settings = self.configuration.moduleSettings,
                      let module = FeatureModule(rawValue: raw), !settings.isEnabled(module) else { return }
                self.release()
            }
        })
        observers.append(config.center.addObserver(forName: RunSettings.didChangeNotification, object: nil,
                                                   queue: nil) { [weak self] note in
            guard note.object as? String == RunnableLanguage.python.rawValue else { return }
            Self.onMain { self?.release() }
        })
    }

    /// Runs `body` on the main actor: at once when posted on the main
    /// thread (module toggles release synchronously), else on the next turn.
    private nonisolated static func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    deinit {
        for o in observers { configuration.center.removeObserver(o) }
        if let token = listenerToken { configuration.workspace?.removeFileChangeListener(token) }
    }

    /// Nothing held: no summaries, states, contexts or queued work.
    public var isReleased: Bool {
        cache.isEmpty && states.isEmpty && specifiers.isEmpty && contexts.isEmpty && pending.isEmpty
            && listenerToken == nil && venvs.isEmpty && stdlibNames == nil && implicitRoots.isEmpty
            && pythonDirectories.isEmpty && implicitRootUse.isEmpty
    }

    /// Approximate bytes of the cached summaries.
    public var retainedBytes: Int { cache.bytes }

    /// Drops every summary, state and context (module toggles; plan §11).
    public func release() {
        cache.removeAll()
        states.removeAll()
        specifiers.removeAll()
        contexts.removeAll()
        contextsByID.removeAll()
        venvs.removeAll()
        pendingVenvChecks.removeAll()
        venvValidated.removeAll()
        implicitRoots.removeAll()
        pendingRootChecks.removeAll()
        implicitRootUse.removeAll()
        pythonDirectories.removeAll()
        directoryChecked.removeAll()
        stdlibNames = nil
        pending.removeAll()
        pendingRevalidation.removeAll()
        lastValidated.removeAll()
        missingValidators.removeAll()
        awaitingRefresh.removeAll()
        loadedAt.removeAll()
        _ = inbox.drain()
        inbox.unwatchAll()
        if let token = listenerToken {
            configuration.workspace?.removeFileChangeListener(token)
            listenerToken = nil
        }
        let worker = self.worker
        queue.async { worker.reset() }
        bump()
    }

    /// The type tables whose derived caches mention imported modules
    /// (dropped whenever summaries change).
    func register(python: PythonTypeTables, script: ScriptTypeTables) {
        tables.removeAll { $0.python == nil && $0.script == nil }
        if !tables.contains(where: { $0.python === python && $0.script === script }) {
            tables.append(WeakTables(python: python, script: script))
        }
        python.importSource = self
        script.importSource = self
    }

    private func bump() {
        generation &+= 1
        statistics.generation = generation
        for t in tables {
            t.python?.dropImported()
            t.script?.dropImported()
        }
    }

    // MARK: - Scopes

    /// The context of `root` with `venv` (created on first use).
    func context(root: String?, venv: String?, directory: String? = nil, implicit: Bool = false) -> Context {
        let implicit = implicit && root != nil
        let directory = root == nil ? nil : directory
        if implicit, let root { noteImplicitUse(root) }
        let key = (implicit ? "\u{1}" : "") + (root ?? "") + "\u{0}" + (venv ?? "") + "\u{0}" + (directory ?? "")
        if let existing = contexts[key] { return existing }
        let context = Context(id: Self.nextContextID, projectRoot: root, venv: venv,
                              interpreter: configuration.interpreter(), isImplicit: implicit, directory: directory)
        Self.nextContextID += 1
        contexts[key] = context
        contextsByID[context.id] = context
        return context
    }

    /// An implicit root in use (LRU tick); a new one beyond the limit
    /// evicts the least recently used other one.
    private func noteImplicitUse(_ root: String) {
        useTick &+= 1
        let isNew = implicitRootUse[root] == nil
        implicitRootUse[root] = useTick
        guard isNew else { return }
        while implicitRootUse.count > max(1, configuration.implicitRootLimit),
              let oldest = implicitRootUse.filter({ $0.key != root }).min(by: { $0.value < $1.value })?.key {
            evict(implicitRoot: oldest)
        }
    }

    /// Drops an implicit root and everything of it: its contexts (every
    /// venv / directory variant), their summaries, listings, states and
    /// answers, the venv / root / directory lookups pointing at it, queued
    /// work, and the worker's per-context caches (on the queue). A scope
    /// still holding one of its contexts asks for keys `parse` no longer
    /// knows (nothing is scheduled or stored; the next request looks the root
    /// up again and gets a fresh context); a job in flight for it has its
    /// results dropped by `applyInbox`.
    func evict(implicitRoot root: String) {
        implicitRootUse[root] = nil
        let gone = contexts.filter { $0.value.isImplicit && $0.value.projectRoot == root }
        let ids = Set(gone.values.map(\.id))
        let prefixes = gone.values.map(\.prefix)
        func owned(_ key: String) -> Bool { prefixes.contains { key.hasPrefix($0) } }
        for (key, context) in gone {
            contexts[key] = nil
            contextsByID[context.id] = nil
        }
        for key in cache.allKeys where owned(key) { cache.remove(key) }
        states = states.filter { !owned($0.key) }
        missingValidators = missingValidators.filter { !owned($0.key) }
        lastValidated = lastValidated.filter { !owned($0.key) }
        loadedAt = loadedAt.filter { !owned($0.key) }
        awaitingRefresh = awaitingRefresh.filter { !owned($0) }
        pendingRevalidation = pendingRevalidation.filter { !owned($0) }
        specifiers = specifiers.filter { id, state in
            let importer = String(id[..<(id.firstIndex(of: "\u{0}") ?? id.endIndex)])
            if ImportPath.isInside(importer, root) { return false }
            if case .resolved(let key) = state, owned(key) { return false }
            return true
        }
        for (directory, entry) in venvs where entry.isImplicit && entry.root == root {
            venvs[directory] = nil
            venvValidated[directory] = nil
            pendingVenvChecks.remove(directory)
        }
        for (directory, lookup) in implicitRoots where lookup == .known(root, stale: false) || lookup == .known(root, stale: true) {
            implicitRoots[directory] = nil
            pendingRootChecks.remove(directory)
        }
        for id in pythonDirectories.keys where ids.contains(Self.directoryLookupContextID(id)) {
            pythonDirectories[id] = nil
            directoryChecked[id] = nil
        }
        pending.removeAll { $0.contextIDs.contains(where: ids.contains) }
        let worker = self.worker
        queue.async { worker.forget(ids) }
        bump()
    }

    nonisolated static func directoryLookupContextID(_ id: String) -> Int {
        Int(id[..<(id.firstIndex(of: "\u{0}") ?? id.endIndex)]) ?? -1
    }

    /// The context a top-level module `head` imported by a document in
    /// `directory` (below `base`'s root) resolves in (G5 round 2): the
    /// directory's own context when `head` is a module or package there,
    /// else `base`; nil while the queue looks (scheduled here, with the load
    /// of `dotted` in whichever context it picks).
    func pythonDirectoryContext(base: Context, directory: String, head: String, dotted: String?,
                                names: [String]) -> Context? {
        let sibling = context(root: base.projectRoot, venv: base.venv, directory: directory, implicit: base.isImplicit)
        let id = "\(base.id)\u{0}\(directory)\u{0}\(head)"
        switch pythonDirectories[id] {
        case .looking:
            return nil
        case .known(let inDirectory, let validators):
            // Below an implicit root (no watcher): recheck the directory's
            // mtime now and then (a sibling created later is found).
            let now = ProcessInfo.processInfo.systemUptime
            if base.isImplicit, !validators.isEmpty,
               directoryChecked[id].map({ now - $0 >= configuration.revalidationInterval }) ?? true {
                directoryChecked[id] = now
                pending.append(.pythonDirectory(id: id, directory: directory, head: head, dotted: nil, names: [],
                                                base: base.snapshot, sibling: sibling.snapshot, validators: validators))
            }
            return inDirectory ? sibling : base
        case nil:
            pythonDirectories[id] = .looking
            requestCount += 1
            pending.append(.pythonDirectory(id: id, directory: directory, head: head, dotted: dotted, names: names,
                                            base: base.snapshot, sibling: sibling.snapshot, validators: nil))
            return nil
        }
    }

    /// The nearest venv of `directory` (inside `root`): `.some(path or nil)`
    /// when known, nil while the queue looks for it (scheduled here). A
    /// known answer in use is rechecked against the walked directories'
    /// mtimes now and then (a venv created later is picked up, T17.16).
    private func venv(forDirectory directory: String, root: String, implicit: Bool) -> String?? {
        if let entry = venvs[directory], entry.root == root {
            guard let probe = entry.probe else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            // Nothing to compare (every `stat` failed below an implicit
            // root): not asked again before `refreshImplicitRoots()`.
            let checkable = !(entry.isImplicit && probe.validators.isEmpty)
            if checkable, venvValidated[directory].map({ now - $0 >= configuration.revalidationInterval }) ?? true {
                venvValidated[directory] = now
                pendingVenvChecks.insert(directory)
            }
            return .some(probe.venv)
        }
        venvs[directory] = VenvEntry(root: root, probe: nil, isImplicit: implicit)
        requestCount += 1
        pending.append(.venv(directory: directory, root: root, validators: nil))
        return nil
    }

    /// What is known of `directory`'s implicit root, without scheduling anything.
    func implicitRootLookup(forDirectory directory: String) -> RootLookup? {
        if let lookup = implicitRoots[directory] { return lookup }
        return ImplicitProjectRoot.isBoundary(directory, home: configuration.homeDirectory) ? .known(nil, stale: false) : nil
    }

    /// The implicit root of a document in `directory` (G5): `.some(root or
    /// nil)` when known, nil while the queue looks for it (scheduled here —
    /// call only when a lookup needs the root). A boundary directory (home,
    /// `/`, a volume root) has none, known without touching the disk.
    func implicitRoot(forDirectory directory: String) -> String?? {
        switch implicitRoots[directory] {
        case .looking:
            return nil
        case .known(let root, let stale):
            if stale {
                // A background recheck (like a venv's): the answer stands meanwhile.
                implicitRoots[directory] = .known(root, stale: false)
                pendingRootChecks.insert(directory)
            }
            return .some(root)
        case nil:
            if ImplicitProjectRoot.isBoundary(directory, home: configuration.homeDirectory) {
                implicitRoots[directory] = .known(nil, stale: false)
                return .some(nil)
            }
            implicitRoots[directory] = .looking
            requestCount += 1
            pending.append(.implicitRoot(directory: directory, home: configuration.homeDirectory))
            return nil
        }
    }

    /// The import scope of a document (`path` nil: unsaved).
    func scope(forDocument path: String?) -> ImportScope {
        let root = path.flatMap { configuration.projectFolder($0) }
        // G5: outside every project folder, a saved document's root is
        // implicit, looked up when (and only if) a lookup needs it.
        if root == nil, let path, path.hasPrefix("/"), configuration.implicitRoots() {
            return ImportScope(service: self, implicitDocument: path)
        }
        let documentPath = root.flatMap { root in path.map { Self.path($0, spelledUnder: root) } }
        let base = context(root: root, venv: nil)
        if root != nil, listenerToken == nil, let workspace = configuration.workspace {
            let inbox = self.inbox, worker = self.worker, queue = self.queue
            listenerToken = workspace.addFileChangeListener { [weak self] paths in
                // The changed summaries are re-read on the queue right away;
                // the main thread merges them whenever it next runs.
                inbox.add(changes: paths)
                let items = inbox.items(for: paths)
                guard !items.isEmpty else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.applyInbox() } }
                    return
                }
                queue.async {
                    var result = worker.run(ImportJob(items: items, known: []))
                    result.refresh = true
                    inbox.add(result)
                    DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.applyInbox() } }
                }
            }
        }
        return ImportScope(service: self, scriptContext: base, documentPath: documentPath)
    }

    /// The Python context of a document (T17.16): `base` with the document's
    /// nearest venv; nil while the queue is still looking for it (only
    /// standard-library names resolve meanwhile). Asked only by Python
    /// lookups, so JS / TS documents never probe for a venv.
    func pythonContext(base: Context, documentPath: String?) -> Context? {
        guard let root = base.projectRoot, let documentPath else { return base }
        switch venv(forDirectory: ImportPath.parent(documentPath), root: root, implicit: base.isImplicit) {
        case .some(let venv): return venv == nil ? base : context(root: root, venv: venv, implicit: base.isImplicit)
        case .none: return nil
        }
    }

    /// `path` spelled under `root`, the project folder's stored form (T17.15c).
    /// The workspace index matches a document through `standardizingPath` and
    /// the folder's resolved path, so a document at `/private/tmp/p/a.js`
    /// (how AppKit spells an opened file) belongs to the folder `/tmp/p`, and
    /// a symlinked folder's documents to it; import paths are compared as
    /// strings, so the document path takes the root's spelling. Unchanged
    /// when no spelling of it is inside `root`.
    static func path(_ path: String, spelledUnder root: String) -> String {
        if ImportPath.isInside(path, root) { return path }
        let standardized = ProjectFolderStore.standardize(path)
        if ImportPath.isInside(standardized, root) { return standardized }
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let realPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard ImportPath.isInside(realPath, realRoot) else { return path }
        return root + realPath.dropFirst(realRoot.count)
    }

    func isStdlib(_ top: String) -> Bool { configuration.isStdlib(top) }

    // MARK: - Overlay lookups (evaluators, main thread)

    /// The Python summary of `key`; schedules a load when not known.
    /// `speculative`: a submodule probe (`pkg.name`), loaded only when the
    /// parent is a loaded package.
    func pythonModule(_ key: String, speculative: Bool = false) -> PythonModuleSummary? {
        if let module = cache.module(key) {
            noteUse(key, module)
            if case .python(let p) = module.content { return p }
            return nil
        }
        if let state = states[key] {
            if state == .missing { noteMissing(key) }
            return nil
        }
        if speculative {
            guard let dot = key.lastIndex(of: "."), let parent = cache.peek(String(key[..<dot])),
                  case .python(let p) = parent.content, p.stub.isPackage else { return nil }
        }
        requestPython(key, names: [])
        return nil
    }

    /// The JS / TS summary of `key`; schedules a load when not known.
    func scriptModule(_ key: String) -> ScriptModuleSummary? {
        if let module = cache.module(key) {
            noteUse(key, module)
            if case .script(let s) = module.content { return s }
            return nil
        }
        if states[key] == nil { requestScript(key) }
        return nil
    }

    /// Whether `key` is loaded (no scheduling, no recency).
    func isLoaded(_ key: String) -> Bool { cache.contains(key) }

    func state(_ key: String) -> State? {
        if states[key] == .missing { noteMissing(key) }
        return states[key]
    }

    /// A "not found" answer in use: recheck its site-packages mtimes now and
    /// then (a package installed later is found without a watcher).
    private func noteMissing(_ key: String) {
        guard missingValidators[key]?.isEmpty == false else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastValidated[key], now - last < configuration.revalidationInterval { return }
        lastValidated[key] = now
        pendingRevalidation.insert(key)
    }

    /// A summary in use: recheck its mtimes now and then. Project files rely
    /// on FSEvents instead, except under an implicit root (no watcher, G5).
    private func noteUse(_ key: String, _ module: ImportedModule) {
        guard !module.isProjectFile || isImplicitKey(key) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastValidated[key], now - last < configuration.revalidationInterval { return }
        lastValidated[key] = now
        pendingRevalidation.insert(key)
    }

    // MARK: - Requests

    func requestPython(_ key: String, names: [String]) {
        guard states[key] == nil, !cache.contains(key), let (context, dotted) = parse(key) else { return }
        // `import a.b.c` loads `a` and `a.b` with it.
        let parts = dotted.split(separator: ".")
        for k in 1..<max(1, parts.count) {
            let parent = context.prefix + parts[0..<k].joined(separator: ".")
            if states[parent] == nil, !cache.contains(parent) {
                states[parent] = .loading
                pending.append(.python(key: parent, context: context.snapshot, dotted: String(parent.dropFirst(context.prefix.count)),
                                       names: [], depth: 0))
            }
        }
        states[key] = .loading
        requestCount += 1
        pending.append(.python(key: key, context: context.snapshot, dotted: dotted, names: names, depth: 0))
    }

    func requestScript(_ key: String) {
        guard states[key] == nil, !cache.contains(key), let (context, path) = parse(key) else { return }
        states[key] = .loading
        requestCount += 1
        pending.append(.script(key: key, context: context.snapshot, path: path, depth: 0))
    }

    func requestSpecifier(_ specifier: String, importer: String, context: Context) -> SpecifierState {
        let id = importer + "\u{0}" + specifier
        if let state = specifiers[id] { return state }
        specifiers[id] = .loading
        requestCount += 1
        pending.append(.specifier(id: id, context: context.snapshot, importer: importer, specifier: specifier))
        return .loading
    }

    private func parse(_ key: String) -> (Context, String)? {
        guard key.hasPrefix("§"), let colon = key.firstIndex(of: ":"),
              let id = Int(key[key.index(after: key.startIndex)..<colon]), let context = contextsByID[id] else { return nil }
        return (context, String(key[key.index(after: colon)...]))
    }

    /// A module / listing key of an implicit root's context (G5).
    private func isImplicitKey(_ key: String) -> Bool { parse(key)?.0.isImplicit ?? false }

    /// Sends the requests and revalidations gathered so far to the queue.
    func flush() {
        guard !pending.isEmpty || !pendingRevalidation.isEmpty || !pendingVenvChecks.isEmpty
                || !pendingRootChecks.isEmpty else { return }
        var job = ImportJob(items: pending, known: Set(cache.allKeys).union(states.keys))
        pending.removeAll()
        for directory in pendingRootChecks {
            job.items.insert(.implicitRoot(directory: directory, home: configuration.homeDirectory), at: 0)
        }
        pendingRootChecks.removeAll()
        for directory in pendingVenvChecks {
            guard let entry = venvs[directory], let probe = entry.probe else { continue }
            job.items.append(.venv(directory: directory, root: entry.root, validators: probe.validators))
        }
        pendingVenvChecks.removeAll()
        for key in pendingRevalidation {
            if let module = cache.peek(key) {
                job.revalidate.append((key, module.validators))
            } else if states[key] == .missing, let validators = missingValidators[key] {
                job.revalidate.append((key, validators))
            }
        }
        pendingRevalidation.removeAll()
        statistics.jobs += 1
        let worker = self.worker
        let inbox = self.inbox
        queue.async { [weak self] in
            let result = worker.run(job)
            inbox.add(result)
            DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.applyInbox() } }
        }
    }

    /// Merges finished jobs and file events (main thread).
    @discardableResult
    func applyInbox() -> Bool {
        let (results, changes) = inbox.drain()
        guard !results.isEmpty || !changes.isEmpty else { return false }
        // `changed`: a pending request may now be answered differently;
        // `summaries`: summaries or resolutions changed (derived caches and
        // reused answers are stale). A "not found" changes neither.
        var changed = false
        var summaries = false
        cache.beginBatch()
        // File events first: a refresh in the same drain re-inserts what they drop.
        if !changes.isEmpty, filesChanged(changes) {
            changed = true
            summaries = true
        }
        for result in results {
            for (directory, root) in result.implicitRoots {
                guard let entry = implicitRoots[directory] else { continue }   // released meanwhile
                var known = false, same = false, stale = false
                if case .known(let previous, let again) = entry { known = true; same = previous == root; stale = again }
                // Marked stale again while this answer was on its way: rechecked once more.
                implicitRoots[directory] = .known(root, stale: stale)
                // The first answer, or another root: the document moves to
                // another context (answers reused before are stale).
                if !known || !same {
                    changed = true
                    summaries = true
                }
                // A root that changed on a recheck: the old one, when no
                // other directory uses it any more, is an orphan.
                if known, !same, case .known(let old?, _) = entry,
                   !implicitRoots.values.contains(where: { $0 == .known(old, stale: false) || $0 == .known(old, stale: true) }) {
                    evict(implicitRoot: old)
                }
            }
            for (id, inDirectory, validators) in result.pythonDirectories {
                guard let entry = pythonDirectories[id] else { continue }   // released / evicted meanwhile
                pythonDirectories[id] = .known(inDirectory: inDirectory, validators: validators)
                directoryChecked[id] = ProcessInfo.processInfo.systemUptime
                if case .known(let was, _) = entry, was == inDirectory { continue }
                // The first answer, or a sibling appeared / went: answers change.
                changed = true
                summaries = true
            }
            for (directory, probe) in result.venvs {
                guard let entry = venvs[directory] else { continue }   // released meanwhile
                venvs[directory]?.probe = probe
                venvValidated[directory] = ProcessInfo.processInfo.systemUptime
                // A new venv (or the first answer) moves the document to
                // another context: answers reused before are stale.
                if entry.probe?.venv != probe.venv || entry.probe == nil {
                    changed = true
                    summaries = true
                }
            }
            for (id, key) in result.specifiers {
                guard specifiers[id] != nil else { continue }   // released meanwhile
                specifiers[id] = key.map { .resolved($0) } ?? .missing
                changed = true
                // Resolving to a module (possibly cached already) changes answers.
                if key != nil { summaries = true }
            }
            for record in result.loaded {
                guard let (context, _) = parse(record.key), contextsByID[context.id] === context else { continue }
                // A refresh only replaces what a file event dropped (not what was evicted since).
                if result.refresh {
                    guard awaitingRefresh.remove(record.key) != nil || cache.contains(record.key) else { continue }
                }
                states[record.key] = nil
                guard cache.insert(record.module, for: record.key) else {
                    // Too large for the budget even names-only (R08): answered
                    // like a module not found — nothing re-requests it — and
                    // revalidated by its own files' mtimes (or dropped by a
                    // project file event), so an edited, smaller one is read again.
                    states[record.key] = .missing
                    missingValidators[record.key] = record.module.validators
                    lastValidated[record.key] = ProcessInfo.processInfo.systemUptime
                    loadedAt[record.key] = nil
                    statistics.rejectedModules += 1
                    changed = true
                    if !Self.isListingKey(record.key) { summaries = true }
                    continue
                }
                missingValidators[record.key] = nil
                watch(record.key, record.module, context)
                loadedAt[record.key] = result.finishedAt
                lastValidated[record.key] = ProcessInfo.processInfo.systemUptime
                statistics.loadedModules += 1
                changed = true
                // A listing changes no summary (derived caches stay).
                if !Self.isListingKey(record.key) { summaries = true }
            }
            for (key, validators) in result.missing where parse(key) != nil {
                states[key] = .missing
                missingValidators[key] = validators
                lastValidated[key] = ProcessInfo.processInfo.systemUptime
                statistics.missingModules += 1
                changed = true
            }
            statistics.revalidations += result.revalidated
            statistics.oversizedFiles += result.oversized
            for key in result.invalidated {
                cache.remove(key)
                states[key] = nil
                missingValidators[key] = nil
                lastValidated[key] = nil
                statistics.invalidations += 1
                changed = true
                if !Self.isListingKey(key) { summaries = true }
            }
        }
        if summaries { bump() }
        if changed { configuration.center.post(name: Self.didUpdateNotification, object: self) }
        return changed
    }

    /// Registers a project module's source for proactive re-reads on file events.
    private func watch(_ key: String, _ module: ImportedModule, _ context: Context) {
        guard module.isProjectFile, let source = module.sourcePath, context.projectRoot != nil,
              !context.isImplicit else { return }
        let path = String(key.dropFirst(context.prefix.count))
        let item: ImportJobItem = path.hasPrefix("/")
            ? .script(key: key, context: context.snapshot, path: path, depth: Self.reexportDepth)
            : .python(key: key, context: context.snapshot, dotted: path, names: [], depth: Self.reexportDepth)
        inbox.watch(source, item)
    }

    /// FSEvents paths of project folders: drops their summaries and every
    /// "not found" answer (a new file may now resolve).
    private func filesChanged(_ paths: [String]) -> Bool {
        var changed = false
        // Implicit roots have no stream (and `realPath` of one could wait
        // for a privacy prompt on the main thread): project folders only.
        let roots = contexts.values.filter { !$0.isImplicit }.compactMap { $0.projectRoot }
        let realRoots = roots.map { configuration.fileSystem.realPath($0) }
        let touched = paths.filter { p in
            zip(roots, realRoots).contains { ImportPath.isInside(p, $0.0) || ImportPath.isInside(p, $0.1) }
        }
        guard !touched.isEmpty else { return false }
        // A file event names the file; a rescan event names a directory.
        for key in cache.keys(where: { module in
            guard let source = module.sourcePath else { return false }
            return touched.contains { ImportPath.isInside(source, $0) }
        }) {
            cache.remove(key)
            awaitingRefresh.insert(key)
            lastValidated[key] = nil
            statistics.invalidations += 1
            changed = true
        }
        for (key, state) in states where state == .missing {
            states[key] = nil
            missingValidators[key] = nil
            changed = true
        }
        for (id, state) in specifiers where state != .loading {
            if case .resolved(let key) = state, cache.contains(key) { continue }
            specifiers[id] = nil
            changed = true
        }
        // A document directory's modules (G5 round 2): a file there was
        // created, changed or removed — look again on next use.
        for (id, lookup) in pythonDirectories where lookup != .looking {
            let directory = Self.directoryLookupDirectory(id)
            if touched.contains(where: { ImportPath.parent($0) == directory || ImportPath.isInside(directory, $0) }) {
                pythonDirectories[id] = nil
                directoryChecked[id] = nil
                changed = true
            }
        }
        return changed
    }

    nonisolated static func directoryLookupDirectory(_ id: String) -> String {
        let parts = id.split(separator: "\u{0}", omittingEmptySubsequences: false)
        return parts.count >= 2 ? String(parts[1]) : ""
    }

    /// G5: what implicit roots answered from the disk without a watcher is
    /// looked at again — their "not found" answers, unresolved specifiers
    /// and listings are dropped, venv probes that read nothing are
    /// forgotten, and each root is looked up again on its next use (still
    /// answering with the old one meanwhile). Called when an editor window
    /// becomes key (which includes the app becoming active), so a file
    /// created in another app, or access granted in System Settings, is seen
    /// after switching back. Main thread; no disk access here.
    public func refreshImplicitRoots() {
        guard !implicitRoots.isEmpty else { return }
        for (directory, lookup) in implicitRoots {
            if case .known(let root, _) = lookup, root != nil {
                implicitRoots[directory] = .known(root, stale: true)
            }
        }
        let roots = contexts.values.filter(\.isImplicit).compactMap(\.projectRoot)
        guard !roots.isEmpty else { return }
        var changed = false
        for (key, state) in states where state == .missing && isImplicitKey(key) {
            states[key] = nil
            missingValidators[key] = nil
            lastValidated[key] = nil
            changed = true
        }
        for key in cache.allKeys where Self.isListingKey(key) && isImplicitKey(key) {
            cache.remove(key)
            lastValidated[key] = nil
            changed = true
        }
        for (id, state) in specifiers where state != .loading {
            let importer = String(id[..<(id.firstIndex(of: "\u{0}") ?? id.endIndex)])
            guard roots.contains(where: { ImportPath.isInside(importer, $0) }) else { continue }
            if case .resolved(let key) = state, cache.contains(key) { continue }
            specifiers[id] = nil
            changed = true
        }
        for (id, lookup) in pythonDirectories {
            guard case .known(let inDirectory, let validators) = lookup, !inDirectory || validators.isEmpty,
                  roots.contains(where: { ImportPath.isInside(Self.directoryLookupDirectory(id), $0) }) else { continue }
            pythonDirectories[id] = nil
            directoryChecked[id] = nil
            changed = true
        }
        for (directory, entry) in venvs where entry.isImplicit && entry.probe?.validators.isEmpty == true {
            venvs[directory] = nil
            venvValidated[directory] = nil
            changed = true
        }
        if changed { bump() }
    }

    // MARK: - Listings (T17.16)

    /// Cached directory listings: `<context prefix>#<request>`.
    nonisolated static func isListingKey(_ key: String) -> Bool {
        guard let colon = key.firstIndex(of: ":") else { return false }
        return key[key.index(after: colon)...].hasPrefix("#")
    }

    /// The listing `request` of `context`; schedules it when not known (the
    /// scope is then marked pending). Validated by its directories' mtimes
    /// like a site-packages summary.
    func listing(_ request: ImportListingRequest, context: Context, scope: ImportScope) -> ImportListing? {
        let key = context.prefix + request.keyPart
        if let module = cache.module(key) {
            noteUse(key, module)
            if case .listing(let listing) = module.content { return listing }
            return nil
        }
        if states[key] == nil {
            states[key] = .loading
            requestCount += 1
            pending.append(.listing(key: key, context: context.snapshot, request: request))
        } else if states[key] == .missing {
            noteMissing(key)        // a listing the cache could not keep (R08)
        }
        if states[key] == .loading { scope.notePending() }
        return nil
    }

    /// The standard-library table's module names (dotted, sorted).
    var stdlibModuleNames: [String] {
        if let names = stdlibNames { return names }
        let names = configuration.stdlibModuleNames()
        stdlibNames = names
        return names
    }

    // MARK: - Tests

    /// Sends pending work, waits for the queue and merges the results
    /// (tests and benchmarks; never on the main thread in the app).
    @discardableResult
    func waitForImports(rounds: Int = 1) -> Bool {
        var changed = false
        for _ in 0..<rounds {
            flush()
            queue.sync {}
            if applyInbox() { changed = true }
        }
        return changed
    }

    /// Bytes / entries of the LRU (tests).
    var cacheForTesting: ImportSummaryCache { cache }
    var contextCount: Int { contexts.count }
    /// Implicit roots kept (G5 round 2, tests).
    var implicitRootsInUse: Set<String> { Set(implicitRootUse.keys) }
    var implicitContextCount: Int { contexts.values.filter(\.isImplicit).count }
    /// Whether any context of `root` (project or implicit) exists (tests).
    func hasContext(root: String) -> Bool { contexts.values.contains { $0.projectRoot == root } }
}

// MARK: - Scope

/// One request's view of imports: a document's context (project folder,
/// interpreter) and position (for relative imports). Records whether a
/// lookup is still pending (the controller refreshes when it arrives).
@MainActor
final class ImportScope {
    unowned let service: ImportService
    /// The Python context: the project folder with the document's nearest
    /// venv (T17.16, looked up on first use); nil while that venv (or the
    /// implicit root) is still being looked for.
    var context: ImportService.Context? {
        if let resolved = pythonContext { return resolved }
        guard let base = resolveRoot() else { return nil }
        let resolved = service.pythonContext(base: base.context, documentPath: base.documentPath)
        pythonContext = .some(resolved)
        return resolved
    }
    private var pythonContext: ImportService.Context??
    /// The project folder without a venv (JS / TS lookups); nil while the
    /// implicit root is being looked for.
    var scriptContext: ImportService.Context? { resolveRoot()?.context }
    /// The document's path when inside the project folder or implicit root
    /// (nil otherwise: relative imports and JS / TS packages are
    /// unavailable, and while the implicit root is being looked for).
    var documentPath: String? { resolveRoot()?.documentPath }
    private(set) var hasPending = false
    /// The document's own module name in the project (Python relative imports).
    var pythonDocument: (dotted: String, isPackage: Bool)? { resolveRoot()?.pythonDocument }
    /// A document whose root is implicit (G5): resolved on first need.
    let isImplicit: Bool

    private struct Root {
        let context: ImportService.Context
        let documentPath: String?
        let pythonDocument: (dotted: String, isPackage: Bool)?
    }
    private var root: Root?
    /// The document path whose implicit root `resolveRoot` looks up.
    private let implicitDocument: String?

    /// A document in a project folder (or none): the root is known.
    init(service: ImportService, scriptContext: ImportService.Context, documentPath: String?) {
        self.service = service
        isImplicit = false
        implicitDocument = nil
        root = Root(context: scriptContext, documentPath: documentPath,
                    pythonDocument: Self.pythonDocument(documentPath, root: scriptContext.projectRoot))
    }

    /// A saved document outside every project folder (G5).
    init(service: ImportService, implicitDocument path: String) {
        self.service = service
        isImplicit = true
        implicitDocument = path
    }

    /// The root this scope resolves against. **This is where a lookup
    /// "needs the root"** (G5): for an implicit root it is asked of the
    /// service (scheduled on the queue the first time); nil and pending
    /// while that answer is on its way. Never called for standard-library
    /// Python names or Node built-ins.
    private func resolveRoot() -> Root? {
        if let root { return root }
        guard let path = implicitDocument else { return nil }
        switch service.implicitRoot(forDirectory: ImportPath.parent(path)) {
        case .none:
            hasPending = true
            return nil
        case .some(let found):
            let context = service.context(root: found, venv: nil, implicit: true)
            let documentPath = found == nil ? nil : path
            let resolved = Root(context: context, documentPath: documentPath,
                                pythonDocument: Self.pythonDocument(documentPath, root: found))
            root = resolved
            return resolved
        }
    }

    /// The root is known without a lookup (a project folder, none, or an
    /// implicit root already found).
    var isRootKnown: Bool {
        if root != nil { return true }
        guard let path = implicitDocument else { return true }
        if case .known? = service.implicitRootLookup(forDirectory: ImportPath.parent(path)) { return true }
        return false
    }

    /// The document's dotted module name under `root` (nil: none).
    private static func pythonDocument(_ path: String?, root: String?) -> (dotted: String, isPackage: Bool)? {
        guard let root, let path, ImportPath.isInside(path, root) else { return nil }
        var relative = String(path.dropFirst(root.count)).split(separator: "/").map(String.init)
        let file = relative.popLast() ?? ""
        let stem = (file as NSString).deletingPathExtension
        let isPackage = stem == "__init__"
        if !isPackage { relative.append(stem) }
        return relative.contains(where: { $0.contains(".") || $0.isEmpty }) ? nil
            : (relative.joined(separator: "."), isPackage)
    }

    /// The document's directory when it lies below the root (G5 round 2):
    /// absolute imports look there first, as `sys.path[0]` of a script run
    /// from it. nil at the root itself, without a root, or while unknown.
    var documentDirectory: String? {
        guard let resolved = resolveRoot(), let root = resolved.context.projectRoot,
              let path = resolved.documentPath else { return nil }
        let directory = ImportPath.parent(path)
        return directory != root && ImportPath.isInside(directory, root) ? directory : nil
    }

    /// The context an absolute (level-0, non-stdlib) module with top-level
    /// name `head` resolves in: the document directory's when `head` is
    /// there, else the Python context; nil while either is being looked
    /// for (pending). `dotted` / `names`: loaded along with the lookup.
    func absoluteContext(head: String, dotted: String?, names: [String] = []) -> ImportService.Context? {
        guard let context else {
            hasPending = true
            return nil
        }
        guard let directory = documentDirectory else { return context }
        guard let found = service.pythonDirectoryContext(base: context, directory: directory, head: head,
                                                         dotted: dotted, names: names) else {
            hasPending = true
            return nil
        }
        return found
    }

    /// The overlay / table name of Python module `dotted` (`level` leading
    /// dots), nil while unknown. `names`: the names imported from it (a
    /// submodule check). Standard-library names never touch the disk.
    func python(_ dotted: String, level: Int = 0, names: [String] = []) -> String? {
        var absolute = dotted
        if level > 0 {
            guard let doc = pythonDocument,
                  let a = PythonModuleLocator.absolute(level: level, name: dotted, from: doc.dotted, isPackage: doc.isPackage),
                  !a.isEmpty else { return nil }
            absolute = a
        }
        guard let head = absolute.split(separator: ".").first.map(String.init), !head.isEmpty else { return nil }
        if level == 0, service.isStdlib(head) { return absolute }
        return pythonKey(absolute, names: names, fromDocument: level == 0)
    }

    /// `from . import x` in a module at the project root: `x` is a
    /// top-level module.
    func relativeBaseIsRoot(level: Int) -> Bool {
        guard let doc = pythonDocument else { return false }
        return PythonModuleLocator.absolute(level: level, name: "", from: doc.dotted, isPackage: doc.isPackage) == ""
    }

    /// The overlay key of absolute module `absolute` of this context (no
    /// standard-library check), nil while loading or when missing.
    /// `fromDocument`: an absolute import written in the document (its
    /// directory is searched first); relative imports resolve from the root.
    func pythonKey(_ absolute: String, names: [String] = [], fromDocument: Bool = false) -> String? {
        let resolved: ImportService.Context?
        if fromDocument, let head = absolute.split(separator: ".").first.map(String.init) {
            resolved = absoluteContext(head: head, dotted: absolute, names: names)
        } else {
            resolved = context
            if resolved == nil { hasPending = true }
        }
        guard let context = resolved else { return nil }
        let key = context.prefix + absolute
        if service.isLoaded(key), let summary = service.pythonModule(key) {
            for name in names where !ImportWorker.defines(summary.stub, name) && !service.isLoaded(key + "." + name) {
                if service.pythonModule(key + "." + name, speculative: true) == nil,
                   service.state(key + "." + name) == .loading { hasPending = true }
            }
            return key
        }
        if service.state(key) != .missing {
            service.requestPython(key, names: names)
            hasPending = true
        }
        return nil
    }

    /// The overlay name of the JS / TS module `specifier`, nil while unknown.
    func script(_ specifier: String) -> String? {
        // A Node built-in never asks for an implicit root (G5).
        if isImplicit, !isRootKnown, NodeBuiltinModules.isBuiltin(specifier) { return nil }
        guard let scriptContext, scriptContext.projectRoot != nil, let importer = documentPath else { return nil }
        switch service.requestSpecifier(specifier, importer: importer, context: scriptContext) {
        case .resolved(let key):
            if service.scriptModule(key) != nil { return key }
            if service.state(key) != .missing { hasPending = true }
            return nil
        case .loading:
            hasPending = true
            return nil
        case .missing:
            return nil
        }
    }

    /// A lookup of an imported module's own imports is still loading.
    func notePending() { hasPending = true }
}

// MARK: - Jobs

struct ImportContextSnapshot: Sendable {
    let id: Int
    let prefix: String
    let projectRoot: String?
    let venv: String?
    let interpreter: PythonInterpreterDiscovery
    /// Searched before the root (G5 round 2).
    var directory: String? = nil
}

enum ImportJobItem: Sendable {
    case python(key: String, context: ImportContextSnapshot, dotted: String, names: [String], depth: Int)
    case script(key: String, context: ImportContextSnapshot, path: String, depth: Int)
    case specifier(id: String, context: ImportContextSnapshot, importer: String, specifier: String)
    /// The nearest venv of a document directory (T17.16); `validators`: a
    /// recheck (skipped when none of them changed).
    case venv(directory: String, root: String, validators: [String: Double]?)
    /// The implicit root of a document directory (G5; `home`: never probed).
    case implicitRoot(directory: String, home: String)
    /// Whether top-level module `head` is in a document's `directory` (G5
    /// round 2); then loads `dotted` (if any) in `sibling` or `base`.
    /// `validators`: a recheck (skipped when unchanged).
    case pythonDirectory(id: String, directory: String, head: String, dotted: String?, names: [String],
                         base: ImportContextSnapshot, sibling: ImportContextSnapshot, validators: [String: Double]?)

    /// Contexts the item refers to (eviction drops queued items).
    var contextIDs: [Int] {
        switch self {
        case .python(_, let c, _, _, _), .script(_, let c, _, _), .specifier(_, let c, _, _), .listing(_, let c, _):
            return [c.id]
        case .pythonDirectory(_, _, _, _, _, let base, let sibling, _):
            return [base.id, sibling.id]
        case .venv, .implicitRoot:
            return []
        }
    }
    /// A directory listing for import-statement completion (T17.16).
    case listing(key: String, context: ImportContextSnapshot, request: ImportListingRequest)
}

/// What an import-statement completion lists (M17 T17.16). Paths are
/// absolute and spelled under the project root.
enum ImportListingRequest: Sendable, Equatable {
    /// Top-level modules and packages of every Python search root.
    case pythonTop
    /// Top-level modules and packages of the project root only (`from . import`
    /// in a module at the root).
    case pythonProjectTop
    /// Submodules of a (non-stdlib) package.
    case pythonPackage(String)
    /// Top-level modules and packages of a document's directory below the
    /// root (G5 round 2: searched first).
    case pythonDocumentDirectory(String)
    /// Files and subdirectories of a directory inside the project (`'./…/'`).
    case scriptDirectory(String)
    /// Packages of every `node_modules` from `directory` up to the project
    /// root; `scope` (`@x`): that scope's packages only.
    case scriptPackages(directory: String, scope: String?)
    /// Files and subdirectories of `subpath` inside `package` (`'pkg/…/'`).
    case scriptPackageDirectory(directory: String, package: String, subpath: String)

    var keyPart: String {
        switch self {
        case .pythonTop: return "#py"
        case .pythonProjectTop: return "#pyroot"
        case .pythonPackage(let dotted): return "#pkg:" + dotted
        case .pythonDocumentDirectory(let path): return "#pydir:" + path
        case .scriptDirectory(let path): return "#dir:" + path
        case .scriptPackages(let directory, let scope): return "#npm:" + directory + "\u{0}" + (scope ?? "")
        case .scriptPackageDirectory(let directory, let package, let subpath):
            return "#npmdir:" + directory + "\u{0}" + package + "/" + subpath
        }
    }
}

struct ImportJob: Sendable {
    var items: [ImportJobItem]
    /// Keys loaded, loading or known missing on the main thread.
    var known: Set<String>
    var revalidate: [(key: String, validators: [String: Double])] = []
}

struct ImportJobResult: Sendable {
    var loaded: [(key: String, module: ImportedModule)] = []
    /// Keys not found, with the site-packages mtimes the answer depends on.
    var missing: [(key: String, validators: [String: Double])] = []
    var specifiers: [(id: String, key: String?)] = []
    /// Venv probes (T17.16): document directory → nearest venv.
    var venvs: [(directory: String, probe: PythonVenvProbe)] = []
    /// Implicit roots (G5): document directory → root (nil: none).
    var implicitRoots: [(directory: String, root: String?)] = []
    /// Document-directory lookups (G5 round 2).
    var pythonDirectories: [(id: String, inDirectory: Bool, validators: [String: Double])] = []
    var invalidated: [String] = []
    var revalidated = 0
    /// Source files skipped for their size (over `readByteLimit`, R09).
    var oversized = 0
    /// A refresh after a project file changed (FSEvents), started on the
    /// event queue without waiting for the main thread.
    var refresh = false
    /// When the queue finished it (`systemUptime`).
    var finishedAt: TimeInterval = 0
}

/// Finished jobs and file events waiting for the main thread.
final class ImportInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [ImportJobResult] = []
    private var changes: [String] = []
    /// Project source file (realpath) → the job item that re-reads it.
    private var watched: [String: ImportJobItem] = [:]

    func watch(_ path: String, _ item: ImportJobItem?) {
        lock.lock(); watched[path] = item; lock.unlock()
    }

    func unwatchAll() {
        lock.lock(); watched.removeAll(); lock.unlock()
    }

    /// Items re-reading the watched files an event batch names.
    func items(for paths: [String]) -> [ImportJobItem] {
        lock.lock(); defer { lock.unlock() }
        guard !watched.isEmpty else { return [] }
        var out: [ImportJobItem] = []
        for (path, item) in watched where paths.contains(where: { ImportPath.isInside(path, $0) }) { out.append(item) }
        return out
    }

    func add(_ result: ImportJobResult) {
        lock.lock(); results.append(result); lock.unlock()
    }

    func add(changes paths: [String]) {
        lock.lock(); changes += paths; lock.unlock()
    }

    func drain() -> ([ImportJobResult], [String]) {
        lock.lock(); defer { lock.unlock() }
        let out = (results, changes)
        results = []
        changes = []
        return out
    }
}

/// The queue side: search paths per context, lookup, reading, summaries.
/// Confined to `ImportService.queue`.
final class ImportWorker: @unchecked Sendable {
    let fs: ImportFileSystem
    let isStdlib: @Sendable (String) -> Bool
    /// Source files over this are never read (R09).
    let readByteLimit: Int
    private var pythonPaths: [Int: PythonSearchPaths] = [:]
    /// Source files skipped for their size so far (reported per job).
    private var oversizedReads = 0

    init(fs: ImportFileSystem, isStdlib: @escaping @Sendable (String) -> Bool,
         readByteLimit: Int = ImportService.readByteLimit) {
        self.fs = fs
        self.isStdlib = isStdlib
        self.readByteLimit = readByteLimit
    }

    func reset() { pythonPaths.removeAll() }

    /// Evicted contexts (G5 round 2).
    func forget(_ ids: Set<Int>) { for id in ids { pythonPaths[id] = nil } }

    func paths(_ context: ImportContextSnapshot) -> PythonSearchPaths {
        if let cached = pythonPaths[context.id],
           cached.validators.allSatisfy({ fs.info($0.key)?.modificationTime == $0.value }) {
            return cached
        }
        var derived = PythonSearchPaths.derive(projectRoot: context.projectRoot, venv: context.venv,
                                               interpreter: context.interpreter, fs: fs)
        // G5 round 2: the document's directory first (`sys.path[0]`).
        if let directory = context.directory {
            derived.roots.insert(PythonSearchRoot(path: directory, kind: .project, isSitePackages: false), at: 0)
            if let info = fs.info(directory) { derived.validators[directory] = info.modificationTime }
        }
        pythonPaths[context.id] = derived
        return derived
    }

    func run(_ job: ImportJob) -> ImportJobResult {
        var result = ImportJobResult()
        var queue = job.items
        var done = Set<String>()
        var reads = 0
        let oversizedBefore = oversizedReads
        while !queue.isEmpty {
            let item = queue.removeFirst()
            switch item {
            case .implicitRoot(let directory, let home):
                result.implicitRoots.append((directory, ImplicitProjectRoot.find(from: directory, home: home, fs: fs)))
            case .pythonDirectory(let id, let directory, let head, let dotted, let names, let base, let sibling,
                                  let validators):
                if let validators, !validators.isEmpty,
                   validators.allSatisfy({ fs.info($0.key)?.modificationTime == $0.value }) { continue }
                // A regular module or package there (a bare directory is a
                // namespace portion: the root's regular one wins, as in Python).
                let local = PythonSearchPaths(roots: [PythonSearchRoot(path: directory, kind: .project, isSitePackages: false)])
                let inDirectory = PythonModuleLocator.locate(head, in: local, fs: fs)?.file != nil
                var checked: [String: Double] = [:]
                if let info = fs.info(directory) { checked[directory] = info.modificationTime }
                result.pythonDirectories.append((id, inDirectory, checked))
                guard let dotted else { continue }
                let target = inDirectory ? sibling : base
                let parts = dotted.split(separator: ".")
                for k in 1...max(1, parts.count) {
                    let sub = parts[0..<min(k, parts.count)].joined(separator: ".")
                    let key = target.prefix + sub
                    guard !job.known.contains(key), !done.contains(key) else { continue }
                    queue.append(.python(key: key, context: target, dotted: sub, names: k == parts.count ? names : [],
                                         depth: 0))
                }
            case .venv(let directory, let root, let validators):
                if let validators, !validators.isEmpty,
                   validators.allSatisfy({ fs.info($0.key)?.modificationTime == $0.value }) { continue }
                result.venvs.append((directory, PythonVenvProbe.find(from: directory, projectRoot: root, fs: fs)))
            case .listing(let key, let context, let request):
                guard done.insert(key).inserted else { continue }
                result.loaded.append((key, list(request, context: context)))
            case .specifier(let id, let context, let importer, let specifier):
                guard let root = context.projectRoot,
                      let file = ScriptModuleLocator.resolve(specifier, from: importer, projectRoot: root, fs: fs) else {
                    result.specifiers.append((id, nil))
                    continue
                }
                let key = context.prefix + file
                result.specifiers.append((id, key))
                if !job.known.contains(key), !done.contains(key) {
                    queue.append(.script(key: key, context: context, path: file, depth: 0))
                }
            case .python(let key, let context, let dotted, let names, let depth):
                guard done.insert(key).inserted else { continue }
                guard reads < ImportService.modulesPerJob || depth == 0 else { continue }
                reads += 1
                var skipped: [String: Double] = [:]
                guard let (module, summary) = loadPython(dotted, context: context, skipped: &skipped) else {
                    // A file too large to read: also its own mtime (an edit
                    // that shrinks it gives it another chance).
                    result.missing.append((key, paths(context).validators.merging(skipped) { a, _ in a }))
                    continue
                }
                result.loaded.append((key, module))
                guard depth < ImportService.reexportDepth else { continue }
                var next: [(String, [String])] = summary.dependencies
                // `from pkg import name`: `name` may be a submodule.
                for name in names where !Self.defines(summary.stub, name) { next.append((dotted + "." + name, [])) }
                for (dep, depNames) in next {
                    let parts = dep.split(separator: ".")
                    for k in 1...parts.count {
                        let sub = parts[0..<k].joined(separator: ".")
                        let depKey = context.prefix + sub
                        guard !job.known.contains(depKey), !done.contains(depKey) else { continue }
                        queue.append(.python(key: depKey, context: context, dotted: sub,
                                             names: k == parts.count ? depNames : [], depth: depth + 1))
                    }
                }
            case .script(let key, let context, let path, let depth):
                guard done.insert(key).inserted else { continue }
                guard reads < ImportService.modulesPerJob || depth == 0 else { continue }
                reads += 1
                var skipped: [String: Double] = [:]
                guard let module = loadScript(path, key: key, context: context, skipped: &skipped) else {
                    result.missing.append((key, skipped))
                    continue
                }
                result.loaded.append((key, module))
                guard depth < ImportService.reexportDepth, case .script(let summary) = module.content else { continue }
                for dep in summary.dependencies where !job.known.contains(dep) && !done.contains(dep) {
                    queue.append(.script(key: dep, context: context, path: String(dep.dropFirst(context.prefix.count)),
                                         depth: depth + 1))
                }
            }
        }
        for (key, validators) in job.revalidate {
            result.revalidated += 1
            if validators.contains(where: { fs.info($0.key)?.modificationTime != $0.value }) { result.invalidated.append(key) }
        }
        result.oversized = oversizedReads - oversizedBefore
        result.finishedAt = ProcessInfo.processInfo.systemUptime
        return result
    }

    static func defines(_ stub: PythonModuleStub, _ name: String) -> Bool {
        stub.class(named: name) != nil || stub.function(named: name) != nil || stub.variable(named: name) != nil
            || stub.alias(named: name) != nil || stub.import(named: name) != nil
    }

    /// Text of a source file (UTF-8, Latin-1 fallback), its size and mtime;
    /// nil when it cannot be read. A file over `readByteLimit` is not read
    /// at all (its size comes from `stat`, R09): nil, its mtime in `skipped`.
    private func read(_ path: String, skipped: inout [String: Double]) -> (NSString, Int, Double)? {
        guard let info = fs.info(path), !info.isDirectory else { return nil }
        guard info.size <= readByteLimit else {
            oversizedReads += 1
            skipped[path] = info.modificationTime
            return nil
        }
        guard let data = fs.contents(path) else { return nil }
        guard data.count <= readByteLimit else {          // grew since `stat`
            oversizedReads += 1
            skipped[path] = info.modificationTime
            return nil
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return (text as NSString, info.size, info.modificationTime)
    }

    private func loadPython(_ dotted: String, context: ImportContextSnapshot,
                            skipped: inout [String: Double]) -> (ImportedModule, PythonModuleSummary)? {
        let paths = self.paths(context)
        guard let location = PythonModuleLocator.locate(dotted, in: paths, fs: fs) else { return nil }
        let summaryContext = PythonSummaryContext(dotted: dotted, isPackage: location.isPackage, isStub: location.isStub,
                                                  keyPrefix: context.prefix, isStdlib: isStdlib)
        var validators: [String: Double] = [:]
        if location.root.isSitePackages, let info = fs.info(location.root.path) { validators[location.root.path] = info.modificationTime }
        let summary: PythonModuleSummary
        var source: String?
        if let file = location.file {
            guard let (text, size, mtime) = read(file, skipped: &skipped) else { return nil }
            validators[file] = mtime
            source = fs.realPath(file)
            summary = PythonModuleSummarizer.summarize(text, context: summaryContext,
                                                       namesOnly: size > ImportService.namesOnlySourceBytes)
        } else {
            summary = PythonModuleSummary(stub: PythonModuleStub(name: summaryContext.key, isPackage: true, all: nil, imports: [],
                                                                 starImports: [], typeVars: [], aliases: [], variables: [],
                                                                 functions: [], classes: []),
                                          kinds: nil, dependencies: [])
        }
        for dir in location.packageDirectories.prefix(1) {
            if let info = fs.info(dir) { validators[dir] = info.modificationTime }
        }
        let module = ImportedModule(content: .python(summary), sourcePath: source, validators: validators,
                                    isProjectFile: location.root.kind == .project)
        return (module, summary)
    }

    private func loadScript(_ path: String, key: String, context: ImportContextSnapshot,
                            skipped: inout [String: Double]) -> ImportedModule? {
        guard let root = context.projectRoot, let (text, size, mtime) = read(path, skipped: &skipped) else { return nil }
        let fs = self.fs
        let summaryContext = ScriptSummaryContext(key: key, path: path, dialect: ScriptModuleLocator.dialect(of: path)) { spec in
            ScriptModuleLocator.resolve(spec, from: path, projectRoot: root, fs: fs).map { context.prefix + $0 }
        }
        let summary = ScriptModuleSummarizer.summarize(text, context: summaryContext,
                                                       namesOnly: size > ImportService.namesOnlySourceBytes)
        var validators: [String: Double] = [path: mtime]
        // The enclosing node_modules and package directory (mtime checks).
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        if let k = components.lastIndex(of: "node_modules") {
            let modules = components[0...k].joined(separator: "/")
            if let info = fs.info(modules) { validators[modules] = info.modificationTime }
            var end = k + 1
            if end < components.count, components[end].hasPrefix("@") { end += 1 }
            if end < components.count - 1 {
                let package = components[0...end].joined(separator: "/")
                if let info = fs.info(package) { validators[package] = info.modificationTime }
            }
        }
        let inNodeModules = path.contains("/node_modules/")
        return ImportedModule(content: .script(summary), sourcePath: fs.realPath(path), validators: validators,
                              isProjectFile: !inNodeModules)
    }
}
