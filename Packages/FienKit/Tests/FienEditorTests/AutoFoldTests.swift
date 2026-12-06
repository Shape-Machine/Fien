import Testing
import FienBuffer
@testable import FienEditor

@MainActor
@Suite struct AutoFoldTests {
    func lang(_ id: String) -> Language { LanguageRegistry.language(id: id)! }
    func editor(_ text: String, _ id: String) -> Editor { make(text, lang(id)) }

    // MARK: Imports

    @Test func swiftImportsAfterHeaderComment() {
        let e = editor("// Copyright\n// Licence\n\nimport Foundation\nimport AppKit\n@testable import Fien\n\nstruct A {}\n", "swift")
        #expect(e.importBlock(language: lang("swift")) == Fold(header: 3, end: 5))
    }

    @Test func singleImportIsNotFolded() {
        let e = editor("import Foundation\n\nstruct A {}\n", "swift")
        #expect(e.importBlock(language: lang("swift")) == nil)
    }

    @Test func blankAndCommentLinesInsideTheBlockAreKept() {
        let e = editor("import os\n\n# third party\nimport requests\nfrom x import (\n    a,\n    b,\n)\n\ndef f():\n    pass\n", "python")
        #expect(e.importBlock(language: lang("python")) == Fold(header: 0, end: 7))
    }

    @Test func pythonBackslashContinuation() {
        let e = editor("from a import b, \\\n    c\nimport d\nx = 1\n", "python")
        #expect(e.importBlock(language: lang("python")) == Fold(header: 0, end: 2))
    }

    @Test func goImportGroupAfterPackage() {
        let e = editor("package main\n\nimport (\n\t\"fmt\"\n\t\"os\"\n)\n\nfunc main() {}\n", "go")
        #expect(e.importBlock(language: lang("go")) == Fold(header: 2, end: 5))
    }

    @Test func typescriptMultiLineImportWithBracesInStrings() {
        let e = editor("import {\n  a,\n  b,\n} from \"./x\";\nimport y from \"{weird}\";\n\nexport const z = 1;\n", "typescript")
        #expect(e.importBlock(language: lang("typescript")) == Fold(header: 0, end: 4))
    }

    @Test func rustNestedUse() {
        let e = editor("use std::{\n    io,\n    fs::{File, read},\n};\nuse crate::x;\n\nfn main() {}\n", "rust")
        #expect(e.importBlock(language: lang("rust")) == Fold(header: 0, end: 4))
    }

    @Test func cIncludesAfterPragma() {
        let e = editor("#pragma once\n#include <stdio.h>\n#include \"x.h\"\n\nint main(void);\n", "c")
        #expect(e.importBlock(language: lang("c")) == Fold(header: 1, end: 2))
    }

    @Test func languagesWithoutImportsFoldNothing() {
        let e = editor("a: 1\nb: 2\n", "yaml")
        #expect(e.importBlock(language: lang("yaml")) == nil)
    }

    // MARK: Comments

    @Test func headerCommentAfterShebangAndLongCommentsElsewhere() {
        let text = "#!/usr/bin/env python3\n# Licence line 1\n# Licence line 2\nimport os\n# short\nx = 1\n# a\n# b\n# c\n# d\ny = 2\n"
        let e = editor(text, "python")
        #expect(e.commentFolds(language: lang("python")) == [Fold(header: 1, end: 2), Fold(header: 6, end: 9)])
    }

    @Test func blockCommentHeaderAndShortDocCommentsStayOpen() {
        let text = "/*\n * Copyright\n * MIT\n */\nimport A\n/// Short doc.\n/// Two lines.\nfunc f() {}\n"
        let e = editor(text, "swift")
        #expect(e.commentFolds(language: lang("swift")) == [Fold(header: 0, end: 3)])
    }

    @Test func pythonModuleDocstringIsTheHeader() {
        let e = editor("\"\"\"Module docs.\n\nMore.\n\"\"\"\nimport os\n", "python")
        #expect(e.commentFolds(language: lang("python")) == [Fold(header: 0, end: 3)])
    }

    // MARK: Levels and applying

    @Test func levelFoldsMatchFoldAll() {
        let text = "struct A {\n    func f() {\n        x()\n    }\n    func g() {\n        y()\n    }\n}\n"
        let e = editor(text, "swift")
        #expect(e.levelFolds(level: 2) == [Fold(header: 1, end: 3), Fold(header: 4, end: 6)])
        #expect(e.levelFolds(level: 1) == [Fold(header: 0, end: 7)])
        e.foldAll(level: 2)
        #expect(e.display.folds == [Fold(header: 1, end: 3), Fold(header: 4, end: 6)])
    }

    @Test func applyCombinesRulesAndNeverHidesTheCaret() {
        // Caret on line 6 (inside g's body): the level-2 fold around it must stay open.
        let text = "import A\nimport B\nstruct S {\n    func f() {\n        x()\n    }\n    func g() {\n        |y()\n    }\n}\n"
        let e = editor(text, "swift")
        e.applyAutoFold(AutoFold(imports: true, level: 2), language: lang("swift"))
        #expect(e.display.folds.contains(Fold(header: 0, end: 1)))
        #expect(e.display.folds.contains(Fold(header: 3, end: 5)))
        #expect(!e.display.folds.contains(Fold(header: 6, end: 8)))
        #expect(!e.display.isHidden(e.buffer.line(at: e.selections.primary.head)))
    }

    @Test func emptyRuleDoesNothing() {
        let e = editor("import A\nimport B\n", "swift")
        e.applyAutoFold(AutoFold(), language: lang("swift"))
        #expect(e.display.folds.isEmpty)
    }

    @Test func restoreSkipsInvalidRanges() {
        let e = editor("a\nb\nc\nd\n", "plaintext")
        e.restoreFolds([Fold(header: 0, end: 1), Fold(header: 2, end: 99), Fold(header: 3, end: 3)])
        #expect(e.display.folds == [Fold(header: 0, end: 1)])
    }
}
