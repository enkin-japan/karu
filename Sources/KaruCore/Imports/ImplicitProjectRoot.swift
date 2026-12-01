import Foundation

// G5 (IMPORTS-AND-EDITING-PLAN, decisions U1 / D3) — the implicit project
// root of a saved document outside every project folder: import resolution
// treats it like a project folder (Python search path ①, its venv, relative
// imports; JS / TS relative specifiers and `node_modules` up to it).
//
// From the document's directory (level 0) up to `maxLevels` levels, the
// first directory holding a project marker is the root; without one, the
// document's directory is. The user's home directory, `/` and a volume root
// (`/Volumes/<name>`) are never probed and never a root: the walk stops
// below them, and a document directly in one of them has no implicit root.
//
// `find` probes the disk (one `stat` per marker and level) and runs on the
// import queue only, when a lookup first needs the root (`ImportScope`).

enum ImplicitProjectRoot {
    /// Files or directories that mark a project's top.
    static let markers = [".git", ".hg", "package.json", "tsconfig.json", "jsconfig.json", "pyproject.toml",
                          "setup.py", "setup.cfg", "requirements.txt", "Cargo.toml", "go.mod"]
    /// Levels walked above the document's directory (which is level 0).
    static let maxLevels = 6

    /// A directory that is never probed and never a root: `/`, `home`, a
    /// volume root. Plain string work (no disk; safe on the main thread).
    static func isBoundary(_ directory: String, home: String) -> Bool {
        let dir = trimmed(directory)
        if dir.isEmpty || dir == "/" || dir == trimmed(home) { return true }
        let parts = dir.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count == 2 && parts[0] == "Volumes"
    }

    /// The root for a document in `directory` (spelled as the document path
    /// spells it); nil when `directory` itself is a boundary. Import queue.
    static func find(from directory: String, home: String, fs: ImportFileSystem) -> String? {
        let start = trimmed(directory)
        guard !isBoundary(start, home: home) else { return nil }
        var dir = start
        for level in 0...maxLevels {
            if markers.contains(where: { fs.info(ImportPath.join(dir, $0)) != nil }) { return dir }
            let parent = ImportPath.parent(dir)
            if level == maxLevels || parent == dir || isBoundary(parent, home: home) { break }
            dir = parent
        }
        return start
    }

    private static func trimmed(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }
}
