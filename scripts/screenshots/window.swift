// Screenshot helper. Usage: window <pid>
// Prints the window number of the process's largest window (for `screencapture -l`).
// It never activates the app, so keystrokes meant for other apps can't land in Fien, and it
// targets the PID, never the app name, so a copy of Fien the user is running is left alone.
import AppKit

guard CommandLine.arguments.count == 2, let pid = Int32(CommandLine.arguments[1]) else {
    FileHandle.standardError.write("usage: window <pid>\n".data(using: .utf8)!)
    exit(2)
}

// All windows, not just on-screen ones: Fien may open on another Space or behind a full-screen app.
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
let best = list
    .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    .max { a, b in
        func area(_ w: [String: Any]) -> Double {
            let r = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
            return (r["Width"] ?? 0) * (r["Height"] ?? 0)
        }
        return area(a) < area(b)
    }
guard let id = best?[kCGWindowNumber as String] as? Int else {
    FileHandle.standardError.write("no window for pid \(pid)\n".data(using: .utf8)!)
    exit(1)
}
print(id)
