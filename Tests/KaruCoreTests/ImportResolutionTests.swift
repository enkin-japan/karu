import AppKit
import Foundation
import Testing
@testable import KaruCore

// M17 T17.13 — import resolution (plan §9): lookup rules and order per
// language, export summaries, the LRU cap, the `.pth` safety rule, the
// no-project-folder rule, invalidation, module toggles and the
// no-process rule. Every test reads `Tests/Fixtures/M17/imports/` (or a
// temporary copy of it) through an injected project-folder root and
// interpreter; nothing reads the user's folders or Application Support.

enum ImportFixtures {
    static let root: String = {
        URL(fileURLWithPath: #filePath)                     // Tests/KaruCoreTests/ImportResolutionTests.swift
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/M17/imports").path
    }()
    static var python: String { root + "/python" }
    static var ts: String { root + "/ts" }
    static var interpreter: String { root + "/interp/bin/python3" }

    /// A temporary copy of a fixture project (tests that edit files).
    static func copy(_ name: String) -> (path: String, cleanup: () -> Void) {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("KaruImportTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let target = base.appendingPathComponent(name)
        try! FileManager.default.copyItem(atPath: root + "/" + name, toPath: target.path)
        let real = SystemImportFileSystem().realPath(target.path)
        return (real, { try? FileManager.default.removeItem(at: base) })
    }
}

/// Records every path the resolvers touch (and, T17.16, the ones touched
/// on the main thread: there should be none).
final class RecordingFileSystem: ImportFileSystem, @unchecked Sendable {
    private let base: ImportFileSystem
    private let lock = NSLock()

    /// Records the calls `base` answers (G5: a failing or blocking one).
    init(base: ImportFileSystem = SystemImportFileSystem()) { self.base = base }

    /// How often each path was asked for (any call).
    var counts: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return paths.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }
    private var paths: [String] = []
    private var mainPaths: [String] = []
    private var infoPaths: [String] = []
    private var readPaths: [String] = []

    var touched: [String] {
        lock.lock(); defer { lock.unlock() }
        return paths
    }

    var touchedOnMainThread: [String] {
        lock.lock(); defer { lock.unlock() }
        return mainPaths
    }

    /// Paths `contents` was called for (R09: a file over its limit never is).
    var read: [String] {
        lock.lock(); defer { lock.unlock() }
        return readPaths
    }

    /// Paths `info` was called for.
    var statted: [String] {
        lock.lock(); defer { lock.unlock() }
        return infoPaths
    }

    private func note(_ path: String) {
        let main = Thread.isMainThread
        lock.lock(); paths.append(path); if main { mainPaths.append(path) }; lock.unlock()
    }

    func info(_ path: String) -> ImportFileInfo? {
        note(path)
        lock.lock(); infoPaths.append(path); lock.unlock()
        return base.info(path)
    }
    func contents(_ path: String) -> Data? {
        note(path)
        lock.lock(); readPaths.append(path); lock.unlock()
        return base.contents(path)
    }
    func list(_ path: String) -> [String]? { note(path); return base.list(path) }
    func list(_ path: String, limit: Int) -> (names: [String], truncated: Bool)? {
        note(path); return base.list(path, limit: limit)
    }
    func realPath(_ path: String) -> String { note(path); return base.realPath(path) }
}

/// An import service over a project root and the fixture interpreter,
/// plus documents to ask for member candidates.
@MainActor
final class ImportHarness {
    let fs: RecordingFileSystem
    let service: ImportService
    let pythonTables = PythonTypeTables(store: .shared)
    let scriptTables = ScriptTypeTables(store: .shared)
    let suite = "ImportResolutionTests-\(UUID().uuidString)"
    let defaults: UserDefaults
    let center = NotificationCenter()
    let modules: ModuleSettings
    final class RootBox: @unchecked Sendable { var path: String?; init(_ p: String?) { path = p } }
    let rootBox: RootBox
    var projectRoot: String? {
        get { rootBox.path }
        set { rootBox.path = newValue }
    }

    init(projectRoot: String?, interpreter: String? = ImportFixtures.interpreter, workspace: WorkspaceIndex? = nil,
         byteLimit: Int = ImportService.summaryByteLimit, moduleByteLimit: Int = ImportService.moduleByteLimit,
         revalidation: TimeInterval = 2, readByteLimit: Int = ImportService.readByteLimit,
         implicitRoots: Bool = false, home: String = NSHomeDirectory(), base: ImportFileSystem? = nil,
         implicitRootLimit: Int = 8) {
        fs = RecordingFileSystem(base: base ?? SystemImportFileSystem())
        defaults = TestDefaults.make(suite)
        modules = ModuleSettings(defaults: defaults, center: center)
        rootBox = RootBox(projectRoot)
        let discovery = interpreter.map { PythonInterpreterDiscovery.fixed($0) } ?? .none
        var config = ImportService.Configuration(fileSystem: fs, projectFolder: { _ in nil }, interpreter: { discovery },
                                                 revalidationInterval: revalidation, moduleSettings: modules, center: center,
                                                 workspace: workspace, byteLimit: byteLimit, moduleByteLimit: moduleByteLimit,
                                                 readByteLimit: readByteLimit, homeDirectory: home,
                                                 implicitRootLimit: implicitRootLimit)
        let modules = self.modules
        // G5: implicit roots follow the cross-file index module, as in the app.
        if implicitRoots { config.implicitRoots = { modules.isEnabled(.crossFileIndex) } }
        let box = rootBox
        config.projectFolder = { path in
            guard let root = box.path, modules.isEnabled(.crossFileIndex), ImportPath.isInside(path, root) else {
                return nil
            }
            return root
        }
        service = ImportService(configuration: config)
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
    }

    /// A document at `path` with `source` (caret marked by `|`).
    func document(_ source: String, language: String = "python", path: String?) -> ImportDocument {
        ImportDocument(source, language: language, path: path, harness: self)
    }

    /// Member names at the caret once imports settled (nil: unknown).
    func names(_ source: String, language: String = "python", at path: String?) -> [String]? {
        document(source, language: language, path: path).names
    }

    /// Sends pending work and waits for the import queue without blocking
    /// the main actor (other tests' main-queue work keeps running).
    func settle() async {
        service.flush()
        let queue = service.queue
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
        service.applyInbox()
    }

    func namesAsync(_ source: String, language: String = "python", at path: String?) async -> [String]? {
        await document(source, language: language, path: path).namesAsync()
    }
}

@MainActor
final class ImportDocument {
    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
    let analysis: DocumentAnalysis
    let inference: TypeInferenceService
    let caret: Int
    let path: String?
    let harness: ImportHarness
    let hub = TextStorageObserverHub()

    init(_ source: String, language: String, path: String?, harness: ImportHarness) {
        let ns = source as NSString
        let bar = ns.range(of: "|", options: .backwards)
        precondition(bar.location != NSNotFound, "mark the caret with |")
        caret = bar.location
        textView.string = ns.replacingCharacters(in: bar, with: "")
        analysis = DocumentAnalysis(textView: textView, moduleSettings: harness.modules, moduleCenter: NotificationCenter(),
                                    scheduler: AnalysisScheduler())
        analysis.setLanguage(identifier: language)
        hub.add(analysis)
        textView.textStorage?.delegate = hub
        inference = TypeInferenceService(tables: harness.pythonTables, scriptTables: harness.scriptTables,
                                         imports: harness.service)
        // Correctness, not latency: no budget abort under a loaded test run.
        inference.budgetMilliseconds = 5_000
        self.path = path
        self.harness = harness
    }

    var text: NSString { textView.textStorage!.mutableString }

    var dot: Int {
        let start = IdentifierText.runStart(before: caret, in: text, dollar: true) ?? caret
        return start - 1
    }

    /// One request, no waiting.
    func request() -> [Candidate]? {
        inference.memberCandidates(analysis: analysis, text: text, dot: dot, documentPath: path)
            .map { CandidateEngine.ranked($0) }
    }

    /// Requests until no import is pending (bounded).
    var candidates: [Candidate]? {
        var result = request()
        var rounds = 0
        while inference.lastRequestPendingImports, rounds < 12 {
            harness.service.waitForImports()
            result = request()
            rounds += 1
        }
        return result
    }

    var names: [String]? { candidates?.map(\.name) }

    func namesAsync() async -> [String]? {
        var result = request()
        var rounds = 0
        while inference.lastRequestPendingImports, rounds < 12 {
            await harness.settle()
            result = request()
            rounds += 1
        }
        return result?.map(\.name)
    }

    func detail(_ name: String) -> String? { candidates?.first { $0.name == name }?.detail }
}

// MARK: - Python

@MainActor
@Suite("T17.13 Python imports")
struct PythonImportTests {
    let main = ImportFixtures.python + "/main.py"

    @Test func packageReexportsAndAll() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let names = try #require(h.names("import myapp\nmyapp.|", at: main))
        #expect(names.contains("User") && names.contains("Admin") && names.contains("make_user"))
        #expect(names.contains("VERSION") && names.contains("util"))
        // `__all__` decides what a star import exports and what is listed.
        #expect(!names.contains("_private_helper"))
        #expect(!names.contains("services") && !names.contains("models"))
    }

    @Test func importedClassMembersAndPrecision() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let doc = h.document("from myapp import User\nu = User(\"a\")\nu.|", path: main)
        let names = try #require(doc.names)
        for n in ["name", "age", "email", "greet", "display", "anonymous", "kind"] { #expect(names.contains(n), "\(n)") }
        // Precision: nothing of a subclass or another module.
        #expect(!names.contains("ban") && !names.contains("promote") && !names.contains("slugify"))
        #expect(doc.detail("greet") == "() -> str")
        #expect(doc.detail("name") == "str")
        let admin = try #require(h.names("from myapp import Admin\nAdmin(\"x\").|", at: main))
        #expect(admin.contains("ban") && admin.contains("greet"))
        #expect(admin.firstIndex(of: "ban")! < admin.firstIndex(of: "greet")!)
    }

    @Test func functionSignaturesAcrossModules() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let names = try #require(h.names("from myapp.services import make_user\nmake_user(\"a\").|", at: main))
        #expect(names.contains("greet") && !names.contains("ban"))
        let doc = h.document("import myapp\nmyapp.|", path: main)
        #expect(doc.detail("make_user") == "(name: str) -> User")
    }

    @Test func relativeImportsFromTheDocument() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let probe = ImportFixtures.python + "/myapp/sub/probe.py"
        let names = try #require(h.names("from ..models import User\nUser(\"a\").|", at: probe))
        #expect(names.contains("greet"))
        // `.deep` relative to the document; `deep` itself imports `..models` and `..services`.
        let found = try #require(h.names("from . import deep\ndeep.find(\"x\").|", at: probe))
        #expect(found.contains("greet") && found.contains("email"))
        let dotted = try #require(h.names("import myapp.util\nmyapp.util.|", at: main))
        #expect(dotted.contains("slugify") && dotted.contains("count"))
    }

    @Test func reexportDepthIsLimitedToThree() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        // chain/__init__ → l1 → l2 → l3 (three hops): resolved.
        #expect(h.names("from chain import Near\nNear().|", at: main)?.contains("close") == true)
        // … → l3 → l4 (four hops): unknown.
        #expect(h.names("from chain import Far\nFar().|", at: main) == nil)
    }

    @Test func stubsBeforeSources() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let client = try #require(h.names("import typedpkg\ntypedpkg.connect(\"u\").|", at: main))
        #expect(client.contains("get") && client.contains("close") && client.contains("base_url"))
        #expect(!client.contains("implementation_only"))
        let response = try #require(h.names("import typedpkg\ntypedpkg.Client().get(\"u\").|", at: main))
        #expect(Set(response).isSuperset(of: ["status", "json", "raise_for_status"]))
    }

    @Test func sourceOnlyPackage() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let engine = try #require(h.names("from plainpkg import Engine\nEngine().|", at: main))
        #expect(Set(engine).isSuperset(of: ["speed", "label", "start", "stop"]))
        // An unannotated `return Engine()` gives the return type.
        let started = try #require(h.names("from plainpkg import start_engine\nstart_engine().|", at: main))
        #expect(started.contains("speed"))
        // `return self` → the same class.
        #expect(h.names("from plainpkg import Engine\nEngine().start().|", at: main)?.contains("stop") == true)
    }

    @Test func lookupOrder() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        // ① project root over ② the venv.
        let shadowed = try #require(h.names("import shadowed\nshadowed.|", at: main))
        #expect(shadowed.contains("FromProject") && !shadowed.contains("FromVenv"))
        // ② the venv over ③ the interpreter.
        let venv = try #require(h.names("import venvonly\nvenvonly.|", at: main))
        #expect(venv.contains("FromVenv") && !venv.contains("FromInterpreter"))
        // ③ interpreter site-packages, and its stdlib directory.
        #expect(h.names("import interponly\ninterponly.|", at: main)?.contains("FromInterpreter") == true)
        #expect(h.names("import stdextra\nstdextra.|", at: main)?.contains("from_stdlib_dir") == true)
        // The standard library resolves to the built-in typeshed tables first.
        let json = try #require(h.names("import json\njson.|", at: main))
        #expect(json.contains("dumps") && !json.contains("project_json_only"))
        // A namespace package (no `__init__`).
        #expect(h.names("import notapackage.inner\nnotapackage.inner.|", at: main)?.contains("namespaced") == true)
    }

    @Test func pthPathLinesOnly() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        #expect(h.names("import pthmod\npthmod.|", at: main)?.contains("FromPth") == true)
        // The `import hidden` line is never read as a path (nor executed).
        #expect(h.names("import hiddenmod\nhiddenmod.|", at: main) == nil)
        #expect(!h.fs.touched.contains { $0.contains("import hidden") })
        #expect(PythonSearchPaths.pthPathLines(Data("# c\n\npath/a\nimport x; y()\nimport\tz\n  /abs  \n".utf8))
                == ["path/a", "/abs"])
    }

    @Test func noProjectFolderReadsOnlyInterpreterPaths() throws {
        let (dir, cleanup) = ImportFixtures.copy("python")
        defer { cleanup() }
        // A document outside every project folder, next to modules it imports.
        let h = ImportHarness(projectRoot: nil)
        let doc = dir + "/main.py"
        #expect(h.names("import shadowed\nshadowed.|", at: doc) == nil)
        #expect(h.names("from .myapp import User\nUser().|", at: doc) == nil)
        #expect(h.names("import interponly\ninterponly.|", at: doc)?.contains("FromInterpreter") == true)
        #expect(h.names("import json\njson.|", at: doc)?.contains("dumps") == true)
        // An unsaved buffer: the same.
        #expect(h.names("import interponly\ninterponly.|", at: nil)?.contains("FromInterpreter") == true)
        let interp = ImportFixtures.root + "/interp"
        let touched = h.fs.touched
        #expect(!touched.isEmpty)
        #expect(touched.allSatisfy { ImportPath.isInside($0, interp) }, "\(touched.filter { !ImportPath.isInside($0, interp) })")
        #expect(!touched.contains { ImportPath.isInside($0, dir) })
    }

    @Test func noInterpreterNoPathThree() throws {
        let h = ImportHarness(projectRoot: nil, interpreter: nil)
        #expect(h.names("import interponly\ninterponly.|", at: nil) == nil)
        #expect(h.names("import os\nos.|", at: nil)?.contains("getcwd") == true)
        #expect(h.fs.touched.isEmpty)
    }
}

// MARK: - Interpreter discovery

@Suite("T17.13 interpreter discovery")
struct InterpreterDiscoveryTests {
    @Test func layoutFromExecutable() {
        let fs = SystemImportFileSystem()
        let layout = PythonInterpreterLayout.derive(executable: ImportFixtures.interpreter, fs: fs)
        #expect(layout.stdlib == ImportFixtures.root + "/interp/lib/python3.13")
        #expect(layout.sitePackages == [ImportFixtures.root + "/interp/lib/python3.13/site-packages"])
    }

    @Test func venvFromPyvenvCfg() {
        let fs = SystemImportFileSystem()
        let paths = PythonSearchPaths.derive(projectRoot: ImportFixtures.python, interpreter: .none, fs: fs)
        let kinds = paths.roots.map(\.kind)
        #expect(kinds.first == .project)
        #expect(paths.roots.contains { $0.path.hasSuffix(".venv/lib/python3.13/site-packages") && $0.kind == .venv })
        #expect(paths.roots.contains { $0.path == ImportFixtures.python + "/pth_extra" })
    }

    @Test func neverStartsTheLoginShell() {
        final class Counter: @unchecked Sendable { var runs = 0 }
        let counter = Counter()
        let login = LoginShellPath(shell: "/bin/zsh", timeout: 1) { _, _, _ in counter.runs += 1; return nil }
        // Not captured yet: no system interpreter, and the shell is not run.
        #expect(login.cachedPathIfCaptured == nil)
        let discovery = PythonInterpreterDiscovery(preference: RunToolPreference(source: .system),
                                                   managedBinDirectory: { nil },
                                                   cachedLoginPath: { login.cachedPathIfCaptured })
        #expect(discovery.executable(fs: SystemImportFileSystem()) == nil)
        #expect(counter.runs == 0)
        // Once Run captured it, its directories are searched (the /usr/bin shim skipped).
        let captured = LoginShellPath(shell: "/bin/zsh", timeout: 1) { _, _, _ in
            "\(LoginShellPath.beginMarker)/usr/bin:\(ImportFixtures.root)/interp/bin\(LoginShellPath.endMarker)"
        }
        _ = captured.path
        let found = PythonInterpreterDiscovery(preference: RunToolPreference(source: .auto), managedBinDirectory: { nil },
                                               cachedLoginPath: { captured.cachedPathIfCaptured })
        #expect(found.executable(fs: SystemImportFileSystem()) == ImportFixtures.interpreter)
    }

    /// Plan §9 / T17.13 acceptance: import resolution never launches a process.
    @Test func importsSourcesNeverLaunchProcesses() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/KaruCore/Imports")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        #expect(files.count >= 6)
        let forbidden = [#"\bProcess\b"#, #"\bposix_spawn"#, #"\bsystem\s*\("#, #"\bNSTask\b"#, #"\bSyncCommand\b"#,
                         #"\bexecv"#, #"\bpopen\b"#, #"LoginShellPath\.shared\.path\b"#, #"\.resolve\(\s*\.python"#]
        for file in files {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            for pattern in forbidden {
                #expect(text.range(of: pattern, options: .regularExpression) == nil, "\(file): \(pattern)")
            }
        }
    }
}

// MARK: - JS / TS

@MainActor
@Suite("T17.13 JS/TS imports")
struct ScriptImportTests {
    let main = ImportFixtures.ts + "/src/main.ts"

    func ts(_ h: ImportHarness, _ source: String, _ language: String = "typescript") -> [String]? {
        h.names(source, language: language, at: language == "javascript" ? ImportFixtures.ts + "/src/probe.js" : main)
    }

    @Test func relativeImportWithIndexAndClassMembers() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        let doc = h.document("import { User } from \"./models\";\nconst u = new User(\"a\", 1);\nu.|", language: "typescript",
                             path: main)
        let names = try #require(doc.names)
        #expect(Set(names).isSuperset(of: ["name", "greet", "label"]))
        // Precision: private / protected / static members and other classes' members are not listed.
        #expect(!names.contains("secret") && !names.contains("age") && !names.contains("count")
                && !names.contains("create") && !names.contains("ban"))
        #expect(doc.detail("greet") == "() -> string")
        let statics = try #require(ts(h, "import { User } from \"./models\";\nUser.|"))
        #expect(statics.contains("create") && statics.contains("count") && !statics.contains("greet"))
        #expect(ts(h, "import { User } from \"./models\";\nUser.create(\"a\").|")?.contains("greet") == true)
    }

    @Test func crossModuleInheritanceAndReexports() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        let admin = try #require(ts(h, "import { Admin } from \"./models/admin\";\nnew Admin(\"a\", 1).|"))
        #expect(admin.contains("ban") && admin.contains("greet"))
        #expect(admin.firstIndex(of: "ban")! < admin.firstIndex(of: "greet")!)
        // `export * from` and `export { Admin as SuperUser } from`.
        let util = try #require(ts(h, "import * as util from \"./util\";\nutil.|"))
        #expect(Set(util).isSuperset(of: ["helper", "settings", "User", "SuperUser"]))
        #expect(!util.contains("Profile") && !util.contains("UserId"))      // types, not values
        #expect(ts(h, "import * as util from \"./util\";\nnew util.SuperUser(\"a\", 1).|")?.contains("ban") == true)
        #expect(ts(h, "import { helper } from \"./util\";\nhelper(1).|")?.contains("toUpperCase") == true)
        #expect(ts(h, "import { settings } from \"./util\";\nsettings.|").map(Set.init) == ["debug", "level"])
        // An imported interface used as an annotation.
        let profile = try #require(ts(h, "import type { Profile } from \"./models\";\nlet p: Profile;\np.|"))
        #expect(Set(profile) == ["id", "tags", "owner"])
        #expect(ts(h, "import { Profile } from \"./models\";\nlet p: Profile;\np.owner!.|")?.contains("greet") == true)
    }

    @Test func requireAndCommonJS() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        let legacy = try #require(ts(h, "const legacy = require(\"./legacy\");\nlegacy.|", "javascript"))
        #expect(legacy.contains("legacyFn") && legacy.contains("Legacy"))
        let inst = try #require(ts(h, "const { Legacy } = require(\"./legacy\");\nnew Legacy().|", "javascript"))
        #expect(inst.contains("run") && inst.contains("ready"))
        // A `.js` specifier names the TypeScript source next to it.
        #expect(ts(h, "import { fromJsSpecifier } from \"./esmhelper.js\";\nfromJsSpecifier().|")?.contains("toFixed") == true)
    }

    @Test func packageWithTypes() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        let client = try #require(ts(h, "import { connect } from \"typed-lib\";\nconnect(\"u\").|"))
        #expect(Set(client).isSuperset(of: ["baseUrl", "request", "close"]))
        #expect(!client.contains("jsOnlyName"))
        #expect(ts(h, "import Client from \"typed-lib\";\nnew Client().|")?.contains("request") == true)
        let reply = try #require(ts(h, "import { connect } from \"typed-lib\";\nasync function f() {\n  (await connect(\"u\").request(\"p\")).|\n}"))
        #expect(Set(reply) == ["status", "body"])
    }

    @Test func exportsConditionsAndSubpaths() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        #expect(ts(h, "import { condMain } from \"cond-lib\";\ncondMain().|").map(Set.init) == ["ok", "reason"])
        #expect(ts(h, "import { extraValue } from \"cond-lib/extra\";\nextraValue.|").map(Set.init) == ["size", "name"])
        #expect(ts(h, "import { alpha } from \"cond-lib/feature/alpha\";\nalpha().|") == ["alphaOnly"])
        #expect(ts(h, "import { wrongCond } from \"cond-lib\";\nwrongCond().|") == nil)
    }

    @Test func typesPackagesAndJavaScriptOnly() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        // `@types/untyped-js` before the package's JavaScript.
        #expect(ts(h, "import { fromTypes } from \"untyped-js\";\nfromTypes().|").map(Set.init) == ["label", "size"])
        // A `.js`-only package (JSDoc `@returns`, `this.x =` fields).
        let widget = try #require(ts(h, "const pj = require(\"plain-js\");\npj.makeWidget().|", "javascript"))
        #expect(widget.contains("render") && widget.contains("size"))
        #expect(ts(h, "import { Widget } from \"plain-js\";\nnew Widget().|")?.contains("render") == true)
        #expect(ts(h, "import { Scoped } from \"@scope/scoped\";\nnew Scoped().|") == ["hello"])
    }

    @Test func neverAboveTheProjectFolder() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.ts)
        #expect(ts(h, "import { aboveProject } from \"above-pkg\";\naboveProject().|") == nil)
        #expect(!h.fs.touched.contains { $0.hasPrefix(ImportFixtures.root + "/node_modules") })
        // Without a project folder nothing is read for JS / TS.
        let none = ImportHarness(projectRoot: nil)
        #expect(ts(none, "import { User } from \"./models\";\nnew User(\"a\", 1).|") == nil)
        #expect(none.fs.touched.allSatisfy { !$0.hasPrefix(ImportFixtures.ts) })
    }

    @Test func locatorRules() {
        #expect(ScriptModuleLocator.splitPackage("@scope/pkg/a/b") == ("@scope/pkg", "a/b"))
        #expect(ScriptModuleLocator.splitPackage("pkg") == ("pkg", ""))
        #expect(ScriptModuleLocator.typesName("@scope/pkg") == "scope__pkg")
        let exports: [String: Any] = [".": ["import": "./m.mjs", "types": "./m.d.ts"],
                                      "./sub/*": ["default": "./lib/*.js"], "./x": "./x.js"]
        #expect(ScriptModuleLocator.exportTarget(exports, subpath: ".") == "./m.d.ts")
        #expect(ScriptModuleLocator.exportTarget(exports, subpath: "./sub/deep/y") == "./lib/deep/y.js")
        #expect(ScriptModuleLocator.exportTarget(exports, subpath: "./x") == "./x.js")
        #expect(ScriptModuleLocator.exportTarget(exports, subpath: "./nope") == nil)
        #expect(ScriptModuleLocator.exportTarget("./only.js", subpath: ".") == "./only.js")
        #expect(ScriptModuleLocator.exportTarget(["require": ["default": "./c.cjs"]], subpath: ".") == "./c.cjs")
    }
}

// MARK: - Caps, invalidation, toggles

/// A temporary project folder (real path).
private func temporaryProject(_ files: [String: String]) -> (path: String, cleanup: () -> Void) {
    let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("KaruImportTests-\(UUID().uuidString)", isDirectory: true)
    for (relative, text) in files {
        let url = base.appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }
    return (SystemImportFileSystem().realPath(base.path), { try? FileManager.default.removeItem(at: base) })
}

private func write(_ path: String, _ text: String) {
    try! Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

@MainActor
@Suite("T17.13 caps and invalidation")
struct ImportCapTests {
    @Test func budgetConstants() {
        #expect(ImportService.summaryByteLimit == 8 * 1024 * 1024)
        #expect(ImportService.namesOnlySourceBytes == 2 * 1024 * 1024)
        #expect(ImportService.reexportDepth == 3)
    }

    @Test func sourcesOverTwoMegabytesKeepNamesOnly() async throws {
        var py = "class Big:\n    def method(self) -> int:\n        return 1\n\n"
        var ts = "export class Big {\n  method(): number { return 1; }\n}\n"
        var k = 0
        while py.utf8.count <= ImportService.namesOnlySourceBytes {
            py += "def function_\(k)(value: int) -> int:\n    return value + \(k)\n\n"
            ts += "export function function\(k)(value: number): number {\n  return value + \(k);\n}\n"
            k += 1
        }
        while ts.utf8.count <= ImportService.namesOnlySourceBytes {
            ts += "export const constant\(k) = \(k);\n"
            k += 1
        }
        let (root, cleanup) = temporaryProject(["big.py": py, "src/big.ts": ts, "small.py": "class Small:\n    x: int\n"])
        defer { cleanup() }
        let h = ImportHarness(projectRoot: root, interpreter: nil)
        let names = try #require(await h.namesAsync("import big\nbig.|", at: root + "/main.py"))
        #expect(names.contains("Big") && names.contains("function_0") && names.contains("function_\(k / 2)"))
        // Names only: no types.
        #expect(h.names("import big\nbig.Big().|", at: root + "/main.py") == nil)
        #expect(h.names("import big\nbig.function_0(1).|", at: root + "/main.py") == nil)
        let key = try #require(h.service.cacheForTesting.allKeys.first { $0.hasSuffix(":big") })
        #expect(h.service.cacheForTesting.peek(key)?.isNamesOnly == true)
        #expect(h.names("import small\nsmall.Small().|", at: root + "/main.py")?.filter { !$0.hasPrefix("__") } == ["x"])
        let tsNames = try #require(await h.namesAsync("import * as b from \"./big\";\nb.|", language: "typescript",
                                                      at: root + "/src/main.ts"))
        #expect(tsNames.contains("Big") && tsNames.contains("function0"))
        #expect(h.names("import { Big } from \"./big\";\nnew Big().|", language: "typescript", at: root + "/src/main.ts") == nil)
    }

    @Test func moduleOverItsCapKeepsNamesOnly() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python, moduleByteLimit: 400)
        let main = ImportFixtures.python + "/main.py"
        let names = try #require(h.names("import myapp.models\nmyapp.models.|", at: main))
        #expect(names.contains("User") && names.contains("Admin"))
        #expect(h.names("from myapp.models import User\nUser(\"a\").|", at: main) == nil)
        let cache = h.service.cacheForTesting
        #expect(cache.degradations > 0)
        #expect(cache.allKeys.allSatisfy { cache.peek($0)?.isNamesOnly == true || (cache.peek($0)?.approximateBytes ?? 0) <= 400 })
    }

    @Test func lruCapDegradesOldestFirst() throws {
        let main = ImportFixtures.python + "/main.py"
        // Measure the full set, then cap below it.
        let full = ImportHarness(projectRoot: ImportFixtures.python)
        for source in ["import myapp\nmyapp.|", "import typedpkg\ntypedpkg.|", "import plainpkg\nplainpkg.|"] {
            _ = full.names(source, at: main)
        }
        let total = full.service.cacheForTesting.bytes
        #expect(total > 0)
        // Room for the newest batch, not for everything: older modules degrade.
        let limit = total * 5 / 6
        let h = ImportHarness(projectRoot: ImportFixtures.python, byteLimit: limit)
        _ = h.names("import myapp\nmyapp.|", at: main)
        _ = h.names("import typedpkg\ntypedpkg.|", at: main)
        // The newest module stays complete; the cache never exceeds its cap.
        let engine = try #require(h.names("from plainpkg import Engine\nEngine().|", at: main))
        #expect(engine.contains("speed"))
        let cache = h.service.cacheForTesting
        #expect(cache.bytes <= limit)
        #expect(cache.degradations + cache.evictions > 0)
        // A degraded module is still listed by name.
        let myapp = try #require(h.names("import myapp\nmyapp.|", at: main))
        #expect(myapp.contains("User"))
        print("T17.13 LRU: full set \(total) B, cap \(limit) B → \(cache.bytes) B, \(cache.count) modules, "
              + "\(cache.degradations) reduced to names, \(cache.evictions) evicted")
    }

    @Test func savingAnotherProjectFileIsReflectedWithinOneSecond() async throws {
        let (root, cleanup) = ImportFixtures.copy("python")
        defer { cleanup() }
        let fixture = IndexFixture()
        let index = WorkspaceIndex(root: fixture.root, store: fixture.store, modules: fixture.modules, center: fixture.center)
        index.start()
        #expect(index.addFolder(URL(fileURLWithPath: root)))
        let deadline = Date().addingTimeInterval(10)
        while !index.isRunning(root).stream, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(index.isRunning(root).stream)
        let h = ImportHarness(projectRoot: root, workspace: index)
        let doc = h.document("from myapp.models import User\nUser(\"a\").|", path: root + "/main.py")
        #expect(await doc.namesAsync()?.contains("greet") == true)
        let models = root + "/myapp/models.py"
        let original = try String(contentsOfFile: models, encoding: .utf8)
        let cache = h.service.cacheForTesting
        let key = try #require(cache.allKeys.first { $0.hasSuffix(":myapp.models") })
        func hasMember(_ name: String) -> Bool {
            guard case .python(let p)? = cache.peek(key)?.content else { return false }
            return p.stub.class(named: "User")?.member(named: name) != nil
        }
        // Pipeline: save → FSEvents → the queue re-reads the module (no main
        // thread involved; asserted). End to end: until the document's member
        // request shows it (includes waiting for the main actor; reported).
        var pipeline: [Double] = [], endToEnd: [Double] = []
        for trial in 0..<10 {
            let edited = original.replacingOccurrences(of: "    def greet(self) -> str:",
                                                       with: "    def wave\(trial)(self) -> int:\n        return \(trial)\n\n    def greet(self) -> str:")
            let start = ProcessInfo.processInfo.systemUptime
            write(models, edited)
            while ProcessInfo.processInfo.systemUptime - start < 5, !hasMember("wave\(trial)") {
                h.service.applyInbox()
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            #expect(hasMember("wave\(trial)"), "trial \(trial)")
            #expect(await doc.namesAsync()?.contains("wave\(trial)") == true)
            endToEnd.append(ProcessInfo.processInfo.systemUptime - start)
            pipeline.append((h.service.loadedAt[key] ?? .infinity) - start)
        }
        index.removeFolder(root)
        func stats(_ v: [Double]) -> (Double, Double) { let s = v.sorted(); return (s[s.count / 2], s.last!) }
        let (p50, maximum) = stats(pipeline), (e50, emax) = stats(endToEnd)
        print(String(format: "T17.13 save → summary re-read: p50 %.0f ms, max %.0f ms; → visible in the request: p50 %.0f ms, "
                     + "max %.0f ms (n=%d)", p50 * 1000, maximum * 1000, e50 * 1000, emax * 1000, pipeline.count))
        #expect(p50 <= 1.0 && maximum <= 1.0)
    }

    @Test func sitePackagesChangesByModificationTime() throws {
        let (root, cleanup) = ImportFixtures.copy("python")
        defer { cleanup() }
        // No FSEvents: only the mtime checks see site-packages changes.
        let h = ImportHarness(projectRoot: root, revalidation: 0)
        let main = root + "/main.py"
        let site = root + "/.venv/lib/python3.13/site-packages"
        let source = "import venvonly\nvenvonly.FromVenv().|"
        func own(_ names: [String]?) -> [String]? { names?.filter { !$0.hasPrefix("__") } }
        #expect(own(h.names(source, at: main)) == ["venv_only"])
        // Edit the package: the next request (a new evaluation) revalidates it on the queue.
        write(site + "/venvonly/__init__.py", "class FromVenv:\n    def venv_only(self) -> int:\n        return 1\n\n"
              + "    def reinstalled(self) -> int:\n        return 2\n")
        _ = h.document(source, path: main).request()
        h.service.waitForImports()
        #expect(h.service.statistics.invalidations >= 1)
        #expect(h.names(source, at: main)?.contains("reinstalled") == true)
        // A package installed later: the site-packages mtime changes.
        #expect(h.names("import freshpkg\nfreshpkg.|", at: main) == nil)
        try FileManager.default.createDirectory(atPath: site + "/freshpkg", withIntermediateDirectories: true)
        write(site + "/freshpkg/__init__.py", "def installed() -> int:\n    return 1\n")
        _ = h.document("import freshpkg\nfreshpkg.|", path: main).request()
        h.service.waitForImports()
        #expect(h.names("import freshpkg\nfreshpkg.|", at: main)?.contains("installed") == true)
    }

    @Test func venvCreatedAfterTheFirstLookupIsPickedUp() throws {
        // T17.15c: a project opened before `uv venv` / `python -m venv`: the
        // search paths had no venv and nothing to revalidate, so its packages
        // stayed missing until Karu restarted.
        let (root, cleanup) = temporaryProject(["main.py": "\n"])
        defer { cleanup() }
        let h = ImportHarness(projectRoot: root, interpreter: nil, revalidation: 0)
        let main = root + "/main.py"
        let source = "import latepkg\nlatepkg.|"
        #expect(h.names(source, at: main) == nil)
        let site = root + "/.venv/lib/python3.13/site-packages"
        try FileManager.default.createDirectory(atPath: site + "/latepkg", withIntermediateDirectories: true)
        write(root + "/.venv/pyvenv.cfg", "home = /usr/bin\nversion_info = 3.13\n")
        write(site + "/latepkg/__init__.py", "def late() -> int:\n    return 1\n")
        _ = h.document(source, path: main).request()
        h.service.waitForImports()
        #expect(h.names(source, at: main)?.contains("late") == true)
    }

    @Test func documentPathTakesTheProjectRootSpelling() throws {
        // T17.15c: AppKit spells an opened file `/private/tmp/…` while the
        // project folder is stored standardized (`/tmp/…`); JS / TS packages
        // and Python relative imports compared the two as strings and found
        // nothing.
        let (root, cleanup) = temporaryProject(["a.js": "\n"])
        defer { cleanup() }
        let standardRoot = ProjectFolderStore.standardize(root)
        #expect(ImportService.path(root + "/a.js", spelledUnder: standardRoot) == standardRoot + "/a.js")
        #expect(ImportService.path(standardRoot + "/a.js", spelledUnder: standardRoot) == standardRoot + "/a.js")
        // A symlinked folder: its documents opened through the real path.
        let link = NSTemporaryDirectory() + "KaruImportLink-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root)
        defer { try? FileManager.default.removeItem(atPath: link) }
        #expect(ImportService.path(root + "/a.js", spelledUnder: link) == link + "/a.js")
        // Outside the root: unchanged.
        #expect(ImportService.path("/usr/bin/env", spelledUnder: standardRoot) == "/usr/bin/env")
    }

    @Test func moduleTogglesReleaseEverything() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let main = ImportFixtures.python + "/main.py"
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
        #expect(!h.service.isReleased && h.service.retainedBytes > 0)
        h.modules.setEnabled(false, for: .typeInference)
        #expect(h.service.isReleased && h.service.retainedBytes == 0)
        h.modules.setEnabled(true, for: .typeInference)
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
        // Cross-file index off: released; afterwards no project folder (① / ②),
        // while stdlib stubs and the interpreter (③) keep working.
        h.modules.setEnabled(false, for: .crossFileIndex)
        #expect(h.service.isReleased)
        #expect(h.names("import shadowed\nshadowed.|", at: main) == nil)
        #expect(h.names("import interponly\ninterponly.|", at: main)?.contains("FromInterpreter") == true)
        #expect(h.names("import json\njson.|", at: main)?.contains("dumps") == true)
        h.modules.setEnabled(false, for: .completion)
        #expect(h.service.isReleased)
    }

    @Test func openPopupRefreshesWhenSummariesArrive() throws {
        let h = ImportHarness(projectRoot: ImportFixtures.python)
        let textView = EditorTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let scroll = NSScrollView(frame: textView.frame)
        scroll.documentView = textView
        let window = NSWindow(contentRect: textView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }
        let hub = TextStorageObserverHub()
        textView.string = "import myapp\nmyapp"
        textView.textStorage?.delegate = hub
        let controller = CompletionController(textView: textView, moduleSettings: h.modules, moduleCenter: h.center,
                                              scheduler: AnalysisScheduler(), importService: h.service)
        controller.documentURLProvider = { URL(fileURLWithPath: ImportFixtures.python + "/main.py") }
        hub.add(controller)
        textView.completionKeyHandler = controller
        controller.setLanguage(identifier: "python")
        controller.indexDocument()
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText(".", replacementRange: NSRange(location: NSNotFound, length: 0))
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: ".", charactersIgnoringModifiers: ".", isARepeat: false,
                                     keyCode: 0)!
        controller.textViewDidInsertKey(event)
        // The module is still loading: no inferred members yet.
        #expect(controller.isWaitingForImportsForTesting)
        #expect(!controller.currentCandidatesForTesting.contains { $0.name == "User" })
        // Its summary arrives (and the ones it re-exports from): the popup refreshes at the same caret.
        for _ in 0..<6 where !controller.currentCandidatesForTesting.contains(where: { $0.name == "User" }) {
            h.service.waitForImports()
        }
        let candidates = controller.currentCandidatesForTesting
        #expect(candidates.contains { $0.name == "User" && $0.source == .inferredType })
        #expect(candidates.contains { $0.name == "make_user" })
        controller.dismissCompletion()
    }
}

// MARK: - G5 implicit roots

/// An in-memory disk: `entries` are files, their ancestors directories.
/// `fails`: every call fails (access denied). Never reads the real disk.
final class FakeImportFileSystem: ImportFileSystem, @unchecked Sendable {
    private let files: [String: String]
    private let directories: Set<String>
    let fails: Bool

    init(_ files: [String: String] = [:], fails: Bool = false) {
        self.files = files
        self.fails = fails
        var dirs = Set<String>()
        for path in files.keys {
            var dir = ImportPath.parent(path)
            while dir != "/", !dir.isEmpty, dirs.insert(dir).inserted { dir = ImportPath.parent(dir) }
        }
        directories = dirs
    }

    func info(_ path: String) -> ImportFileInfo? {
        guard !fails else { return nil }
        if let text = files[path] { return ImportFileInfo(isDirectory: false, size: text.utf8.count, modificationTime: 1) }
        return directories.contains(path) ? ImportFileInfo(isDirectory: true, size: 0, modificationTime: 1) : nil
    }
    func contents(_ path: String) -> Data? { fails ? nil : files[path].map { Data($0.utf8) } }
    func list(_ path: String) -> [String]? {
        guard !fails, directories.contains(path) else { return nil }
        let lead = path + "/"
        let children = (Array(files.keys) + Array(directories)).filter { $0.hasPrefix(lead) }
            .map { String($0.dropFirst(lead.count)) }.filter { !$0.contains("/") }
        return Array(Set(children))
    }
    func realPath(_ path: String) -> String { path }
}

/// Every call waits until `release()` (a privacy prompt the user has not
/// answered yet), then answers from `base`.
final class BlockingImportFileSystem: ImportFileSystem, @unchecked Sendable {
    private let base: ImportFileSystem
    private let condition = NSCondition()
    private var open = false
    private var waiting = 0

    init(base: ImportFileSystem = SystemImportFileSystem()) { self.base = base }

    /// Calls blocked so far.
    var blockedCalls: Int {
        condition.lock(); defer { condition.unlock() }
        return waiting
    }

    func release() {
        condition.lock(); open = true; condition.broadcast(); condition.unlock()
    }

    private func gate() {
        condition.lock()
        if !open { waiting += 1 }
        while !open { condition.wait() }
        condition.unlock()
    }

    func info(_ path: String) -> ImportFileInfo? { gate(); return base.info(path) }
    func contents(_ path: String) -> Data? { gate(); return base.contents(path) }
    func list(_ path: String) -> [String]? { gate(); return base.list(path) }
    func list(_ path: String, limit: Int) -> (names: [String], truncated: Bool)? { gate(); return base.list(path, limit: limit) }
    func realPath(_ path: String) -> String { gate(); return base.realPath(path) }
}

/// A temporary directory holding `files` (real path) — G5 documents outside
/// every project folder. A project marker is written where a test wants the
/// root, so the walk never depends on the temporary directory's ancestors.
private func implicitProject(_ files: [String: String]) -> (path: String, cleanup: () -> Void) {
    temporaryProject(files)
}

/// `path` is a marker probe of a directory on the way from `documentDirectory`
/// up (≤ 6 levels), and that directory is not a boundary.
private func isMarkerProbe(_ path: String, from documentDirectory: String, home: String = NSHomeDirectory()) -> Bool {
    guard ImplicitProjectRoot.markers.contains(ImportPath.lastComponent(path)) else { return false }
    let dir = ImportPath.parent(path)
    guard ImportPath.isInside(documentDirectory, dir), !ImplicitProjectRoot.isBoundary(dir, home: home) else { return false }
    let levels = documentDirectory.dropFirst(dir.count).split(separator: "/").count
    return levels <= ImplicitProjectRoot.maxLevels
}

@MainActor
@Suite("G5 implicit roots: selection")
struct ImplicitRootSelectionTests {
    let home = "/Users/someone"

    func find(_ dir: String, _ files: [String]) -> (root: String?, probed: [String]) {
        let fake = RecordingFileSystem(base: FakeImportFileSystem(Dictionary(uniqueKeysWithValues: files.map { ($0, "") })))
        let root = ImplicitProjectRoot.find(from: dir, home: home, fs: fake)
        return (root, fake.touched)
    }

    @Test func markerInTheDocumentsDirectory() {
        #expect(find("/w/proj", ["/w/proj/.git/HEAD", "/w/proj/main.py"]).root == "/w/proj")
        #expect(find("/w/proj", ["/w/proj/pyproject.toml"]).root == "/w/proj")
    }

    @Test func markerTwoLevelsUp() {
        let (root, probed) = find("/w/repo/a/b", ["/w/repo/package.json", "/w/repo/a/b/main.ts"])
        #expect(root == "/w/repo")
        // Nothing above the root.
        #expect(probed.allSatisfy { ImportPath.isInside($0, "/w/repo") }, "\(probed)")
    }

    @Test func sixLevelsAtMostThenTheDocumentsDirectory() {
        let doc = "/w/l7/l6/l5/l4/l3/l2/l1/l0"
        // Level 6 (`/w/l7/l6`) is still walked; level 7 (`/w/l7`) is not.
        #expect(find(doc, ["/w/l7/l6/go.mod"]).root == "/w/l7/l6")
        let (root, probed) = find(doc, ["/w/l7/Cargo.toml"])
        #expect(root == doc)
        #expect(!probed.contains { ImportPath.parent($0) == "/w/l7" || ImportPath.parent($0) == "/w" })
        #expect(probed.allSatisfy { isMarkerProbe($0, from: doc, home: home) })
    }

    @Test func neverHomeRootOrAVolumeRoot() {
        // Home holds a marker: never probed, never the root.
        let (inHome, probedHome) = find(home + "/proj", [home + "/.git/HEAD", home + "/proj/main.py"])
        #expect(inHome == home + "/proj")
        #expect(!probedHome.contains { ImportPath.parent($0) == home })
        // `/` holds a marker.
        let (atTop, probedTop) = find("/proj", ["/.git/HEAD", "/proj/main.py"])
        #expect(atTop == "/proj")
        #expect(!probedTop.contains { ImportPath.parent($0) == "/" })
        // A volume root holds a marker.
        let (onVolume, probedVolume) = find("/Volumes/Disk/proj/src", ["/Volumes/Disk/.git/HEAD"])
        #expect(onVolume == "/Volumes/Disk/proj/src")
        #expect(!probedVolume.contains { ImportPath.parent($0) == "/Volumes/Disk" || ImportPath.parent($0) == "/Volumes" })
        // A document directly in one of them: no implicit root, nothing probed.
        for dir in [home, home + "/", "/", "/Volumes/Disk"] {
            let (root, probed) = find(dir, [ImportPath.join(dir, ".git/HEAD")])
            #expect(root == nil && probed.isEmpty, "\(dir)")
        }
        #expect(ImplicitProjectRoot.isBoundary("/Volumes/Disk/", home: home))
        #expect(!ImplicitProjectRoot.isBoundary("/Volumes/Disk/a", home: home))
    }

    @Test func documentDirectlyInHomeGetsNoImplicitRoot() throws {
        let (home, cleanup) = implicitProject(["main.py": "\n", "helper.py": "def greet() -> str:\n    return ''\n",
                                               ".git/HEAD": "\n"])
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true, home: home)
        #expect(h.names("import helper\nhelper.|", at: home + "/main.py") == nil)
        #expect(h.fs.touched.isEmpty, "\(h.fs.touched)")
    }
}

@MainActor
@Suite("G5 implicit roots: resolution", .serialized)
struct ImplicitRootResolutionTests {
    static let python: [String: String] = [
        "proj/pyproject.toml": "\n",
        "proj/main.py": "\n",
        "proj/helper.py": "def greet() -> str:\n    return 'hi'\n\nVALUE = 1\n",
        "proj/pkg/__init__.py": "\n",
        "proj/pkg/mod.py": "class Y:\n    def y_method(self) -> int:\n        return 1\n",
        "proj/pkg/inner.py": "\n",
        "proj/pkg/sub/__init__.py": "class Z:\n    def z_method(self) -> int:\n        return 1\n",
        "proj/.venv/pyvenv.cfg": "home = /usr/bin\nversion_info = 3.13\n",
        "proj/.venv/lib/python3.13/site-packages/venvpkg/__init__.py": "def from_venv() -> int:\n    return 1\n",
    ]

    static let script: [String: String] = [
        "web/package.json": "{\"name\": \"web\"}\n",
        "web/src/main.ts": "\n",
        "web/src/helper.ts": "export function hi(): string { return ''; }\n",
        "web/lib/x.ts": "export class X {\n  xMethod(): number { return 1; }\n}\n",
        "web/node_modules/minipkg/package.json": "{\"name\": \"minipkg\", \"types\": \"index.d.ts\"}\n",
        "web/node_modules/minipkg/index.d.ts": "export declare function mini(): string;\n",
        "outside/y.ts": "export class Y {\n  yMethod(): number { return 1; }\n}\n",
    ]

    let interp = ImportFixtures.root + "/interp"

    @Test func pythonResolvesAroundTheDocument() throws {
        let (base, cleanup) = implicitProject(Self.python)
        defer { cleanup() }
        let root = base + "/proj"
        let h = ImportHarness(projectRoot: nil, implicitRoots: true)
        let main = root + "/main.py"
        let helper = try #require(h.names("import helper\nhelper.|", at: main))
        #expect(helper.contains("greet") && helper.contains("VALUE"))
        #expect(h.names("from helper import greet\ngreet().|", at: main)?.contains("upper") == true)
        // A `.venv` under the root; the interpreter (③) still.
        #expect(h.names("import venvpkg\nvenvpkg.|", at: main)?.contains("from_venv") == true)
        #expect(h.names("import interponly\ninterponly.|", at: main)?.contains("FromInterpreter") == true)
        // Relative imports inside a package under the root (the root found 1 level up).
        let inner = root + "/pkg/inner.py"
        #expect(h.names("from . import mod\nmod.Y().|", at: inner)?.contains("y_method") == true)
        #expect(h.names("from .sub import Z\nZ().|", at: inner)?.contains("z_method") == true)
        // Every read: inside the root or the interpreter, or a marker probe on the way up.
        let touched = h.fs.touched
        let stray = touched.filter { !ImportPath.isInside($0, root) && !ImportPath.isInside($0, interp)
            && !isMarkerProbe($0, from: root + "/pkg") }
        #expect(stray.isEmpty, "\(stray)")
        #expect(h.fs.touchedOnMainThread.isEmpty, "\(h.fs.touchedOnMainThread)")
    }

    @Test func scriptResolvesAroundTheDocument() throws {
        let (base, cleanup) = implicitProject(Self.script)
        defer { cleanup() }
        let root = base + "/web"
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true)
        let main = root + "/src/main.ts"
        #expect(h.names("import { hi } from \"./helper\";\nhi().|", language: "typescript", at: main)?
            .contains("toUpperCase") == true)
        #expect(h.names("import { X } from \"../lib/x\";\nnew X().|", language: "typescript", at: main)?
            .contains("xMethod") == true)
        #expect(h.names("import { mini } from \"minipkg\";\nmini().|", language: "typescript", at: main)?
            .contains("toUpperCase") == true)
        // Never above the root.
        #expect(h.names("import { Y } from \"../../outside/y\";\nnew Y().|", language: "typescript", at: main) == nil)
        let stray = h.fs.touched.filter { !ImportPath.isInside($0, root) && !isMarkerProbe($0, from: root + "/src") }
        #expect(stray.isEmpty, "\(stray)")
        #expect(h.fs.touchedOnMainThread.isEmpty)
    }

    @Test func standardLibraryOnlyReadsNothingNearTheDocument() throws {
        let (base, cleanup) = implicitProject(Self.python.merging(Self.script) { a, _ in a })
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil, implicitRoots: true)
        let py = base + "/proj/main.py"
        let ts = base + "/web/src/main.ts"
        #expect(h.names("import os, json\nos.|", at: py)?.contains("getcwd") == true)
        #expect(h.names("import os, json\njson.|", at: py)?.contains("dumps") == true)
        #expect(h.names("import os.path\nos.path.|", at: py)?.contains("join") == true)
        _ = h.names("import fs from \"node:fs\";\nfs.|", language: "javascript", at: ts)
        _ = h.names("import path from \"path\";\npath.|", language: "typescript", at: ts)
        _ = h.names("const fs = require(\"fs\");\nfs.|", language: "javascript", at: ts)
        h.service.waitForImports(rounds: 2)
        let near = h.fs.touched.filter { !ImportPath.isInside($0, interp) }
        #expect(near.isEmpty, "\(near)")
        #expect(h.service.implicitRootLookup(forDirectory: base + "/proj") == nil)
    }

    @Test func moduleOffReadsNothingAndReleases() throws {
        let (base, cleanup) = implicitProject(Self.python.merging(Self.script) { a, _ in a })
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil, implicitRoots: true)
        let py = base + "/proj/main.py"
        let ts = base + "/web/src/main.ts"
        #expect(h.names("import helper\nhelper.|", at: py)?.contains("greet") == true)
        #expect(!h.service.isReleased && h.service.retainedBytes > 0)
        // Off: released (implicit contexts and their summaries included) …
        h.modules.setEnabled(false, for: .crossFileIndex)
        #expect(h.service.isReleased && h.service.retainedBytes == 0)
        // … and afterwards nothing near a document is read.
        let before = h.fs.touched.count
        #expect(h.names("import helper\nhelper.|", at: py) == nil)
        #expect(h.names("from . import mod\nmod.|", at: base + "/proj/pkg/inner.py") == nil)
        #expect(h.names("import venvpkg\nvenvpkg.|", at: py) == nil)
        #expect(h.names("import { hi } from \"./helper\";\nhi().|", language: "typescript", at: ts) == nil)
        #expect(h.names("import { mini } from \"minipkg\";\nmini().|", language: "typescript", at: ts) == nil)
        #expect(h.names("import interponly\ninterponly.|", at: py)?.contains("FromInterpreter") == true)
        let after = Array(h.fs.touched.dropFirst(before))
        #expect(after.allSatisfy { ImportPath.isInside($0, interp) }, "\(after)")
    }

    @Test func defaultConfigurationHasNoImplicitRoots() throws {
        let (base, cleanup) = implicitProject(Self.python)
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil)
        #expect(h.names("import helper\nhelper.|", at: base + "/proj/main.py") == nil)
        #expect(!h.fs.touched.contains { ImportPath.isInside($0, base) })
    }

    @Test func untitledDocumentReadsNothing() {
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true)
        #expect(h.names("import helper\nhelper.|", at: nil) == nil)
        #expect(h.names("import { hi } from \"./helper\";\nhi().|", language: "typescript", at: nil) == nil)
        #expect(h.fs.touched.isEmpty)
    }

    @Test func deniedAccessIsNotFoundAndNotRetriedBeforeARefresh() throws {
        let h = ImportHarness(projectRoot: nil, interpreter: nil, revalidation: 0, implicitRoots: true,
                              base: FakeImportFileSystem(fails: true))
        let py = "/denied/proj/main.py"
        let ts = "/denied/proj/main.ts"
        func round() {
            #expect(h.names("import helper\nhelper.|", at: py) == nil)
            #expect(h.names("from . import x\nx.|", at: py) == nil)
            #expect(h.names("import { hi } from \"./helper\";\nhi().|", language: "typescript", at: ts) == nil)
            h.service.waitForImports(rounds: 2)
        }
        round()
        let first = h.fs.counts
        #expect(!first.isEmpty)
        // Root markers probed once; asked again: nothing new.
        #expect(first["/denied/proj/.git"] == 1 && first["/denied/.git"] == 1)
        for _ in 0..<3 { round() }
        #expect(h.fs.counts == first)
        // After the refresh hook: asked again, once.
        h.service.refreshImplicitRoots()
        round()
        let second = h.fs.counts
        #expect(second["/denied/proj/.git"] == 2 && second["/denied/.git"] == 2)
        #expect(second.keys.contains { second[$0]! > (first[$0] ?? 0) })
        round()
        #expect(h.fs.counts == second)
    }

    @Test func blockedQueueNeverBlocksTheMainThread() async throws {
        let (base, cleanup) = implicitProject(Self.python)
        defer { cleanup() }
        let blocking = BlockingImportFileSystem()
        defer { blocking.release() }
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true, base: blocking)
        let main = base + "/proj/main.py"
        var updates = 0
        let token = h.center.addObserver(forName: ImportService.didUpdateNotification, object: h.service, queue: nil) { _ in
            updates += 1
        }
        defer { h.center.removeObserver(token) }
        // The first lookup needing the root blocks the queue (a privacy prompt).
        let doc = h.document("import helper\nhelper.|", path: main)
        #expect(doc.request() == nil)
        #expect(doc.inference.lastRequestPendingImports)
        let deadline = Date().addingTimeInterval(5)
        while blocking.blockedCalls == 0, Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        #expect(blocking.blockedCalls > 0)
        // Meanwhile the main thread answers at once with what it knows.
        let start = ProcessInfo.processInfo.systemUptime
        let os = h.document("import os\nos.|", path: main).request()?.map(\.name)
        #expect(h.document("import helper\nhelper.|", path: main).request() == nil)
        let match = try #require(ImportSiteDetector.python(text: "import o" as NSString, caret: 8))
        let answer = h.service.importCompletions(match, documentPath: main, pythonTables: h.pythonTables,
                                                 scriptTables: h.scriptTables)
        let fromOs = try #require(ImportSiteDetector.python(text: "from os import " as NSString, caret: 15))
        let osNames = h.service.importCompletions(fromOs, documentPath: main, pythonTables: h.pythonTables,
                                                  scriptTables: h.scriptTables)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(elapsed < 0.5, "\(elapsed)")
        #expect(os?.contains("getcwd") == true)
        #expect(answer.pending && answer.batch.items.contains { $0.name == "os" })
        #expect(osNames.batch.items.contains { $0.name == "path" })
        // The user answers: the queued lookups finish and are announced.
        blocking.release()
        for _ in 0..<12 where h.names("import helper\nhelper.|", at: main)?.contains("greet") != true {
            await h.settle()
        }
        #expect(updates > 0)
        #expect(await h.namesAsync("import helper\nhelper.|", at: main)?.contains("greet") == true)
    }

    @Test func changedFilesByModificationTimeAndNewFilesAfterARefresh() async throws {
        let (base, cleanup) = implicitProject(Self.python)
        defer { cleanup() }
        let root = base + "/proj"
        let main = root + "/main.py"
        let h = ImportHarness(projectRoot: nil, interpreter: nil, revalidation: 0, implicitRoots: true)
        #expect(h.names("import helper\nhelper.|", at: main)?.contains("two") == false)
        write(root + "/helper.py", "def greet() -> str:\n    return ''\n\ndef two() -> int:\n    return 2\n")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: root + "/helper.py")
        _ = h.document("import helper\nhelper.|", path: main).request()
        h.service.waitForImports()
        #expect(h.service.statistics.invalidations >= 1)
        #expect(h.names("import helper\nhelper.|", at: main)?.contains("two") == true)

        // A module created later (no watcher, a long revalidation interval):
        // still missing until the refresh hook.
        let slow = ImportHarness(projectRoot: nil, interpreter: nil, revalidation: 3600, implicitRoots: true)
        #expect(slow.names("import later\nlater.|", at: main) == nil)
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        write(root + "/later.py", "def arrived() -> int:\n    return 1\n")
        #expect(slow.names("import later\nlater.|", at: main) == nil)
        slow.service.refreshImplicitRoots()
        #expect(slow.names("import later\nlater.|", at: main)?.contains("arrived") == true)
    }

    @Test func projectFolderDocumentsKeepTheirRoot() throws {
        // Inside a real project folder the implicit rule changes nothing.
        let h = ImportHarness(projectRoot: ImportFixtures.python, implicitRoots: true)
        let main = ImportFixtures.python + "/main.py"
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
        #expect(h.service.implicitRootLookup(forDirectory: ImportFixtures.python) == nil)
        h.service.refreshImplicitRoots()
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
    }
}

// MARK: - G5 round 2: the document's directory first

@MainActor
@Suite("G5 implicit roots: document directory", .serialized)
struct DocumentDirectoryImportTests {
    static let files: [String: String] = [
        "root/pyproject.toml": "\n",
        "root/c.py": "\n",
        "root/helper.py": "def at_root() -> int:\n    return 1\n",
        "root/rootmod.py": "class R:\n    def r_method(self) -> int:\n        return 1\n",
        "root/scripts/a.py": "\n",
        "root/scripts/helper.py": "from util import Tool\nfrom rootmod import R\n\ndef in_scripts() -> int:\n    return 1\n\n"
            + "def make() -> Tool:\n    return Tool()\n\ndef make_r() -> R:\n    return R()\n",
        "root/scripts/util.py": "class Tool:\n    def tool_method(self) -> int:\n        return 1\n",
        "root/scripts/json.py": "project_json_only = 1\n",
        "root/scripts/pkg/__init__.py": "\n",
        "root/scripts/pkg/mod.py": "class M:\n    def m_method(self) -> int:\n        return 1\n",
        "root/tools/b.py": "\n",
        "root/tools/helper.py": "def in_tools() -> int:\n    return 1\n",
    ]

    /// Harnesses over the same tree: as a project folder and as an implicit root.
    func harnesses(_ root: String) -> [ImportHarness] {
        [ImportHarness(projectRoot: root, interpreter: nil),
         ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true)]
    }

    func own(_ names: [String]?) -> Set<String> { Set((names ?? []).filter { !$0.hasPrefix("__") }) }

    @Test func eachDirectoryGetsItsOwnAnswer() throws {
        let (base, cleanup) = temporaryProject(Self.files)
        defer { cleanup() }
        let root = base + "/root"
        for h in harnesses(root) {
            let source = "import helper\nhelper.|"
            #expect(own(h.names(source, at: root + "/scripts/a.py")).isSuperset(of: ["in_scripts", "make"]))
            #expect(!own(h.names(source, at: root + "/scripts/a.py")).contains("at_root"))
            #expect(own(h.names(source, at: root + "/tools/b.py")) == ["in_tools"])
            #expect(own(h.names(source, at: root + "/c.py")) == ["at_root"])
            // Again, in another order: answers do not leak between directories.
            #expect(own(h.names(source, at: root + "/tools/b.py")) == ["in_tools"])
            #expect(own(h.names(source, at: root + "/c.py")) == ["at_root"])
            // A module only at the root is still found from a subdirectory.
            #expect(h.names("import rootmod\nrootmod.R().|", at: root + "/tools/b.py")?.contains("r_method") == true)
            // Relative imports stay anchored at the root.
            #expect(own(h.names("from .. import helper\nhelper.|", at: root + "/scripts/a.py")) == ["at_root"])
            let stray = h.fs.touched.filter { !ImportPath.isInside($0, root) && !isMarkerProbe($0, from: root + "/scripts") }
            #expect(stray.isEmpty, "\(stray)")
        }
    }

    @Test func subPackagesAndTheSiblingsOwnImports() throws {
        let (base, cleanup) = temporaryProject(Self.files)
        defer { cleanup() }
        let root = base + "/root"
        let a = root + "/scripts/a.py"
        for h in harnesses(root) {
            #expect(h.names("import pkg.mod\npkg.mod.M().|", at: a)?.contains("m_method") == true)
            #expect(h.names("from pkg.mod import M\nM().|", at: a)?.contains("m_method") == true)
            #expect(h.names("from pkg import mod\nmod.M().|", at: a)?.contains("m_method") == true)
            // The sibling's own absolute imports: its directory (`util`) and the root (`rootmod`).
            #expect(h.names("from helper import make\nmake().|", at: a)?.contains("tool_method") == true)
            #expect(h.names("from helper import make_r\nmake_r().|", at: a)?.contains("r_method") == true)
            // Not from the root's documents.
            #expect(h.names("import pkg.mod\npkg.mod.|", at: root + "/c.py") == nil)
        }
    }

    @Test func standardLibraryIsNeverShadowedAndReadsNothing() throws {
        let (base, cleanup) = temporaryProject(Self.files)
        defer { cleanup() }
        let root = base + "/root"
        for h in harnesses(root) {
            let json = try #require(h.names("import json\njson.|", at: root + "/scripts/a.py"))
            #expect(json.contains("dumps") && !json.contains("project_json_only"))
            #expect(h.names("import os, json\nos.|", at: root + "/scripts/a.py")?.contains("getcwd") == true)
            h.service.waitForImports()
            #expect(h.fs.touched.isEmpty, "\(h.fs.touched)")
        }
    }

    @Test func projectFolderSiblingFilesFollowFileEvents() async throws {
        let (base, cleanup) = temporaryProject(Self.files)
        defer { cleanup() }
        let root = base + "/root"
        let fixture = IndexFixture()
        let index = WorkspaceIndex(root: fixture.root, store: fixture.store, modules: fixture.modules, center: fixture.center)
        index.start()
        #expect(index.addFolder(URL(fileURLWithPath: root)))
        defer { index.removeFolder(root) }
        let deadline = Date().addingTimeInterval(10)
        while !index.isRunning(root).stream, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(index.isRunning(root).stream)
        // A long revalidation interval: only file events can tell.
        let h = ImportHarness(projectRoot: root, interpreter: nil, workspace: index, revalidation: 3600)
        let doc = root + "/tools/b.py"
        let source = "import late\nlate.|"
        #expect(await h.namesAsync(source, at: doc) == nil)
        write(root + "/tools/late.py", "def first() -> int:\n    return 1\n")
        func waitFor(_ name: String) async -> Bool {
            let start = Date()
            while Date().timeIntervalSince(start) < 5 {
                h.service.applyInbox()
                if await h.namesAsync(source, at: doc)?.contains(name) == true { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return false
        }
        #expect(await waitFor("first"))
        write(root + "/tools/late.py", "def first() -> int:\n    return 1\n\ndef second() -> int:\n    return 2\n")
        #expect(await waitFor("second"))
        // A sibling created next to a document shadows the root's module.
        write(root + "/tools/rootmod.py", "class R:\n    def from_tools(self) -> int:\n        return 1\n")
        let start = Date()
        var shadowed = false
        while !shadowed, Date().timeIntervalSince(start) < 5 {
            h.service.applyInbox()
            shadowed = await h.namesAsync("import rootmod\nrootmod.R().|", at: doc)?.contains("from_tools") == true
            if !shadowed { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        #expect(shadowed)
    }
}

// MARK: - G5 round 2: bounded implicit contexts

@MainActor
@Suite("G5 implicit roots: eviction", .serialized)
struct ImplicitRootEvictionTests {
    func tree(_ count: Int) -> [String: String] {
        var files: [String: String] = [:]
        for i in 0..<count {
            files["r\(i)/.git/HEAD"] = "\n"
            files["r\(i)/main.py"] = "\n"
            files["r\(i)/helper.py"] = "def greet_\(i)() -> int:\n    return \(i)\n"
        }
        return files
    }

    @Test func atMostEightRootsOldestEvicted() throws {
        let (base, cleanup) = temporaryProject(tree(10))
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true)
        var keys: [Int: [String]] = [:]
        for i in 0..<10 {
            let before = Set(h.service.cacheForTesting.allKeys)
            #expect(h.names("import helper\nhelper.|", at: base + "/r\(i)/main.py")?.contains("greet_\(i)") == true)
            keys[i] = h.service.cacheForTesting.allKeys.filter { !before.contains($0) }
        }
        #expect(h.service.implicitRootsInUse.count == 8)
        #expect(h.service.implicitContextCount == 8)
        for i in 0..<2 {
            #expect(!h.service.implicitRootsInUse.contains(base + "/r\(i)"))
            #expect(!h.service.hasContext(root: base + "/r\(i)"))
            #expect(!keys[i]!.isEmpty)
            #expect(keys[i]!.allSatisfy { !h.service.cacheForTesting.contains($0) && h.service.state($0) == nil })
        }
        #expect(keys[9]!.allSatisfy { h.service.cacheForTesting.contains($0) })
        // An evicted root used again: recreated (evicting the next oldest).
        #expect(h.names("import helper\nhelper.|", at: base + "/r0/main.py")?.contains("greet_0") == true)
        #expect(h.service.implicitRootsInUse.contains(base + "/r0"))
        #expect(!h.service.implicitRootsInUse.contains(base + "/r2"))
        #expect(h.service.implicitRootsInUse.count == 8)
    }

    @Test func inFlightResultsOfAnEvictedRootAreIgnored() async throws {
        let (base, cleanup) = temporaryProject(tree(2))
        defer { cleanup() }
        let h = ImportHarness(projectRoot: nil, interpreter: nil, implicitRoots: true)
        let doc = base + "/r0/main.py"
        let document = h.document("import helper\nhelper.|", path: doc)
        #expect(document.request() == nil)
        await h.settle()                                     // the root is known
        #expect(h.document("import helper\nhelper.|", path: doc).request() == nil)   // the load is queued
        h.service.flush()
        let loaded = h.service.statistics.loadedModules
        h.service.evict(implicitRoot: base + "/r0")
        let queue = h.service.queue
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
        h.service.applyInbox()
        #expect(h.service.statistics.loadedModules == loaded)
        #expect(h.service.cacheForTesting.allKeys.isEmpty)
        #expect(!h.service.hasContext(root: base + "/r0"))
        // A scope created before the eviction: no crash, nothing resurrected.
        #expect(document.request() == nil)
        h.service.waitForImports()
        #expect(!h.service.hasContext(root: base + "/r0") || h.service.implicitRootsInUse.contains(base + "/r0"))
        // A new request recreates the context and resolves.
        #expect(await h.namesAsync("import helper\nhelper.|", at: doc)?.contains("greet_0") == true)
    }

    @Test func projectFolderContextsAreNeverEvicted() throws {
        let (base, cleanup) = temporaryProject(tree(3))
        defer { cleanup() }
        let h = ImportHarness(projectRoot: ImportFixtures.python, implicitRoots: true, implicitRootLimit: 1)
        let main = ImportFixtures.python + "/main.py"
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
        let loaded = h.service.statistics.loadedModules
        for i in 0..<3 {
            #expect(h.names("import helper\nhelper.|", at: base + "/r\(i)/main.py")?.contains("greet_\(i)") == true)
        }
        #expect(h.service.implicitRootsInUse == [base + "/r2"])
        #expect(h.service.hasContext(root: ImportFixtures.python))
        let after = h.service.statistics.loadedModules
        #expect(h.names("import shadowed\nshadowed.|", at: main)?.contains("FromProject") == true)
        #expect(h.service.statistics.loadedModules == after)     // still cached, not reloaded
        #expect(after > loaded)
    }
}
