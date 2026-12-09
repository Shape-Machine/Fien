import Testing
import AppKit
@testable import FienTerminal

@MainActor
@Suite struct HeldTerminalTests {
    @Test func exitMessageNamesAFailingStatus() {
        #expect(TerminalSession.exitMessage(status: 0) == "Shell exited. Press Return to restart.")
        #expect(TerminalSession.exitMessage(status: nil) == "Shell exited. Press Return to restart.")
        #expect(TerminalSession.exitMessage(status: 3) == "Shell exited with status 3. Press Return to restart.")
    }

    /// Waits up to 5 s for `condition`.
    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func aHeldSessionIgnoresInputAndRestartsOnReturn() async {
        let t = TerminalSession(shell: "/usr/bin/true", workingDirectory: nil)
        var exits = 0
        t.onExit = { status in exits += 1; t.holdAfterExit(status: status) }
        t.start()
        await wait { t.holding }
        #expect(t.holding)
        #expect(!t.isRunning)
        #expect(t.bufferText.contains("Shell exited. Press Return to restart."))

        t.view.send(source: t.view, data: ArraySlice("ls".utf8))
        #expect(t.holding)

        await wait { !(t.view.process?.windingDown ?? false) }
        t.view.send(source: t.view, data: [13])
        #expect(!t.holding)
        #expect(t.isRunning)
        await wait { exits == 2 }
        #expect(exits == 2)
        t.onExit = nil
        t.terminate()
    }
}
