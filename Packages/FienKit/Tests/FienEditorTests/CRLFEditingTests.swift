import Testing
import FienBuffer
@testable import FienEditor

/// Raw `\r\n` buffers (memory-mapped files, mixed endings) treat CRLF as one unit.
@MainActor @Suite struct CRLFEditingTests {
    let plain = LanguageRegistry.language(id: "plaintext")!

    @Test func leftAndRightSkipWholeCRLF() {
        let e = make("ab\r\n|cd")
        e.move(.left, extend: false)
        #expect(render(e) == "ab|\r\ncd")
        e.move(.right, extend: false)
        #expect(render(e) == "ab\r\n|cd")
        e.move(.wordLeft, extend: false)
        #expect(render(e) == "ab|\r\ncd")
    }

    @Test func deletesRemoveWholeCRLF() {
        let b = make("ab\r\n|cd")
        b.deleteBackward()
        #expect(render(b) == "ab|cd")
        let f = make("ab|\r\ncd")
        f.deleteForward()
        #expect(render(f) == "ab|cd")
        let s = make("ab\r\n|cd")
        s.deleteToLineStart()
        #expect(render(s) == "ab|cd")
        let k = make("ab|\r\ncd")
        k.deleteToLineEnd()
        #expect(render(k) == "ab|cd")
    }

    @Test func newlineUsesRawCRLF() {
        let e = make("ab|\r\ncd", plain)
        e.insertNewline()
        #expect(render(e) == "ab\r\n|\r\ncd")
        let last = make("ab\r\ncd|", plain)
        last.insertNewline()
        #expect(render(last) == "ab\r\ncd\r\n|")
        let brace = make("{|}\r\n")
        brace.insertNewline()
        #expect(render(brace) == "{\r\n    |\r\n}\r\n")
        // LF buffers are unchanged.
        let lf = make("ab|\ncd", plain)
        lf.insertNewline()
        #expect(render(lf) == "ab\n|\ncd")
    }
}
