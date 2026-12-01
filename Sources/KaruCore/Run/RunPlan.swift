import Foundation

/// One process invocation: argv as an array (never a shell string).
public struct RunCommand: Equatable, Sendable {
    /// Absolute path of the executable (also argv[0]).
    public var executable: String
    /// argv[1...].
    public var arguments: [String]
    public var workingDirectory: URL
    /// Merged over `RunPlan.environment` for this step only.
    public var environmentOverrides: [String: String]

    public init(executable: String, arguments: [String], workingDirectory: URL,
                environmentOverrides: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environmentOverrides = environmentOverrides
    }

    public var argv: [String] { [executable] + arguments }
}

/// What `RunPlanBuilder` needs to know about the document being run.
public struct RunDocument: Equatable, Sendable {
    /// The saved document's URL; `nil` when untitled.
    public var url: URL?
    /// The file at `url` holds exactly the text being run, as UTF-8 bytes
    /// (saved, no unsaved changes, not changed on disk since). Only then may
    /// the file itself run in place (G4).
    public var matchesDisk: Bool

    public init(url: URL?, matchesDisk: Bool = false) {
        self.url = url
        self.matchesDisk = matchesDisk
    }

    public static let untitled = RunDocument(url: nil)
}

/// Everything needed to run one document. Produced by `RunPlanBuilder`,
/// materialised by `RunWorkspace.prepare`, executed by `CodeRunner`.
///
/// Two shapes (G4):
/// - **Snapshot**: the buffer is written to `directory/sourceFileName` by
///   `RunWorkspace.prepare` and that copy runs.
/// - **In place**: the saved document runs from its real path
///   (`inPlaceSource`, outside `directory`). Nothing writes to it; `directory`
///   only receives compile outputs and is all that cleanup removes.
public struct RunPlan: Equatable, Sendable {
    public var language: RunnableLanguage
    /// Per-run temp directory (`…/Karu-Run/<UUID>/`), removed after the run.
    public var directory: URL
    /// Source file name: the snapshot's name inside `directory` (e.g.
    /// `main.py`, `Hello.java`), or the document's own name when in place.
    public var sourceFileName: String
    /// Snapshot text, UTF-8, line endings normalised to LF. Empty for an
    /// in-place plan (the file on disk is the source).
    public var sourceText: String
    /// Optional compile step (C, C++, Swift, Rust, Go); runs in `directory`.
    public var compile: RunCommand?
    public var run: RunCommand
    public var environment: [String: String]
    /// The document's real file when running in place; `nil` for a snapshot.
    public var inPlaceSource: URL?

    public init(language: RunnableLanguage, directory: URL, sourceFileName: String, sourceText: String,
                compile: RunCommand?, run: RunCommand, environment: [String: String],
                inPlaceSource: URL? = nil) {
        self.language = language
        self.directory = directory
        self.sourceFileName = sourceFileName
        self.sourceText = sourceText
        self.compile = compile
        self.run = run
        self.environment = environment
        self.inPlaceSource = inPlaceSource
    }

    /// The file the tool is given: the snapshot inside `directory`, or the
    /// document itself when in place (then outside `directory`).
    public var sourceURL: URL { inPlaceSource ?? directory.appendingPathComponent(sourceFileName) }
    /// Whether `RunWorkspace.prepare` writes the source (snapshot plans only).
    public var writesSource: Bool { inPlaceSource == nil }
    public var isInPlace: Bool { inPlaceSource != nil }
    public var workingDirectory: URL { run.workingDirectory }
}

/// Builds a `RunPlan` from a resolved tool. Pure apart from existence checks
/// on the document and its directory.
///
/// - A saved document whose file holds exactly the buffer
///   (`RunDocument.matchesDisk`) runs from its real path, so imports relative
///   to the script resolve (G4). Compile outputs still go to the temp dir.
///   The builder never saves; the caller saves first when needed (D1).
/// - Everything else runs a buffer snapshot written to the temp dir: untitled
///   documents, buffers differing from disk, text containing a carriage
///   return (the snapshot normalises it to LF), and Go / C#
///   (`snapshotOnlyLanguages`).
/// - Working directory: the saved document's parent directory, else the temp dir.
/// - Environment: the app's environment minus `KARU_*` and the app-only
///   variables in `appOnlyEnvironment`, PATH = tool search path (managed bin
///   first when managed), plus fixed variables and the managed provider's
///   overrides.
public struct RunPlanBuilder: Sendable {
    public var workspaceRoot: URL
    public var baseEnvironment: [String: String]

    public init(workspaceRoot: URL = RunWorkspace.defaultRoot,
                baseEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        self.workspaceRoot = workspaceRoot
        self.baseEnvironment = baseEnvironment
    }

    /// Variables Karu's own launch environment sets for Karu alone (Info.plist
    /// `LSEnvironment`, see scripts/bundle-macos.sh); never passed to the
    /// user's programs.
    public static let appOnlyEnvironment: Set<String> = ["MallocSpaceEfficient"]

    /// Variables always set for a run. `PYTHONDONTWRITEBYTECODE` keeps an
    /// in-place run from leaving `__pycache__` in the user's folder.
    public static let fixedEnvironment: [String: String] = [
        "PYTHONUNBUFFERED": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONIOENCODING": "utf-8",
        "NO_COLOR": "1",
        "TERM": "dumb",
        "DOTNET_CLI_TELEMETRY_OPTOUT": "1",
        "DOTNET_NOLOGO": "1",
    ]

    /// Languages that always run a snapshot. Go builds a single file from the
    /// temp dir on purpose (see `makePlan`); where `dotnet run <file>` puts its
    /// build artifacts for a file outside the temp dir is unverified.
    public static let snapshotOnlyLanguages: Set<RunnableLanguage> = [.go, .csharp]

    public func makePlan(language: RunnableLanguage, text: String, documentURL: URL?,
                         documentMatchesDisk: Bool = false,
                         tool: ResolvedTool, preference: RunToolPreference,
                         runID: UUID = UUID()) -> RunPlan {
        let dir = workspaceRoot.appendingPathComponent(runID.uuidString, isDirectory: true)
        let inPlace = Self.inPlaceSource(language: language, text: text, documentURL: documentURL,
                                         matchesDisk: documentMatchesDisk, workspaceRoot: workspaceRoot)
        let source = inPlace == nil ? Self.normalizeLineEndings(text) : ""
        let fileName = inPlace?.lastPathComponent ?? Self.sourceFileName(for: language, text: source)
        let srcPath = inPlace?.path ?? dir.appendingPathComponent(fileName).path
        let binary = dir.appendingPathComponent("a.out").path
        let cwd = Self.workingDirectory(documentURL: documentURL, fallback: dir)
        let exe = tool.executable
        let lead = tool.leadingArguments

        var compile: RunCommand?
        let run: RunCommand
        switch language {
        case .python:
            run = RunCommand(executable: exe, arguments: lead + ["-u", srcPath], workingDirectory: cwd)
        case .javascript, .typescript, .bash, .java:
            run = RunCommand(executable: exe, arguments: lead + [srcPath], workingDirectory: cwd)
        case .go:
            // Build in the temp dir (no go.mod there) rather than `go run` from the
            // document's directory, which fails inside an unrelated Go module.
            compile = RunCommand(executable: exe, arguments: lead + ["build", "-o", binary, srcPath],
                                 workingDirectory: dir)
            run = RunCommand(executable: binary, arguments: [], workingDirectory: cwd)
        case .csharp:
            run = RunCommand(executable: exe, arguments: lead + ["run", srcPath], workingDirectory: cwd)
        case .c, .cpp:
            var args = lead + ["-O0"]
            if language == .cpp, !preference.extraFlags.contains(where: { $0.hasPrefix("-std=") }) {
                args.append("-std=c++20")
            }
            args += preference.extraFlags + [srcPath, "-o", binary]
            compile = RunCommand(executable: exe, arguments: args, workingDirectory: dir)
            run = RunCommand(executable: binary, arguments: [], workingDirectory: cwd)
        case .swift:
            compile = RunCommand(executable: exe, arguments: lead + [srcPath, "-o", binary], workingDirectory: dir)
            run = RunCommand(executable: binary, arguments: [], workingDirectory: cwd)
        case .rust:
            compile = RunCommand(executable: exe, arguments: lead + ["--edition", "2021", srcPath, "-o", binary],
                                 workingDirectory: dir)
            run = RunCommand(executable: binary, arguments: [], workingDirectory: cwd)
        }

        compile?.environmentOverrides = tool.compileEnvironment
        return RunPlan(language: language, directory: dir, sourceFileName: fileName, sourceText: source,
                       compile: compile, run: run,
                       environment: Self.environment(base: baseEnvironment, tool: tool),
                       inPlaceSource: inPlace)
    }

    /// The document's file when it may run in place, else `nil` (snapshot).
    static func inPlaceSource(language: RunnableLanguage, text: String, documentURL: URL?,
                              matchesDisk: Bool, workspaceRoot: URL) -> URL? {
        guard matchesDisk, let url = documentURL, url.isFileURL,
              !snapshotOnlyLanguages.contains(language),
              // Byte-level, as in `normalizeLineEndings`: "\r\n" is one Character.
              !text.utf8.contains(UInt8(ascii: "\r")) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        // A document inside the run workspace itself would be removed with it.
        let rootPath = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let filePath = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard !filePath.hasPrefix(rootPath + "/") else { return nil }
        return url
    }

    // MARK: Pieces (exposed for tests and T16.3b)

    public static func normalizeLineEndings(_ text: String) -> String {
        // Byte-level check: "\r\n" is a single Character, so `contains("\r")` misses it.
        guard text.utf8.contains(UInt8(ascii: "\r")) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    public static func sourceFileName(for language: RunnableLanguage, text: String) -> String {
        switch language {
        case .python: return "main.py"
        case .javascript: return "main.js"
        case .typescript: return "main.ts"
        case .bash: return "main.sh"
        case .c: return "main.c"
        case .cpp: return "main.cpp"
        case .swift: return "main.swift"
        case .go: return "main.go"
        case .rust: return "main.rs"
        case .java: return (javaPublicClass(in: text) ?? "Main") + ".java"
        case .csharp: return "main.cs"
        }
    }

    private static let javaClassRegex = try! NSRegularExpression(
        pattern: #"\bpublic\s+(?:(?:final|abstract)\s+)*class\s+([A-Za-z_$][\w$]*)"#)

    /// Name of the first `public [final|abstract] class X`, if any.
    public static func javaPublicClass(in text: String) -> String? {
        let ns = text as NSString
        guard let match = javaClassRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }

    static func workingDirectory(documentURL: URL?, fallback: URL) -> URL {
        guard let url = documentURL, url.isFileURL else { return fallback }
        let parent = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
            return fallback
        }
        return parent
    }

    public static func environment(base: [String: String], tool: ResolvedTool) -> [String: String] {
        var env = base.filter { !$0.key.hasPrefix("KARU_") && !appOnlyEnvironment.contains($0.key) }
        env["PATH"] = tool.searchPath
        for (key, value) in fixedEnvironment { env[key] = value }
        // GUI apps often start without a locale; give children a UTF-8 one so
        // e.g. Java's stdout encoding does not degrade CJK text to "?".
        if env["LANG"] == nil, env["LC_ALL"] == nil, env["LC_CTYPE"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        for (key, value) in tool.environment { env[key] = value }
        return env
    }
}

/// Temp-directory lifecycle for runs: `<tmp>/Karu-Run/<UUID>/`.
public enum RunWorkspace {
    public static var defaultRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Karu-Run", isDirectory: true)
    }

    /// Creates the plan's directory and, for a snapshot plan, writes the
    /// source (UTF-8, LF) inside it. An in-place source is never written.
    public static func prepare(_ plan: RunPlan) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plan.directory, withIntermediateDirectories: true)
        guard plan.writesSource else { return }
        try Data(plan.sourceText.utf8).write(to: plan.directory.appendingPathComponent(plan.sourceFileName))
    }

    /// Removes a finished run's directory (errors ignored). `removeItem` does
    /// not follow symlinks inside it. Refuses a directory that would contain
    /// an in-place document or the run's working directory, so a malformed
    /// plan can never take the user's folder with it.
    public static func cleanup(_ plan: RunPlan) {
        guard isRemovable(plan) else { return }
        try? FileManager.default.removeItem(at: plan.directory)
    }

    static func isRemovable(_ plan: RunPlan) -> Bool {
        guard let source = plan.inPlaceSource else { return true }
        let dir = plan.directory.standardizedFileURL.resolvingSymlinksInPath().path
        for url in [source, plan.run.workingDirectory] {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            if path == dir || path.hasPrefix(dir + "/") { return false }
        }
        return true
    }

    /// Removes leftover run directories (e.g. after a crash) whose
    /// modification date is older than `age`. Returns the number removed.
    @discardableResult
    public static func purgeStale(olderThan age: TimeInterval, root: URL = defaultRoot, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                        options: [.skipsHiddenFiles]) else { return 0 }
        var removed = 0
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, now.timeIntervalSince(modified) > age else { continue }
            if (try? fm.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}

/// Convenience pipeline for T16.3b: resolve the tool, build the plan and
/// write the workspace. Blocking (login-PATH capture, probes, file I/O) —
/// call it off the main thread, e.g. `Task.detached { preparer.prepare(...) }`.
public struct RunPreparer: Sendable {
    public var locator: ToolchainLocator
    public var builder: RunPlanBuilder

    public init(locator: ToolchainLocator = ToolchainLocator(), builder: RunPlanBuilder = RunPlanBuilder()) {
        self.locator = locator
        self.builder = builder
    }

    public func prepare(language: RunnableLanguage, text: String, documentURL: URL?,
                        documentMatchesDisk: Bool = false,
                        preference: RunToolPreference) -> Result<RunPlan, RunFailure> {
        let tool: ResolvedTool
        switch locator.resolve(language, preference: preference, text: text) {
        case .success(let resolved): tool = resolved
        case .failure(let failure): return .failure(failure)
        }
        let plan = builder.makePlan(language: language, text: text, documentURL: documentURL,
                                    documentMatchesDisk: documentMatchesDisk,
                                    tool: tool, preference: preference)
        do {
            try RunWorkspace.prepare(plan)
        } catch {
            return .failure(.workspaceFailed(error.localizedDescription))
        }
        return .success(plan)
    }
}
