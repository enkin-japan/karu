import AppKit
import Foundation
import Testing
@testable import KaruCore

// H1 (docs/REFERENCE-COLOURS-AND-BRACKETS-PLAN.md): the reference standard is
// VS Code with semantic highlighting on — a name has the same colour where it
// is used as where it is declared, and an identifier with no more specific
// category takes the variable colour. Colour values do not change.

// MARK: - The three policy switches (pure)

@Suite("ReferenceColourSwitches")
struct ReferenceColourSwitchTests {
    /// The identifier pass over the whole of `text` with no rule tokens
    /// unless given: each identifier the pass colours, with its kind.
    private func classify(_ text: String, policy: IdentifierPolicy, table: WordIndex.SymbolTable? = nil,
                          tokens: [(range: NSRange, kind: TokenKind)] = []) -> [(word: String, kind: TokenKind)] {
        let ns = text as NSString
        var tokens = tokens
        let out = HighlightEngine.identifierTokens(in: ns, range: NSRange(location: 0, length: ns.length),
                                                   tokens: &tokens, roles: [], table: table, policy: policy)
        return out.map { (ns.substring(with: $0.range), $0.kind) }
    }

    private func kind(_ result: [(word: String, kind: TokenKind)], _ word: String, _ occurrence: Int = 1) -> TokenKind? {
        let hits = result.filter { $0.word == word }
        return hits.count >= occurrence ? hits[occurrence - 1].kind : nil
    }

    private let none = IdentifierPolicy(tableFunctions: false, tableTypes: false, tableVariables: false)

    @Test func switchesAreOffByDefault() {
        let policy = IdentifierPolicy()
        #expect(!policy.callsAreFunctions && !policy.membersSkipTable && !policy.typesBeforeCalls)
        #expect(!policy.upperSnakeConstants && !policy.unresolvedBySpelling && !policy.tableConstants)
        // Without them a table-less pass colours nothing.
        #expect(classify("make(Tool, MAX_SIZE).run()", policy: none).isEmpty)
    }

    /// Switch 1: an unresolved name in call form is a function; a name the
    /// table resolves keeps its category.
    @Test func callFormIsAFunction() {
        var policy = none
        policy.callsAreFunctions = true
        let r = classify("make (1) + other + item(2)", policy: policy)
        #expect(kind(r, "make") == .symbolFunction)                 // blanks before `(` allowed
        #expect(kind(r, "item") == .symbolFunction)
        #expect(kind(r, "other") == nil)
        policy.tableVariables = true
        let table = WordIndex.SymbolTable(variables: ["item"])
        #expect(kind(classify("item(2)", policy: policy, table: table), "item") == .symbolVariable)
        #expect(kind(classify("make(1)", policy: none), "make") == nil)
    }

    /// Switch 2: a member is a function when called, else a variable, and
    /// never looked up in the table; `..` / `...` are no member access.
    @Test func membersSkipTheTable() {
        let table = WordIndex.SymbolTable(functions: ["name", "run"], types: ["Kind"])
        var policy = IdentifierPolicy()
        policy.membersSkipTable = true
        let r = classify("obj.name + obj. run() + name + obj.Kind + a..b + f(...rest) + (x, .Kind)", policy: policy,
                         table: table)
        #expect(kind(r, "name", 1) == .symbolVariable)              // a field named like a function
        #expect(kind(r, "run") == .symbolFunction)
        #expect(kind(r, "name", 2) == .symbolFunction)              // the bare table function
        #expect(kind(r, "Kind") == .symbolVariable)                 // members are not table types either
        #expect(kind(r, "b") == nil)
        #expect(kind(r, "rest") == nil)
        #expect(kind(r, "Kind", 2) == .type)                        // a leading `.` is no member access
        // Off: the table decides.
        let off = classify("obj.name + obj.Kind", policy: IdentifierPolicy(), table: table)
        #expect(kind(off, "name") == .symbolFunction)
        #expect(kind(off, "Kind") == .type)
        // With all-caps constants, an all-caps member is a constant.
        policy.upperSnakeConstants = true
        #expect(kind(classify("Color.RED", policy: policy, table: table), "RED") == .constant)
    }

    /// Switch 3: a table type wins over the table's function and over the
    /// call form; a name after `new` is a type; and the call / object rules'
    /// tokens are re-typed.
    @Test func typesWinOverCalls() {
        let table = WordIndex.SymbolTable(functions: ["Animal", "make"], types: ["Animal", "Color"])
        var policy = IdentifierPolicy()
        #expect(kind(classify("Animal(1)", policy: policy, table: table), "Animal") == .symbolFunction)
        policy.typesBeforeCalls = true
        #expect(kind(classify("Animal(1)", policy: policy, table: table), "Animal") == .type)
        #expect(kind(classify("make(1)", policy: policy, table: table), "make") == .symbolFunction)
        // After `new`, without a table too; not after `renew`.
        var bare = none
        bare.typesBeforeCalls = true
        let r = classify("x = new Widget<T>(); y = new\tPlain; z = renew Other", policy: bare)
        #expect(kind(r, "Widget") == .type)
        #expect(kind(r, "Plain") == .type)
        #expect(kind(r, "Other") == nil)
        // Rule tokens: a call after `new`, a call or object naming a table type.
        let text = "new Tool(); Color.Red; Animal(2); make(3); other.x"
        let ns = text as NSString
        func token(_ word: String, _ kind: TokenKind) -> (range: NSRange, kind: TokenKind) {
            (ns.range(of: word), kind)
        }
        let rules = [token("Tool", .symbolFunction), token("Color", .symbolVariable),
                     token("Animal", .symbolFunction), token("make", .symbolFunction),
                     token("other", .symbolVariable)]
        var retyped = rules
        _ = HighlightEngine.identifierTokens(in: ns, range: NSRange(location: 0, length: ns.length),
                                             tokens: &retyped, roles: [], table: table, policy: policy)
        #expect(retyped.map(\.kind) == [.type, .type, .type, .symbolFunction, .symbolVariable])
        var untouched = rules
        _ = HighlightEngine.identifierTokens(in: ns, range: NSRange(location: 0, length: ns.length),
                                             tokens: &untouched, roles: [], table: table, policy: IdentifierPolicy())
        #expect(untouched.map(\.kind) == rules.map(\.kind))
    }

    /// The spelling switches and table constants (Python, C, Java, Rust; Go,
    /// C#), after the table's functions and types.
    @Test func spellingAndConstants() {
        let table = WordIndex.SymbolTable(functions: ["MAKE"], types: ["HTTP"], variables: ["Base", "Limit"],
                                          constants: ["Limit"])
        var policy = IdentifierPolicy()
        policy.upperSnakeConstants = true
        policy.unresolvedBySpelling = true
        let r = classify("MAX_SIZE A1 T HTTP MAKE Base Tool OrderedDict _x Limit", policy: policy, table: table)
        #expect(kind(r, "MAX_SIZE") == .constant)
        #expect(kind(r, "A1") == .constant)
        #expect(kind(r, "T") == nil)
        #expect(kind(r, "HTTP") == .type)                           // the table's type wins
        #expect(kind(r, "MAKE") == .symbolFunction)
        #expect(kind(r, "Base") == .type)                           // spelling before table variables
        #expect(kind(r, "Tool") == .type)
        #expect(kind(r, "OrderedDict") == .type)
        #expect(kind(r, "_x") == nil)
        #expect(kind(r, "Limit") == .type)                          // spelt like a type, constants off
        policy.tableConstants = true
        #expect(kind(classify("Limit", policy: policy, table: table), "Limit") == .constant)
        // An object-rule token naming a table constant (C# `label.Length`).
        let text = "Limit.Length"
        var tokens: [(range: NSRange, kind: TokenKind)] = [(NSRange(location: 0, length: 5), .symbolVariable)]
        _ = HighlightEngine.identifierTokens(in: text as NSString, range: NSRange(location: 0, length: 12),
                                             tokens: &tokens, roles: [], table: table, policy: policy)
        #expect(tokens[0].kind == .constant)
        #expect(HighlightEngine.isUpperSnake("R2D2_") && !HighlightEngine.isUpperSnake("__")
                && !HighlightEngine.isUpperSnake("1A") && !HighlightEngine.isUpperSnake("HTTPServer"))
    }

    /// A role in the variable colour yields to the spelling (an all-caps
    /// binding is a constant at its declaration); other roles do not.
    @Test func spellingOverVariableRolesOnly() {
        let text = "LIMIT MAX Model"
        let ns = text as NSString
        var policy = IdentifierPolicy()
        policy.upperSnakeConstants = true
        policy.unresolvedBySpelling = true
        var tokens: [(range: NSRange, kind: TokenKind)] = []
        let roles: [(range: NSRange, kind: TokenKind)] = [(ns.range(of: "LIMIT"), .symbolVariable),
                                                           (ns.range(of: "MAX"), .symbolFunction),
                                                           (ns.range(of: "Model"), .symbolVariable)]
        let out = HighlightEngine.identifierTokens(in: ns, range: NSRange(location: 0, length: ns.length),
                                                   tokens: &tokens, roles: roles, table: nil, policy: policy)
        #expect(out.map(\.kind) == [.constant, .symbolFunction, .type])
    }

    /// PEP 8 CapWords never contain an underscore: `X_train` is no type
    /// spelling.
    @Test func typeSpellingHasNoUnderscore() {
        for word in ["Tool", "OrderedDict", "HTTPServer", "Ab"] {
            #expect(HighlightEngine.isSpeltLikeType(word), "\(word)")
        }
        for word in ["T", "MAX", "_Private", "X_train", "N_samples", "Tool_", "tool", "HTTP"] {
            #expect(!HighlightEngine.isSpeltLikeType(word), "\(word)")
        }
        var policy = none
        policy.unresolvedBySpelling = true
        let r = classify("X_train Tool", policy: policy)
        #expect(kind(r, "X_train") == nil)
        #expect(kind(r, "Tool") == .type)
    }

    /// Spelling decides the type colour only for names the file does not
    /// bind itself: a name in `boundVariables` is a variable at its binding
    /// (role path) and where used (table path), also in call form; the
    /// all-caps constant spelling still applies to it.
    @Test func boundVariablesAreNotTypeSpelt() {
        let table = WordIndex.SymbolTable(variables: ["Sigma"], boundVariables: ["Sigma", "Model", "LIMIT"])
        var policy = IdentifierPolicy(otherIdentifiers: .symbolVariable, callsAreFunctions: true)
        policy.upperSnakeConstants = true
        policy.unresolvedBySpelling = true
        let r = classify("Sigma Model(1) Tool Other(2) LIMIT", policy: policy, table: table)
        #expect(kind(r, "Sigma") == .symbolVariable)
        #expect(kind(r, "Model") == .symbolVariable)                // bound, unlisted, call form
        #expect(kind(r, "Tool") == .type)                           // not bound: spelling
        #expect(kind(r, "Other") == .type)
        #expect(kind(r, "LIMIT") == .constant)
        // Role path: a variable role of a bound name keeps the variable colour.
        let text = "Sigma = LIMIT"
        let ns = text as NSString
        var tokens: [(range: NSRange, kind: TokenKind)] = []
        let roles: [(range: NSRange, kind: TokenKind)] = [(ns.range(of: "Sigma"), .symbolVariable)]
        let out = HighlightEngine.identifierTokens(in: ns, range: NSRange(location: 0, length: ns.length),
                                                   tokens: &tokens, roles: roles, table: table, policy: policy)
        #expect(out.map(\.kind) == [.symbolVariable, .constant])
    }

    /// The scan fills `boundVariables` with names bound other than by an
    /// import (Python only); import-only names stay out.
    @Test func boundVariablesTable() {
        let python = """
            from helper import Tool, Both, make_tool
            import numpy as np
            import other as Alias
            from data import X_train
            Both = 1
            Sigma = 2
            a, Pair = 3, 4
            class Account:
                Field = 1
            def fit(Param, *Rest):
                global Shared
                for I_x in Param:
                    pass
                with open(Param) as Handle:
                    pass
            """
        let table = DeclarationScan.scan(text: python, languageIdentifier: "python").table
        #expect(table.boundVariables == ["Both", "Sigma", "a", "Pair", "Field", "Param", "Rest", "Shared",
                                         "I_x", "Handle"])
        for language in ["javascript", "typescript", "go", "csharp", "java", "c", "swift", "rust"] {
            let scan = DeclarationScan.scan(text: "let a = 1; var b = 2; int c = 3; func f(d int) {}",
                                            languageIdentifier: language)
            #expect(scan.table.boundVariables.isEmpty, "\(language)")
        }
    }
}

// MARK: - Declaration and use per language (engine)

@Suite("ReferenceColours", .serialized)
@MainActor
struct ReferenceColourTests {
    typealias Painter = SyntaxPositionRoleTests.Painter
    private let theme = HighlightTheme()

    /// Expects `word` (its `occurrence`-th inside the first `context`) to
    /// have the colour of `kind`.
    private func expect(_ p: Painter, _ word: String, in context: String, _ kind: TokenKind, _ occurrence: Int = 1,
                        sourceLocation: SourceLocation = #_sourceLocation) {
        let colour = p.colour(of: word, in: context, occurrence: occurrence)
        #expect(colour != nil || theme.color(for: kind) == nil, "\(word) in \(context.debugDescription): uncoloured",
                sourceLocation: sourceLocation)
        #expect(colour === theme.color(for: kind), "\(word) in \(context.debugDescription): not \(kind)",
                sourceLocation: sourceLocation)
    }

    /// Expects `word` in `context` to be uncoloured.
    private func expectPlain(_ p: Painter, _ word: String, in context: String,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(p.colour(of: word, in: context) == nil, "\(word) in \(context.debugDescription)",
                sourceLocation: sourceLocation)
    }

    // MARK: Python

    static let python = """
        import os
        from helper import Tool, make_tool
        import numpy as np
        from .models import User

        LIMIT = 10
        count = 0

        class Animal:
            kind = "x"
            def __init__(self, name):
                self.name = name
            def speak(self, times):
                return self.name * times  # note

        def greet(person, loud=False):
            message = "hi " + person
            return message

        pet = Animal("a")
        other: Animal = pet
        pet.speak(LIMIT)
        result = greet(pet.name, loud=True)
        callback = greet
        tool = Tool()
        make_tool(tool, count)
        print(os.path.join("a", result), np.zeros(3))
        try:
            pass
        except CustomError as error:
            raise
        def run(x: Tool) -> Tool:
            global count
            return x

        """

    @Test func pythonDeclarationsAndUses() {
        let p = Painter(Self.python, language: "python")
        // Imports: module names (also where used) types; imported names by spelling.
        expect(p, "os", in: "import os", .type)
        expect(p, "helper", in: "from helper", .type)
        expect(p, "models", in: "from .models", .type)
        expect(p, "Tool", in: "import Tool, make_tool", .type)
        expect(p, "make_tool", in: "import Tool, make_tool", .symbolVariable)
        expect(p, "numpy", in: "import numpy as np", .type)
        expect(p, "np", in: "import numpy as np", .type)
        expect(p, "os", in: "os.path.join", .type)
        expect(p, "path", in: "os.path.join", .symbolVariable)
        expect(p, "join", in: "os.path.join", .symbolFunction)
        expect(p, "np", in: "np.zeros", .type)
        expect(p, "zeros", in: "np.zeros", .symbolFunction)
        // Variables, constants, class attributes.
        expect(p, "LIMIT", in: "LIMIT = 10", .constant)
        expect(p, "LIMIT", in: "pet.speak(LIMIT)", .constant)
        expect(p, "count", in: "count = 0", .symbolVariable)
        expect(p, "count", in: "make_tool(tool, count)", .symbolVariable)
        expect(p, "count", in: "global count", .symbolVariable)
        expect(p, "kind", in: "kind = \"x\"", .symbolVariable)
        // Members and parameters in the body.
        expect(p, "name", in: "self.name = name", .symbolVariable, 1)
        expect(p, "name", in: "self.name = name", .symbolVariable, 2)
        expect(p, "times", in: "self.name * times", .symbolVariable)
        expect(p, "person", in: "\"hi \" + person", .symbolVariable)
        expect(p, "message", in: "message = \"hi", .symbolVariable)
        expect(p, "message", in: "return message", .symbolVariable)
        // The section-1 gaps: calls, instantiation, annotations, references.
        expect(p, "pet", in: "pet = Animal(\"a\")", .symbolVariable)
        expect(p, "Animal", in: "pet = Animal(\"a\")", .type)
        expect(p, "other", in: "other: Animal = pet", .symbolVariable)
        expect(p, "Animal", in: "other: Animal = pet", .type)
        expect(p, "pet", in: "other: Animal = pet", .symbolVariable)
        expect(p, "pet", in: "pet.speak(LIMIT)", .symbolVariable)
        expect(p, "speak", in: "pet.speak(LIMIT)", .symbolFunction)
        expect(p, "result", in: "result = greet", .symbolVariable)
        expect(p, "greet", in: "result = greet", .symbolFunction)
        expect(p, "pet", in: "greet(pet.name", .symbolVariable)
        expect(p, "name", in: "greet(pet.name", .symbolVariable)
        expect(p, "loud", in: "loud=True", .parameter)
        expect(p, "callback", in: "callback = greet", .symbolVariable)
        expect(p, "greet", in: "callback = greet", .symbolFunction)
        expect(p, "tool", in: "tool = Tool()", .symbolVariable)
        expect(p, "Tool", in: "tool = Tool()", .type)
        expect(p, "make_tool", in: "make_tool(tool, count)", .symbolFunction)
        expect(p, "tool", in: "(tool, count)", .symbolVariable)
        expect(p, "CustomError", in: "except CustomError", .type)
        expect(p, "error", in: "as error", .symbolVariable)
        expect(p, "Tool", in: "x: Tool", .type)
        expect(p, "Tool", in: "-> Tool", .type)
        // Declarations keep their roles.
        expect(p, "Animal", in: "class Animal", .type)
        expect(p, "greet", in: "def greet", .symbolFunction)
        expect(p, "person", in: "def greet(person", .parameter)
    }

    @Test func pythonKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.python, language: "python")
        expect(p, "def", in: "def greet", .keyword)
        expect(p, "class", in: "class Animal", .keyword)
        expect(p, "import", in: "import os", .controlKeyword)
        expect(p, "as", in: "numpy as np", .controlKeyword)
        expect(p, "return", in: "return message", .controlKeyword)
        expect(p, "self", in: "self.name = name", .keyword)
        expect(p, "True", in: "loud=True", .keyword)
        expect(p, "hi", in: "\"hi \"", .string)
        expect(p, "note", in: "# note", .comment)
        expect(p, "10", in: "LIMIT = 10", .number)
        expect(p, "print", in: "print(os", .builtin)
        expect(p, "__init__", in: "def __init__", .symbolFunction)
    }

    /// A decorator, a soft keyword and an f-string field keep their colours.
    @Test func pythonDecoratorsSoftKeywordsAndFStringsAreUnchanged() {
        let p = Painter("@property\ndef f(x):\n    match x:\n        case 1: pass\n    return f\"{x!r}\"\n",
                        language: "python")
        expect(p, "@property", in: "@property", .symbolFunction)
        expect(p, "match", in: "match x", .controlKeyword)
        expect(p, "{", in: "f\"{x", .interpolationDelimiter)
        expect(p, "x", in: "{x!r}", .symbolVariable)
        expect(p, "!r", in: "{x!r}", .interpolationDelimiter)
    }

    static let pythonBindings = """
        import numpy as np
        from collections import namedtuple
        from helper import Tool, make_tool
        from data import X_train as X_in, N_samples
        from both import Mixed

        class Account:
            pass

        Point = namedtuple("Point", ["x", "y"])
        Mixed = Mixed()
        LIMIT = 10

        def fit(X_train, Y_pred, Model):
            Sigma = np.cov(X_train)
            Kp = Sigma.mean() + Y_pred.sum()
            origin = Point(0, 0)
            return Model(Kp), origin

        def use(Item):
            print(Item, Item.name, Tool(), make_tool(), X_in, N_samples, Mixed, LIMIT)

        """

    /// Spelling decides the type colour only for names the file does not
    /// bind itself; a name bound by an assignment or parameter is a variable
    /// at its declaration and wherever it is used.
    @Test func pythonBoundNamesAreVariablesNotTypeSpelt() {
        let p = Painter(Self.pythonBindings, language: "python")
        // Parameters: the role in the `def` line, the variable colour in the body.
        expect(p, "X_train", in: "def fit(X_train", .parameter)
        expect(p, "Y_pred", in: "X_train, Y_pred, Model)", .parameter)
        expect(p, "Model", in: "Y_pred, Model)", .parameter)
        expect(p, "X_train", in: "np.cov(X_train)", .symbolVariable)
        expect(p, "Y_pred", in: "Y_pred.sum()", .symbolVariable)
        expect(p, "Model", in: "return Model(Kp)", .symbolVariable)       // call form stays a variable
        expect(p, "Item", in: "def use(Item)", .parameter)
        expect(p, "Item", in: "print(Item,", .symbolVariable)
        expect(p, "Item", in: "Item.name", .symbolVariable)
        // Plain locals at their assignment and use.
        expect(p, "Sigma", in: "Sigma = np", .symbolVariable)
        expect(p, "Sigma", in: "Sigma.mean()", .symbolVariable)
        expect(p, "Kp", in: "Kp = Sigma", .symbolVariable)
        expect(p, "Kp", in: "Model(Kp)", .symbolVariable)
        expect(p, "origin", in: "origin = Point", .symbolVariable)
        expect(p, "origin", in: "(Kp), origin", .symbolVariable)
        // A class made by assignment is a variable (accepted cost).
        expect(p, "Point", in: "Point = namedtuple", .symbolVariable)
        expect(p, "Point", in: "Point(0, 0)", .symbolVariable)
        // Import-only and table names keep their colours.
        expect(p, "Tool", in: "import Tool, make_tool", .type)
        expect(p, "Tool", in: "Tool(),", .type)
        expect(p, "make_tool", in: "import Tool, make_tool", .symbolVariable)
        expect(p, "make_tool", in: "make_tool(),", .symbolFunction)
        expect(p, "Account", in: "class Account", .type)
        expect(p, "np", in: "import numpy as np", .type)
        expect(p, "np", in: "np.cov", .type)
        expect(p, "namedtuple", in: "namedtuple(\"Point\"", .symbolFunction)
        // An imported underscore name is no type spelling.
        expect(p, "X_in", in: "as X_in", .symbolVariable)
        expect(p, "X_in", in: ", X_in,", .symbolVariable)
        expect(p, "N_samples", in: "X_in, N_samples", .symbolVariable)
        expect(p, "N_samples", in: ", N_samples, Mixed", .symbolVariable)
        // Imported and assigned: a variable everywhere.
        expect(p, "Mixed", in: "import Mixed", .symbolVariable)
        expect(p, "Mixed", in: "Mixed = Mixed()", .symbolVariable, 1)
        expect(p, "Mixed", in: "Mixed = Mixed()", .symbolVariable, 2)
        expect(p, "Mixed", in: "N_samples, Mixed, LIMIT", .symbolVariable)
        // All-caps constants keep the constant colour at assignment and use.
        expect(p, "LIMIT", in: "LIMIT = 10", .constant)
        expect(p, "LIMIT", in: "Mixed, LIMIT)", .constant)
    }

    // MARK: C

    static let c = """
        #include <stdio.h>
        #include "helper.h"
        #define LIMIT 10
        #define MAX(a, b) ((a) > (b) ? (a) : (b))
        typedef struct Point { int x; int y; } Point;
        enum Mode { FAST, SLOW };
        static int count = 0;
        int add(int a, int b) { return a + b; }
        int main(void) {
            Point p = { 1, 2 };
            struct Point *q = &p;
            int total = add(p.x, q->y) + LIMIT + count;
            enum Mode m = FAST; // note
            printf("%d\\n", total + MAX(1, 2));
            return m;
        }

        """

    @Test func cDeclarationsAndUses() {
        let p = Painter(Self.c, language: "c")
        expect(p, "LIMIT", in: "#define LIMIT", .constant)
        expect(p, "LIMIT", in: "+ LIMIT +", .constant)
        expect(p, "MAX", in: "#define MAX", .symbolFunction)
        expect(p, "MAX", in: "MAX(1, 2)", .symbolFunction)
        expect(p, "Point", in: "struct Point {", .type)
        expect(p, "Point", in: "} Point;", .type)
        expect(p, "Point", in: "Point p =", .type)
        expect(p, "Point", in: "struct Point *q", .type)
        expect(p, "x", in: "int x;", .symbolVariable)
        expect(p, "Mode", in: "enum Mode {", .type)
        expect(p, "Mode", in: "enum Mode m", .type)
        expect(p, "FAST", in: "{ FAST, SLOW }", .constant)
        expect(p, "FAST", in: "m = FAST", .constant)
        expect(p, "count", in: "static int count", .symbolVariable)
        expect(p, "count", in: "+ count;", .symbolVariable)
        expect(p, "a", in: "return a + b", .symbolVariable)
        expect(p, "b", in: "return a + b", .symbolVariable)
        expect(p, "p", in: "Point p =", .symbolVariable)
        expect(p, "p", in: "= &p", .symbolVariable)
        expect(p, "x", in: "p.x", .symbolVariable)
        expect(p, "total", in: "int total", .symbolVariable)
        expect(p, "total", in: "total + MAX", .symbolVariable)
        expect(p, "m", in: "return m;", .symbolVariable)
        expect(p, "add", in: "= add(", .symbolFunction)
        expect(p, "a", in: "(int a,", .parameter)
    }

    @Test func cKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.c, language: "c")
        expect(p, "#include", in: "#include \"helper.h\"", .controlKeyword)
        expect(p, "helper", in: "\"helper.h\"", .string)
        expect(p, "stdio", in: "<stdio.h>", .string)
        expect(p, "int", in: "int main", .keyword)
        expect(p, "struct", in: "typedef struct", .keyword)
        expect(p, "return", in: "return m;", .controlKeyword)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "LIMIT 10", .number)
        expect(p, "printf", in: "printf(", .builtin)
        expect(p, "%d", in: "\"%d", .symbolVariable)               // printf placeholder
    }

    // MARK: Java

    static let java = """
        import java.util.List;
        import static java.lang.Math.max;
        public class Main {
            static final int LIMIT = 10;
            enum Color { RED, GREEN }
            private int count = 0;
            static class Animal {
                String name;
                Animal(String name) { this.name = name; }
                int speak(int times) { return times; }
            }
            static int greet(Animal person, int loud) {
                int message = person.speak(loud); // note
                return message + LIMIT + Main.LIMIT;
            }
            public static void main(String[] args) {
                Animal pet = new Animal("a");
                List<Animal> pets = List.of(pet);
                Color c = Color.RED;
                int result = greet(pet, 1);
                System.out.println(result + pets.size());
            }
        }

        """

    @Test func javaDeclarationsAndUses() {
        let p = Painter(Self.java, language: "java")
        expectPlain(p, "java", in: "import java.util.List")
        expectPlain(p, "util", in: "import java.util.List")
        expect(p, "List", in: "import java.util.List", .type)
        expect(p, "Math", in: "java.lang.Math.max", .type)
        expect(p, "static", in: "import static", .keyword)
        expect(p, "LIMIT", in: "int LIMIT = 10", .constant)
        expect(p, "LIMIT", in: "message + LIMIT", .constant)
        expect(p, "LIMIT", in: "Main.LIMIT", .constant)
        expect(p, "RED", in: "{ RED, GREEN }", .constant)
        expect(p, "RED", in: "Color.RED", .constant)
        expect(p, "Color", in: "Color c =", .type)
        expect(p, "Color", in: "= Color.RED", .type)
        expect(p, "name", in: "this.name = name", .symbolVariable, 1)
        expect(p, "name", in: "this.name = name", .symbolVariable, 2)
        expect(p, "times", in: "return times;", .symbolVariable)
        expect(p, "loud", in: "speak(loud)", .symbolVariable)
        expect(p, "message", in: "return message", .symbolVariable)
        expect(p, "Animal", in: "new Animal(", .type)
        expect(p, "List", in: "List.of(pet)", .type)
        expect(p, "pet", in: "List.of(pet)", .symbolVariable)
        expect(p, "pet", in: "greet(pet, 1)", .symbolVariable)
        expect(p, "result", in: "println(result", .symbolVariable)
        expect(p, "size", in: "pets.size()", .symbolFunction)
        expect(p, "speak", in: "person.speak", .symbolFunction)
    }

    @Test func javaKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.java, language: "java")
        expect(p, "class", in: "public class Main", .keyword)
        expect(p, "import", in: "import java.util", .keyword)
        expect(p, "new", in: "new Animal", .controlKeyword)
        expect(p, "return", in: "return times", .controlKeyword)
        expect(p, "int", in: "int speak", .type)
        expect(p, "String", in: "String name;", .type)
        expect(p, "a", in: "(\"a\")", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "LIMIT = 10", .number)
        expect(p, "this", in: "this.name", .keyword)
    }

    // MARK: Swift

    static let swift = """
        import Foundation
        let limit = 10
        var count = 0
        struct Animal {
            var name: String
            func speak(times: Int) -> String { name }
        }
        enum Mode { case fast, slow }
        func greet(_ person: Animal, loud: Bool) -> String {
            let message = person.speak(times: 1) // note
            return message
        }
        let pet = Animal(name: "a")
        let other: Animal = pet
        let mode = Mode.fast
        let result = greet(pet, loud: true)
        let callback = greet
        print(result, count + limit, [other])

        """

    @Test func swiftDeclarationsAndUses() {
        let p = Painter(Self.swift, language: "swift")
        expect(p, "limit", in: "let limit", .symbolVariable)
        expect(p, "limit", in: "count + limit", .symbolVariable)
        expect(p, "count", in: "var count", .symbolVariable)
        expect(p, "count", in: "count + limit", .symbolVariable)
        expect(p, "name", in: "var name", .symbolVariable)
        expect(p, "name", in: "{ name }", .symbolVariable)
        expect(p, "fast", in: "case fast, slow", .symbolVariable)
        expect(p, "slow", in: "case fast, slow", .symbolVariable)
        expect(p, "fast", in: "Mode.fast", .symbolVariable)
        expect(p, "message", in: "let message", .symbolVariable)
        expect(p, "message", in: "return message", .symbolVariable)
        expect(p, "person", in: "= person.speak", .symbolVariable)
        expect(p, "pet", in: "let pet", .symbolVariable)
        expect(p, "Animal", in: "= Animal(name:", .type)
        expect(p, "pet", in: "greet(pet,", .symbolVariable)
        expect(p, "other", in: "[other]", .symbolVariable)
        expect(p, "greet", in: "callback = greet", .symbolFunction)
        // Argument labels stay as they are (the function colour).
        expect(p, "name", in: "Animal(name:", .symbolFunction)
        expect(p, "loud", in: "pet, loud:", .symbolFunction)
    }

    @Test func swiftKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.swift, language: "swift")
        expect(p, "import", in: "import Foundation", .controlKeyword)
        expect(p, "Foundation", in: "import Foundation", .type)
        expect(p, "func", in: "func greet", .keyword)
        expect(p, "let", in: "let limit", .keyword)
        expect(p, "return", in: "return message", .controlKeyword)
        expect(p, "String", in: "var name: String", .type)
        expect(p, "a", in: "\"a\"", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "limit = 10", .number)
        expect(p, "print", in: "print(result", .builtin)
    }

    // MARK: Rust

    static let rust = """
        use std::collections::HashMap;
        mod helper;
        const LIMIT: i32 = 10;
        static MAX_COUNT: i32 = 3;
        struct Animal { name: String }
        impl Animal {
            fn speak(&self, times: i32) -> String { self.name.clone() } // note
        }
        fn main() {
            let pet = Animal { name: String::from("a") };
            let map: HashMap<String, Animal> = HashMap::new();
            println!("{}", LIMIT + MAX_COUNT + helper::value());
        }

        """

    @Test func rustDeclarationsAndUses() {
        let p = Painter(Self.rust, language: "rust")
        expect(p, "std", in: "use std::collections", .type)
        expect(p, "collections", in: "use std::collections", .type)
        expect(p, "HashMap", in: "collections::HashMap", .type)
        expect(p, "LIMIT", in: "const LIMIT", .constant)
        expect(p, "LIMIT", in: "LIMIT + MAX_COUNT", .constant)
        expect(p, "MAX_COUNT", in: "static MAX_COUNT", .constant)
        expect(p, "MAX_COUNT", in: "LIMIT + MAX_COUNT", .constant)
        expect(p, "name", in: "self.name", .symbolVariable)
        expect(p, "clone", in: "name.clone()", .symbolFunction)
        expect(p, "helper", in: "helper::value", .type)
        expect(p, "pet", in: "let pet", .symbolVariable)
        expect(p, "times", in: "times: i32", .parameter)
    }

    @Test func rustKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.rust, language: "rust")
        expect(p, "use", in: "use std", .keyword)
        expect(p, "fn", in: "fn main", .keyword)
        expect(p, "self", in: "self.name", .keyword)
        expect(p, "i32", in: "LIMIT: i32", .type)
        expect(p, "a", in: "\"a\"", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "= 10;", .number)
        expect(p, "println!", in: "println!", .builtin)
    }

    // MARK: JavaScript / TypeScript

    static let javascript = """
        import { Tool, makeTool } from "./helper.js";
        const LIMIT = 10;
        let count = 0;
        class Animal {
          constructor(name) { this.name = name; }
          speak(times) { return this.name.repeat(times); }
        }
        function greet(person, loud) {
          let message = "hi " + person; // note
          return loud ? message.toUpperCase() : message;
        }
        function shadow(greet) { return greet; }
        const pet = new Animal("a");
        pet.speak(LIMIT);
        const result = greet(pet.name, true);
        const callback = greet;
        const tool = new Tool();
        makeTool(tool, count);
        console.log(result, [count, callback], parseInt("1"));
        export { greet };

        """

    @Test func javascriptDeclarationsAndUses() {
        let p = Painter(Self.javascript, language: "javascript")
        expect(p, "Animal", in: "class Animal", .type)
        expect(p, "Animal", in: "new Animal(", .type)
        expect(p, "greet", in: "callback = greet", .symbolFunction)
        expect(p, "greet", in: "export { greet }", .symbolFunction)
        expect(p, "greet", in: "{ return greet; }", .symbolVariable)            // the parameter hides it
        expect(p, "Tool", in: "new Tool()", .type)
        expect(p, "Tool", in: "import { Tool", .symbolVariable)                 // imported, declared nowhere
        expect(p, "makeTool", in: "makeTool(tool", .symbolFunction)
        expect(p, "count", in: "let count", .symbolVariable)
        expect(p, "count", in: "makeTool(tool, count)", .symbolVariable)
        expect(p, "pet", in: "pet.speak(LIMIT)", .symbolVariable)
        expect(p, "LIMIT", in: "speak(LIMIT)", .constant)
        expect(p, "pet", in: "const pet", .constant)
    }

    static let typescript = """
        import { Tool, makeTool } from "./helper";
        interface Shape { size: number }
        type Id = string;
        enum Color { Red, Green }
        class Animal implements Shape {
          size = 1;
          constructor(public name: string) {}
        }
        function greet(person: Animal, id: Id): Shape {
          const message: string = person.name; // note
          return { size: message.length };
        }
        const pet: Animal = new Animal("a");
        const c = Color.Red;
        const result = greet(pet, "x");
        const callback = greet;
        makeTool(new Tool(), result, 42);

        """

    @Test(arguments: ["typescript", "typescriptreact"])
    func typescriptDeclarationsAndUses(_ language: String) {
        let p = Painter(Self.typescript, language: language)
        expect(p, "Color", in: "enum Color", .type)
        expect(p, "Color", in: "= Color.Red", .type)
        expect(p, "Red", in: "Color.Red;", .symbolVariable)
        expect(p, "Animal", in: "pet: Animal", .type)
        expect(p, "Animal", in: "new Animal(", .type)
        expect(p, "Animal", in: "person: Animal", .type)
        expect(p, "Id", in: "id: Id", .type)
        expect(p, "greet", in: "callback = greet", .symbolFunction)
        expect(p, "Tool", in: "new Tool()", .type)
        expect(p, "pet", in: "greet(pet", .symbolVariable)
        expect(p, "person", in: "= person.name", .symbolVariable)
    }

    @Test(arguments: ["javascript", "typescript"])
    func javascriptFamilyKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged(_ language: String) {
        let text = language == "javascript" ? Self.javascript : Self.typescript
        let p = Painter(text, language: language)
        expect(p, "const", in: "const result", .keyword)
        expect(p, "import", in: "import {", .controlKeyword)
        expect(p, "return", in: language == "javascript" ? "return loud" : "return {", .controlKeyword)
        expect(p, "helper", in: "\"./helper", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "new", in: "new Tool", .keyword)
        if language == "javascript" {
            expect(p, "10", in: "LIMIT = 10", .number)
            expect(p, "parseInt", in: "parseInt(", .builtin)
            expect(p, "console", in: "console.log", .symbolVariable)
            expect(p, "log", in: "console.log", .symbolFunction)
        } else {
            expect(p, "42", in: "result, 42", .number)
            expect(p, "string", in: "type Id = string", .type)
        }
    }

    // MARK: C++ / C# / Go

    static let cpp = """
        #include <vector>
        namespace app {
        class Animal {
        public:
            explicit Animal(std::string name) : name_(name) {}
            int speak(int times) const { return times; } // note
        private:
            std::string name_;
        };
        template <typename T, int N> T twice(T value) { return value + value + N; }
        template <class Item> struct Box { Item item; };
        }
        int main() {
            app::Animal* other = new app::Animal("b");
            app::Animal* third = new Animal("c");
            auto total = app::twice(other->speak(2));
            return total + 7;
        }

        """

    @Test func cppDeclarationsAndUses() {
        let p = Painter(Self.cpp, language: "cpp")
        expect(p, "T", in: "typename T,", .type)
        expect(p, "T", in: "> T twice", .type)
        expect(p, "T", in: "(T value)", .type)
        expect(p, "N", in: "+ N;", .symbolVariable)
        expect(p, "Item", in: "class Item>", .type)
        expect(p, "Item", in: "Item item;", .type)
        expect(p, "Animal", in: "new Animal(\"c\")", .type)
        expect(p, "Animal", in: "new app::Animal(", .type)
        expect(p, "Animal", in: "class Animal", .type)
        expect(p, "value", in: "return value", .symbolVariable)
        expect(p, "speak", in: "->speak(", .symbolFunction)
    }

    @Test func cppKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.cpp, language: "cpp")
        expect(p, "#include", in: "#include", .controlKeyword)
        expect(p, "vector", in: "<vector>", .string)
        expect(p, "int", in: "int main", .keyword)
        expect(p, "template", in: "template <typename", .keyword)
        expect(p, "new", in: "new Animal", .controlKeyword)
        expect(p, "return", in: "return total", .controlKeyword)
        expect(p, "std", in: "std::string name)", .type)
        expect(p, "note", in: "// note", .comment)
        expect(p, "7", in: "total + 7", .number)
    }

    static let csharp = """
        using System;
        namespace App {
            class Animal {
                public string Name { get; set; }
                public Animal(string name) { Name = name; }
            }
            static class Program {
                const int Limit = 10;
                static int Greet(Animal person, int loud) {
                    const string label = "x"; // note
                    return label.Length + Limit;
                }
                static void Main() {
                    Animal pet = new Animal("a");
                    var result = Greet(pet, 1) + Limit;
                    Console.WriteLine(result);
                }
            }
        }

        """

    @Test func csharpDeclarationsAndUses() {
        let p = Painter(Self.csharp, language: "csharp")
        expect(p, "Limit", in: "const int Limit", .constant)
        expect(p, "Limit", in: "label.Length + Limit", .constant)
        expect(p, "Limit", in: "1) + Limit", .constant)
        expect(p, "label", in: "string label", .constant)
        expect(p, "label", in: "return label", .constant)                   // also as an object
        expect(p, "Animal", in: "new Animal(", .type)
        expect(p, "Animal", in: "Animal pet", .type)
        expect(p, "pet", in: "Greet(pet", .symbolVariable)
        expect(p, "result", in: "WriteLine(result", .symbolVariable)
        expect(p, "Greet", in: "= Greet(", .symbolFunction)
    }

    @Test func csharpKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.csharp, language: "csharp")
        expect(p, "using", in: "using System", .controlKeyword)
        expect(p, "System", in: "using System", .type)
        expect(p, "class", in: "class Animal", .keyword)
        expect(p, "const", in: "const int Limit", .keyword)
        expect(p, "return", in: "return label", .controlKeyword)
        expect(p, "x", in: "\"x\"", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "Limit = 10", .number)
        expect(p, "WriteLine", in: "Console.WriteLine", .symbolFunction)
    }

    static let go = """
        package main
        import "fmt"
        const Limit = 10
        var count = 0
        type Celsius float64
        type Animal struct { Name string }
        func greet(person Animal, loud bool) string {
        	return person.Name // note
        }
        func main() {
        	pet := Animal{Name: "a"}
        	t := Celsius(3.5)
        	callback := greet
        	fmt.Println(greet(pet, true), t, callback, count+Limit, len("x"))
        }

        """

    @Test func goDeclarationsAndUses() {
        let p = Painter(Self.go, language: "go")
        expect(p, "Limit", in: "const Limit", .constant)
        expect(p, "Limit", in: "count+Limit", .constant)
        expect(p, "count", in: "var count", .symbolVariable)
        expect(p, "count", in: "count+Limit", .symbolVariable)
        expect(p, "Celsius", in: "type Celsius", .type)
        expect(p, "Celsius", in: "Celsius(3.5)", .type)
        expect(p, "Animal", in: "pet := Animal", .type)
        expect(p, "greet", in: "callback := greet", .symbolFunction)
        expect(p, "greet", in: "Println(greet(", .symbolFunction)
        expect(p, "pet", in: "greet(pet", .symbolVariable)
    }

    @Test func goKeywordsStringsCommentsNumbersAndBuiltinsAreUnchanged() {
        let p = Painter(Self.go, language: "go")
        expect(p, "package", in: "package main", .keyword)
        expect(p, "main", in: "package main", .type)
        expect(p, "func", in: "func main", .keyword)
        expect(p, "return", in: "return person", .controlKeyword)
        expect(p, "fmt", in: "\"fmt\"", .string)
        expect(p, "note", in: "// note", .comment)
        expect(p, "10", in: "Limit = 10", .number)
        expect(p, "string", in: "Name string", .type)
        expect(p, "len", in: "len(\"x\")", .builtin)
        expect(p, "true", in: "pet, true", .keyword)
    }

    // MARK: Unchanged languages

    /// Bash has no identifier policy of its own: nothing changes.
    @Test func bashIsUnchanged() {
        let p = Painter("LIMIT=10\ngreet() {\n  echo \"$LIMIT\"\n}\ngreet $count # note\n", language: "bash")
        expect(p, "LIMIT", in: "LIMIT=10", .symbolVariable)
        expect(p, "greet", in: "greet() {", .symbolFunction)
        expect(p, "echo", in: "echo", .symbolFunction)
        expect(p, "note", in: "# note", .comment)
        #expect(LanguageRegistry.definition(forIdentifier: "bash")?.identifierPolicy.classifiesWithoutTable == false)
    }
}
