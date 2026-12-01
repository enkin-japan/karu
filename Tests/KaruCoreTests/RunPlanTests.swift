import Foundation
import Testing
@testable import KaruCore

// Plan building (argv, file names, cwd, env) and the temp workspace lifecycle.

private func scratchRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("KaruRunPlanTests-\(UUID().uuidString)", isDirectory: true)
}

private let runID = UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!

private func tool(_ exe: String, _ lead: [String] = [], path: String = "/opt/homebrew/bin:/usr/bin:/bin",
                  env: [String: String] = [:], origin: ToolOrigin = .loginPath) -> ResolvedTool {
    ResolvedTool(executable: exe, leadingArguments: lead, origin: origin, searchPath: path, environment: env)
}

@Suite("Run plan builder")
struct RunPlanBuilderTests {
    let root = URL(fileURLWithPath: "/tmp/KaruRunRoot", isDirectory: true)
    var builder: RunPlanBuilder { RunPlanBuilder(workspaceRoot: root, baseEnvironment: ["HOME": "/Users/u"]) }
    var dir: String { root.appendingPathComponent(runID.uuidString).path }

    private func plan(_ language: RunnableLanguage, _ text: String = "x", tool t: ResolvedTool,
                      flags: [String] = [], document: URL? = nil) -> RunPlan {
        builder.makePlan(language: language, text: text, documentURL: document, tool: t,
                         preference: RunToolPreference(extraFlags: flags), runID: runID)
    }

    @Test func workspaceIsPerRunUUIDUnderRoot() {
        let p = plan(.python, tool: tool("/usr/bin/python3"))
        #expect(p.directory.path == dir)
        #expect(RunWorkspace.defaultRoot.path.hasSuffix("/Karu-Run"))
        #expect(RunWorkspace.defaultRoot.deletingLastPathComponent().standardizedFileURL
                == FileManager.default.temporaryDirectory.standardizedFileURL)
    }

    @Test func interpretedLanguages() {
        let py = plan(.python, tool: tool("/opt/homebrew/bin/python3"))
        #expect(py.run.argv == ["/opt/homebrew/bin/python3", "-u", "\(dir)/main.py"])
        #expect(py.compile == nil)
        #expect(plan(.javascript, tool: tool("/n/node")).run.argv == ["/n/node", "\(dir)/main.js"])
        #expect(plan(.typescript, tool: tool("/n/node")).run.argv == ["/n/node", "\(dir)/main.ts"])
        let go = plan(.go, tool: tool("/g/go"))
        #expect(go.compile?.argv == ["/g/go", "build", "-o", "\(dir)/a.out", "\(dir)/main.go"])
        #expect(go.compile?.workingDirectory.path == dir)
        #expect(go.run.argv == ["\(dir)/a.out"])
        #expect(plan(.csharp, tool: tool("/d/dotnet")).run.argv == ["/d/dotnet", "run", "\(dir)/main.cs"])
    }

    @Test func bashUsesResolvedShellAndShebangFlags() {
        #expect(plan(.bash, tool: tool("/bin/bash", origin: .fixed)).run.argv == ["/bin/bash", "\(dir)/main.sh"])
        #expect(plan(.bash, "#!/bin/zsh -e\n", tool: tool("/bin/zsh", ["-e"], origin: .fixed)).run.argv
                == ["/bin/zsh", "-e", "\(dir)/main.sh"])
    }

    @Test func javaFileNameFollowsPublicClass() {
        let java = plan(.java, "import java.util.*;\npublic final class Hello {\n}", tool: tool("/j/java"))
        #expect(java.sourceFileName == "Hello.java")
        #expect(java.run.argv == ["/j/java", "\(dir)/Hello.java"])
        #expect(RunPlanBuilder.javaPublicClass(in: "public abstract final class A_1 {}") == "A_1")
        #expect(RunPlanBuilder.javaPublicClass(in: "class Helper {}\npublic class Main2 {}") == "Main2")
        #expect(plan(.java, "class Foo { }", tool: tool("/j/java")).sourceFileName == "Main.java")
        #expect(RunPlanBuilder.javaPublicClass(in: "public interface X {}") == nil)
    }

    @Test func cCompilesWithClangThenRunsBinary() {
        let c = plan(.c, tool: tool("/usr/bin/clang"), flags: ["-Wall", "-lm"])
        #expect(c.compile?.argv == ["/usr/bin/clang", "-O0", "-Wall", "-lm", "\(dir)/main.c", "-o", "\(dir)/a.out"])
        #expect(c.compile?.workingDirectory.path == dir)
        #expect(c.run.argv == ["\(dir)/a.out"])
    }

    @Test func cWithZig() {
        let c = plan(.c, tool: tool("/K/zig", ["cc", "-target", "aarch64-macos"], origin: .managed))
        #expect(c.compile?.argv == ["/K/zig", "cc", "-target", "aarch64-macos", "-O0",
                                    "\(dir)/main.c", "-o", "\(dir)/a.out"])
    }

    @Test func cppDefaultsToCpp20UnlessOverridden() {
        let cpp = plan(.cpp, tool: tool("/usr/bin/clang++"))
        #expect(cpp.sourceFileName == "main.cpp")
        #expect(cpp.compile?.argv == ["/usr/bin/clang++", "-O0", "-std=c++20", "\(dir)/main.cpp", "-o", "\(dir)/a.out"])
        let cpp17 = plan(.cpp, tool: tool("/usr/bin/clang++"), flags: ["-std=c++17"])
        #expect(cpp17.compile?.argv == ["/usr/bin/clang++", "-O0", "-std=c++17", "\(dir)/main.cpp", "-o", "\(dir)/a.out"])
    }

    @Test func swiftAndRustCompile() {
        let swift = plan(.swift, tool: tool("/usr/bin/swiftc"))
        #expect(swift.compile?.argv == ["/usr/bin/swiftc", "\(dir)/main.swift", "-o", "\(dir)/a.out"])
        #expect(swift.run.argv == ["\(dir)/a.out"])
        let rust = plan(.rust, tool: tool("/c/rustc"))
        #expect(rust.compile?.argv == ["/c/rustc", "--edition", "2021", "\(dir)/main.rs", "-o", "\(dir)/a.out"])
    }

    @Test func extraFlagsOnlyApplyToCFamily() {
        let py = plan(.python, tool: tool("/p/python3"), flags: ["-Wall"])
        #expect(!py.run.arguments.contains("-Wall"))
    }

    @Test func lineEndingsAreNormalizedToLF() {
        let p = plan(.python, "a\r\nb\rc\n", tool: tool("/p/python3"))
        #expect(p.sourceText == "a\nb\nc\n")
        #expect(RunPlanBuilder.normalizeLineEndings("x\r\n\r\ny") == "x\n\ny")
        #expect(RunPlanBuilder.normalizeLineEndings("plain\n") == "plain\n")
    }

    @Test func workingDirectoryIsDocumentParentWhenSaved() throws {
        let docDir = scratchRoot()
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: docDir) }
        let doc = docDir.appendingPathComponent("script.py")

        let saved = plan(.python, tool: tool("/p/python3"), document: doc)
        #expect(saved.run.workingDirectory.standardizedFileURL == docDir.standardizedFileURL)
        // Without `documentMatchesDisk` the temp snapshot runs, not the document.
        #expect(saved.run.arguments.last == "\(dir)/main.py")

        let unsaved = plan(.python, tool: tool("/p/python3"))
        #expect(unsaved.run.workingDirectory.path == dir)

        let gone = plan(.python, tool: tool("/p/python3"),
                        document: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/x.py"))
        #expect(gone.run.workingDirectory.path == dir)

        let compiled = plan(.c, tool: tool("/usr/bin/clang"), document: doc)
        #expect(compiled.compile?.workingDirectory.path == dir)
        #expect(compiled.run.workingDirectory.standardizedFileURL == docDir.standardizedFileURL)
    }

    @Test func environmentContents() {
        let base = ["HOME": "/Users/u", "PATH": "/usr/bin:/bin", "KARU_DIAGNOSTIC_DIRECTORY": "/x",
                    "KARU_SNAPSHOT": "/y", "TERM": "xterm-256color", "LANG": "ja_JP.UTF-8", "KARUISH": "keep"]
        let b = RunPlanBuilder(workspaceRoot: root, baseEnvironment: base)
        let managed = tool("/K/go/bin/go", path: "/K/go/bin:/opt/homebrew/bin",
                           env: ["GOCACHE": "/K/cache/go", "GOPATH": "/K/gopath", "NO_COLOR": "managed"],
                           origin: .managed)
        let env = b.makePlan(language: .go, text: "", documentURL: nil, tool: managed,
                             preference: .init(), runID: runID).environment

        #expect(env["KARU_DIAGNOSTIC_DIRECTORY"] == nil)
        #expect(env["KARU_SNAPSHOT"] == nil)
        #expect(env["KARUISH"] == "keep")
        #expect(env["HOME"] == "/Users/u")
        #expect(env["PATH"] == "/K/go/bin:/opt/homebrew/bin")
        #expect(env["PYTHONUNBUFFERED"] == "1")
        #expect(env["PYTHONIOENCODING"] == "utf-8")
        #expect(env["TERM"] == "dumb")
        #expect(env["DOTNET_CLI_TELEMETRY_OPTOUT"] == "1")
        #expect(env["DOTNET_NOLOGO"] == "1")
        #expect(env["GOCACHE"] == "/K/cache/go")
        #expect(env["GOPATH"] == "/K/gopath")
        #expect(env["NO_COLOR"] == "managed") // managed overrides win
        #expect(env["LANG"] == "ja_JP.UTF-8") // existing locale kept
    }

    @Test func environmentAddsUTF8LocaleOnlyWhenMissing() {
        let env = RunPlanBuilder.environment(base: ["HOME": "/h"], tool: tool("/x"))
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["NO_COLOR"] == "1")
        let withCtype = RunPlanBuilder.environment(base: ["LC_CTYPE": "UTF-8"], tool: tool("/x"))
        #expect(withCtype["LANG"] == nil)
    }

    @Test func environmentDropsKaruAndAppOnlyVariables() {
        let env = RunPlanBuilder.environment(
            base: ["HOME": "/h", "KARU_DIAGNOSTIC_DIRECTORY": "/d", "MallocSpaceEfficient": "1",
                   "MallocNanoZone": "0"],
            tool: tool("/x"))
        #expect(env["HOME"] == "/h")
        #expect(env["KARU_DIAGNOSTIC_DIRECTORY"] == nil)
        #expect(env["MallocSpaceEfficient"] == nil) // Karu's LSEnvironment only
        #expect(env["MallocNanoZone"] == "0") // other variables pass through
    }
}

@Suite("Run workspace", .serialized)
struct RunWorkspaceTests {
    @Test func prepareWritesUTF8LFSourceAndCleanupRemoves() throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let builder = RunPlanBuilder(workspaceRoot: root, baseEnvironment: [:])
        let plan = builder.makePlan(language: .python, text: "print('中文')\r\nprint(1)\r\n", documentURL: nil,
                                    tool: tool("/p/python3"), preference: .init())
        try RunWorkspace.prepare(plan)
        let data = try Data(contentsOf: plan.sourceURL)
        #expect(data == Data("print('中文')\nprint(1)\n".utf8))
        #expect(plan.directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)

        RunWorkspace.cleanup(plan)
        #expect(!FileManager.default.fileExists(atPath: plan.directory.path))
    }

    @Test func purgeStaleRemovesOnlyOldDirectories() throws {
        let root = scratchRoot()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent(UUID().uuidString)
        let fresh = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: old.appendingPathComponent("a.out"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3 * 86_400)], ofItemAtPath: old.path)

        #expect(RunWorkspace.purgeStale(olderThan: 86_400, root: root) == 1)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: fresh.path))
        // Missing root is harmless.
        #expect(RunWorkspace.purgeStale(olderThan: 0, root: root.appendingPathComponent("nope")) == 0)
    }

    @Test func preparerResolvesBuildsAndWrites() throws {
        let root = scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = ToolchainLocator(
            loginPath: LoginShellPath(shell: "/bin/zsh") { _, _, _ in nil },
            probes: ToolchainProbes(isExecutable: { _ in false },
                                    developerToolsInstalled: { false }, javaRuntimeInstalled: { false }))
        let preparer = RunPreparer(locator: locator, builder: RunPlanBuilder(workspaceRoot: root, baseEnvironment: [:]))

        let plan = try preparer.prepare(language: .bash, text: "echo hi\r\n", documentURL: nil, preference: .init()).get()
        #expect(plan.run.argv == ["/bin/bash", plan.sourceURL.path])
        #expect(try String(contentsOf: plan.sourceURL, encoding: .utf8) == "echo hi\n")
        #expect(plan.environment["PATH"] == LoginShellPath.defaultPath)

        #expect(preparer.prepare(language: .go, text: "", documentURL: nil, preference: .init())
                == .failure(.toolNotFound("go")))
    }
}

// MARK: - G4: saved documents run in place

/// A temp folder holding one file per runnable language, all as saved
/// documents whose disk bytes match the buffer.
private struct DocumentFolder {
    let directory: URL

    init() throws {
        directory = scratchRoot()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func file(_ name: String, _ text: String = "x") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Run plan in place")
struct RunPlanInPlaceTests {
    let root = URL(fileURLWithPath: "/tmp/KaruRunRoot", isDirectory: true)
    var builder: RunPlanBuilder { RunPlanBuilder(workspaceRoot: root, baseEnvironment: ["HOME": "/Users/u"]) }
    var dir: String { root.appendingPathComponent(runID.uuidString).path }

    private func plan(_ language: RunnableLanguage, _ text: String = "x", tool t: ResolvedTool,
                      document: URL?, matchesDisk: Bool = true, flags: [String] = []) -> RunPlan {
        builder.makePlan(language: language, text: text, documentURL: document, documentMatchesDisk: matchesDisk,
                         tool: t, preference: RunToolPreference(extraFlags: flags), runID: runID)
    }

    /// Run cwd is the document's folder, nothing is written for it, and the
    /// workspace stays the per-run temp dir.
    private func expectInPlace(_ p: RunPlan, _ doc: URL, folder: DocumentFolder) {
        #expect(p.isInPlace)
        #expect(!p.writesSource)
        #expect(p.inPlaceSource == doc)
        #expect(p.sourceURL == doc)
        #expect(p.sourceFileName == doc.lastPathComponent)
        #expect(p.sourceText.isEmpty)
        #expect(p.directory.path == dir)
        #expect(p.run.workingDirectory.standardizedFileURL == folder.directory.standardizedFileURL)
    }

    @Test func interpretedLanguagesRunTheRealFile() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        let cases: [(RunnableLanguage, String, String, [String])] = [
            (.python, "a.py", "/p/python3", ["-u"]),
            (.javascript, "a.js", "/n/node", []),
            (.typescript, "a.ts", "/n/node", []),
            (.bash, "a.sh", "/bin/bash", []),
            (.java, "Prog.java", "/j/java", []),
        ]
        for (language, name, exe, flags) in cases {
            let doc = try folder.file(name)
            let p = plan(language, tool: tool(exe), document: doc)
            expectInPlace(p, doc, folder: folder)
            #expect(p.compile == nil)
            #expect(p.run.argv == [exe] + flags + [doc.path], "\(language)")
        }
        // Leading tool arguments (shebang flags) stay in front of the file.
        let sh = try folder.file("b.sh", "#!/bin/zsh -e\n")
        #expect(plan(.bash, "#!/bin/zsh -e\n", tool: tool("/bin/zsh", ["-e"]), document: sh).run.argv
                == ["/bin/zsh", "-e", sh.path])
        // A Java file runs under its own name, whatever its public class is.
        let java = try folder.file("Other.java", "public class Hello {}\n")
        let jp = plan(.java, "public class Hello {}\n", tool: tool("/j/java"), document: java)
        #expect(jp.sourceFileName == "Other.java")
        #expect(jp.run.argv == ["/j/java", java.path])
    }

    @Test func compiledLanguagesCompileTheRealFileIntoTheTempDir() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        let c = try folder.file("a.c")
        let cp = plan(.c, tool: tool("/usr/bin/clang"), document: c, flags: ["-Wall"])
        expectInPlace(cp, c, folder: folder)
        #expect(cp.compile?.argv == ["/usr/bin/clang", "-O0", "-Wall", c.path, "-o", "\(dir)/a.out"])
        #expect(cp.compile?.workingDirectory.path == dir)
        #expect(cp.run.argv == ["\(dir)/a.out"])

        let cpp = try folder.file("a.cpp")
        let cppPlan = plan(.cpp, tool: tool("/usr/bin/clang++"), document: cpp)
        expectInPlace(cppPlan, cpp, folder: folder)
        #expect(cppPlan.compile?.argv == ["/usr/bin/clang++", "-O0", "-std=c++20", cpp.path, "-o", "\(dir)/a.out"])
        #expect(cppPlan.compile?.workingDirectory.path == dir)
        #expect(cppPlan.run.argv == ["\(dir)/a.out"])

        let swift = try folder.file("a.swift")
        let sp = plan(.swift, tool: tool("/usr/bin/swiftc"), document: swift)
        expectInPlace(sp, swift, folder: folder)
        #expect(sp.compile?.argv == ["/usr/bin/swiftc", swift.path, "-o", "\(dir)/a.out"])
        #expect(sp.compile?.workingDirectory.path == dir)
        #expect(sp.run.argv == ["\(dir)/a.out"])

        let rust = try folder.file("a.rs")
        let rp = plan(.rust, tool: tool("/c/rustc"), document: rust)
        expectInPlace(rp, rust, folder: folder)
        #expect(rp.compile?.argv == ["/c/rustc", "--edition", "2021", rust.path, "-o", "\(dir)/a.out"])
        #expect(rp.compile?.workingDirectory.path == dir)
        #expect(rp.run.argv == ["\(dir)/a.out"])
    }

    @Test func goAndCSharpKeepTheSnapshot() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        let go = plan(.go, tool: tool("/g/go"), document: try folder.file("a.go"))
        #expect(!go.isInPlace)
        #expect(go.compile?.argv == ["/g/go", "build", "-o", "\(dir)/a.out", "\(dir)/main.go"])
        #expect(go.compile?.workingDirectory.path == dir)
        #expect(go.run.workingDirectory.standardizedFileURL == folder.directory.standardizedFileURL)
        let cs = plan(.csharp, tool: tool("/d/dotnet"), document: try folder.file("a.cs"))
        #expect(!cs.isInPlace)
        #expect(cs.run.argv == ["/d/dotnet", "run", "\(dir)/main.cs"])
        #expect(cs.sourceText == "x")
    }

    @Test func untitledKeepsTheSnapshotForEveryLanguage() {
        for language in RunnableLanguage.allCases {
            let snapshot = builder.makePlan(language: language, text: "x", documentURL: nil, tool: tool("/t/tool"),
                                            preference: .init(), runID: runID)
            // Even if a caller claimed the (absent) file matches.
            let claimed = plan(language, tool: tool("/t/tool"), document: nil, matchesDisk: true)
            #expect(claimed == snapshot, "\(language)")
            #expect(!claimed.isInPlace && claimed.writesSource)
            #expect(claimed.sourceURL.deletingLastPathComponent().path == dir)
            #expect(claimed.run.workingDirectory.path == dir)
        }
    }

    @Test func snapshotWhenTheBufferMayDifferFromDisk() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        let doc = try folder.file("a.py")
        // Not known to match: snapshot, cwd still the document's folder.
        let dirty = plan(.python, tool: tool("/p/python3"), document: doc, matchesDisk: false)
        #expect(!dirty.isInPlace)
        #expect(dirty.run.argv == ["/p/python3", "-u", "\(dir)/main.py"])
        #expect(dirty.run.workingDirectory.standardizedFileURL == folder.directory.standardizedFileURL)
        // The file is gone.
        let gone = plan(.python, tool: tool("/p/python3"), document: folder.directory.appendingPathComponent("b.py"))
        #expect(!gone.isInPlace)
    }

    @Test func carriageReturnsFallBackToTheNormalisedSnapshot() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        for text in ["echo a\r\necho b\r\n", "echo a\recho b\r"] {
            let doc = try folder.file("a.sh", text)
            let p = plan(.bash, text, tool: tool("/bin/bash"), document: doc)
            #expect(!p.isInPlace)
            #expect(p.writesSource)
            #expect(p.sourceText == "echo a\necho b\n")
            #expect(p.run.argv == ["/bin/bash", "\(dir)/main.sh"])
            #expect(p.run.workingDirectory.standardizedFileURL == folder.directory.standardizedFileURL)
        }
    }

    @Test func pythonNeverWritesBytecode() throws {
        let folder = try DocumentFolder()
        defer { folder.remove() }
        #expect(plan(.python, tool: tool("/p/python3"), document: try folder.file("a.py"))
                    .environment["PYTHONDONTWRITEBYTECODE"] == "1")
        #expect(plan(.python, tool: tool("/p/python3"), document: nil).environment["PYTHONDONTWRITEBYTECODE"] == "1")
        #expect(RunPlanBuilder.environment(base: [:], tool: tool("/x"))["PYTHONDONTWRITEBYTECODE"] == "1")
    }

    @Test func aDocumentInsideTheWorkspaceRootIsNeverRunInPlace() throws {
        let scratch = scratchRoot()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let inner = scratch.appendingPathComponent("old-run", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let doc = inner.appendingPathComponent("a.py")
        try Data("x".utf8).write(to: doc)
        let b = RunPlanBuilder(workspaceRoot: scratch, baseEnvironment: [:])
        let p = b.makePlan(language: .python, text: "x", documentURL: doc, documentMatchesDisk: true,
                           tool: tool("/p/python3"), preference: .init())
        #expect(!p.isInPlace)
    }
}

@Suite("Run workspace in place", .serialized)
struct RunWorkspaceInPlaceTests {
    private func listing(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    @Test func prepareAndCleanupNeverTouchTheDocument() throws {
        let fm = FileManager.default
        let root = scratchRoot()
        let folder = try DocumentFolder()
        defer { folder.remove(); try? fm.removeItem(at: root) }
        let doc = try folder.file("a.py", "print('mine')\n")
        let sibling = try folder.file("helper.py", "X = 1\n")
        let past = Date(timeIntervalSinceNow: -3 * 86_400)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: doc.path)
        let before = try listing(folder.directory)
        let modified = try fm.attributesOfItem(atPath: doc.path)[.modificationDate] as? Date

        let builder = RunPlanBuilder(workspaceRoot: root, baseEnvironment: [:])
        let plan = builder.makePlan(language: .python, text: "print('mine')\n", documentURL: doc,
                                    documentMatchesDisk: true, tool: tool("/p/python3"), preference: .init())
        #expect(plan.isInPlace)
        try RunWorkspace.prepare(plan)
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: plan.directory.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(try listing(plan.directory).isEmpty) // nothing written for an in-place source
        #expect(try Data(contentsOf: doc) == Data("print('mine')\n".utf8))
        #expect(try fm.attributesOfItem(atPath: doc.path)[.modificationDate] as? Date == modified)

        // A compile output in the workspace goes with it.
        try Data("bin".utf8).write(to: plan.directory.appendingPathComponent("a.out"))
        RunWorkspace.cleanup(plan)
        #expect(!fm.fileExists(atPath: plan.directory.path))
        #expect(try listing(folder.directory) == before)
        #expect(try Data(contentsOf: doc) == Data("print('mine')\n".utf8))
        #expect(try Data(contentsOf: sibling) == Data("X = 1\n".utf8))
        #expect(try fm.attributesOfItem(atPath: doc.path)[.modificationDate] as? Date == modified)
    }

    @Test func cleanupRemovesASymlinkButNotItsTarget() throws {
        let fm = FileManager.default
        let root = scratchRoot()
        let folder = try DocumentFolder()
        defer { folder.remove(); try? fm.removeItem(at: root) }
        let doc = try folder.file("a.c", "int main(void){return 0;}\n")
        let nested = folder.directory.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: nested.appendingPathComponent("keep.txt"))
        let before = try listing(folder.directory)

        let builder = RunPlanBuilder(workspaceRoot: root, baseEnvironment: [:])
        let plan = builder.makePlan(language: .c, text: "int main(void){return 0;}\n", documentURL: doc,
                                    documentMatchesDisk: true, tool: tool("/usr/bin/clang"), preference: .init())
        try RunWorkspace.prepare(plan)
        try fm.createSymbolicLink(at: plan.directory.appendingPathComponent("link"), withDestinationURL: folder.directory)
        try fm.createSymbolicLink(at: plan.directory.appendingPathComponent("file-link"), withDestinationURL: doc)

        RunWorkspace.cleanup(plan)
        #expect(!fm.fileExists(atPath: plan.directory.path))
        #expect(try listing(folder.directory) == before)
        #expect(try listing(nested) == ["keep.txt"])
        #expect(try Data(contentsOf: doc) == Data("int main(void){return 0;}\n".utf8))
    }

    @Test func cleanupRefusesADirectoryHoldingTheDocument() throws {
        let fm = FileManager.default
        let folder = try DocumentFolder()
        defer { folder.remove() }
        let doc = try folder.file("a.py")
        // A malformed plan whose workspace is the document's own folder.
        let plan = RunPlan(language: .python, directory: folder.directory, sourceFileName: "a.py", sourceText: "",
                           compile: nil,
                           run: RunCommand(executable: "/p/python3", arguments: [doc.path],
                                           workingDirectory: folder.directory),
                           environment: [:], inPlaceSource: doc)
        RunWorkspace.cleanup(plan)
        #expect(fm.fileExists(atPath: doc.path))
    }

    @Test func purgeStaleStaysInsideTheRoot() throws {
        let fm = FileManager.default
        let root = scratchRoot()
        let folder = try DocumentFolder()
        defer { folder.remove(); try? fm.removeItem(at: root) }
        _ = try folder.file("a.py", "x\n")
        let before = try listing(folder.directory)
        let old = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: old.appendingPathComponent("link"), withDestinationURL: folder.directory)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3 * 86_400)], ofItemAtPath: old.path)
        #expect(RunWorkspace.purgeStale(olderThan: 86_400, root: root) == 1)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(try listing(folder.directory) == before)
    }
}
