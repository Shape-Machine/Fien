import Foundation
import Testing
@testable import FienGit

private func lines(_ n: ClosedRange<Int>) -> String { n.map { "line \($0)" }.joined(separator: "\n") }

@Suite struct LineDiffTests {
    @Test func identical() {
        #expect(LineDiff.diff(old: "a\nb\nc", new: "a\nb\nc").isEmpty)
        #expect(LineDiff.diff(old: "", new: "").isEmpty)
    }

    @Test func emptyFiles() {
        #expect(LineDiff.diff(old: "", new: "a\nb") == [GutterChange(kind: .added, lines: 0..<2)])
        #expect(LineDiff.diff(old: "a\nb", new: "") == [GutterChange(kind: .deleted, lines: 0..<0)])
    }

    @Test func insertAtStart() {
        #expect(LineDiff.diff(old: "a\nb", new: "x\ny\na\nb") == [GutterChange(kind: .added, lines: 0..<2)])
    }

    @Test func insertInMiddle() {
        #expect(LineDiff.diff(old: "a\nb\nc", new: "a\nx\nb\nc") == [GutterChange(kind: .added, lines: 1..<2)])
    }

    @Test func insertAtEnd() {
        #expect(LineDiff.diff(old: "a\nb", new: "a\nb\nc") == [GutterChange(kind: .added, lines: 2..<3)])
    }

    @Test func deleteLines() {
        #expect(LineDiff.diff(old: "a\nb\nc\nd", new: "a\nd") == [GutterChange(kind: .deleted, lines: 1..<1)])
        #expect(LineDiff.diff(old: "a\nb\nc", new: "b\nc") == [GutterChange(kind: .deleted, lines: 0..<0)])
        #expect(LineDiff.diff(old: "a\nb\nc", new: "a\nb") == [GutterChange(kind: .deleted, lines: 2..<2)])
    }

    @Test func modify() {
        #expect(LineDiff.diff(old: "a\nb\nc", new: "a\nB\nc") == [GutterChange(kind: .modified, lines: 1..<2)])
    }

    @Test func modifyLongerBlockSplitsIntoModifiedAndAdded() {
        #expect(LineDiff.diff(old: "a\nb\nc", new: "a\nB1\nB2\nB3\nc") == [
            GutterChange(kind: .modified, lines: 1..<2),
            GutterChange(kind: .added, lines: 2..<4),
        ])
    }

    @Test func modifyShorterBlockIsModified() {
        #expect(LineDiff.diff(old: "a\nb1\nb2\nb3\nc", new: "a\nB\nc") == [GutterChange(kind: .modified, lines: 1..<2)])
    }

    @Test func mixed() {
        let old = "1\n2\n3\n4\n5\n6\n7\n8\n9"
        let new = "0\n1\n2\nthree\n4\n6\n7\n8\n8.5\n9"
        #expect(LineDiff.diff(old: old, new: new) == [
            GutterChange(kind: .added, lines: 0..<1),
            GutterChange(kind: .modified, lines: 3..<4),
            GutterChange(kind: .deleted, lines: 5..<5),
            GutterChange(kind: .added, lines: 8..<9),
        ])
    }

    @Test func crlfTreatedLikeLF() {
        #expect(LineDiff.diff(old: "a\r\nb\r\nc", new: "a\nb\nc").isEmpty)
        #expect(LineDiff.diff(old: "a\r\nb\r\n", new: "a\nX\n") == [GutterChange(kind: .modified, lines: 1..<2)])
    }

    @Test func duplicateLines() {
        #expect(LineDiff.diff(old: "}\n}\n}", new: "}\n}\nfoo\n}") == [GutterChange(kind: .added, lines: 2..<3)])
    }

    @Test func substringAPI() {
        let old: [Substring] = ["a", "b"]
        let new: [Substring] = ["a", "c", "b"]
        #expect(LineDiff.diff(old: old, new: new) == [GutterChange(kind: .added, lines: 1..<2)])
    }

    /// Applying the hunks must reproduce `new` from `old` (randomised property check).
    @Test func randomEditsAreConsistent() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let old = (0..<Int.random(in: 0..<40, using: &rng)).map { _ in Substring(String(Int.random(in: 0..<6, using: &rng))) }
            var new = old
            for _ in 0..<Int.random(in: 0..<6, using: &rng) {
                switch Int.random(in: 0..<3, using: &rng) {
                case 0: new.insert(Substring("n\(Int.random(in: 0..<3, using: &rng))"), at: Int.random(in: 0...new.count, using: &rng))
                case 1: if !new.isEmpty { new.remove(at: Int.random(in: 0..<new.count, using: &rng)) }
                default: if !new.isEmpty { new[Int.random(in: 0..<new.count, using: &rng)] = "m" }
                }
            }
            let hunks = LineDiff.computeHunks(old: old, new: new)
            // Rebuild new from old + hunks.
            var rebuilt: [Substring] = []
            var oi = 0
            for h in hunks {
                #expect(h.old.lowerBound >= oi)
                rebuilt += old[oi..<h.old.lowerBound]
                rebuilt += new[h.new]
                oi = h.old.upperBound
            }
            rebuilt += old[oi...]
            #expect(rebuilt == new)
            // Unchanged regions must align in both texts.
            var delta = 0
            for h in hunks {
                #expect(h.new.lowerBound == h.old.lowerBound + delta)
                delta += h.new.count - h.old.count
            }
        }
    }

    @Test func pathologicalFallsBackCoarsely() {
        let old = (0..<6000).map { "a\($0)" }.joined(separator: "\n")
        let new = (0..<6000).map { "b\($0)" }.joined(separator: "\n")
        let d = LineDiff.diff(old: old, new: new)
        #expect(d == [GutterChange(kind: .modified, lines: 0..<6000)])
    }

    @Test func largeFilesAreFast() {
        let oldLines = (0..<20_000).map { "let value\($0) = compute(\($0 % 97)) // padding text here" }
        var newLines = oldLines
        newLines[100] = "changed"
        newLines.insert("inserted", at: 5000)
        newLines.remove(at: 12000)
        newLines[19_000] = "changed again"
        let old = oldLines.joined(separator: "\n"), new = newLines.joined(separator: "\n")
        let oldS = LineDiff.splitLines(old), newS = LineDiff.splitLines(new)
        _ = LineDiff.diff(old: oldS, new: newS) // warm up
        let clock = ContinuousClock()
        var result: [GutterChange] = []
        let elapsed = clock.measure { result = LineDiff.diff(old: oldS, new: newS) }
        #expect(result == [
            GutterChange(kind: .modified, lines: 100..<101),
            GutterChange(kind: .added, lines: 5000..<5001),
            GutterChange(kind: .deleted, lines: 12000..<12000),
            GutterChange(kind: .modified, lines: 19_000..<19_001),
        ])
        // Generous bound for debug builds; release is well under 5 ms.
        #expect(elapsed < .milliseconds(250), "took \(elapsed)")
        print("LineDiff 20k lines: \(elapsed)")
    }
}
