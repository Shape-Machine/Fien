import AppKit
import CoreText

/// The installed font lists the Settings pickers show. Building them creates a font object per
/// face (hundreds of milliseconds on a typical Mac), so they are built once, off the main thread,
/// as soon as the Settings page is created.
enum FontLists {
    struct FontChoice: Hashable, Sendable {
        let postScriptName: String
        let displayName: String
    }

    struct Lists: Sendable {
        let fixedPitch: [FontChoice]
        let families: [String]
    }

    @MainActor private static var cached: Lists?
    @MainActor private static var building: Task<Lists, Never>?
    /// How many times the lists were built (for tests).
    @MainActor static var buildCount = 0

    /// The lists if they are ready.
    @MainActor static var ready: Lists? { cached }

    /// Starts building the lists in the background (no-op once started).
    @MainActor static func prewarm() {
        guard cached == nil, building == nil else { return }
        buildCount += 1
        building = Task.detached(priority: .userInitiated) { build() }
        Task { @MainActor in
            if let lists = await building?.value { cached = lists; building = nil }
        }
    }

    /// The lists, waiting for the background build if needed.
    @MainActor static func load() async -> Lists {
        if let cached { return cached }
        prewarm()
        let lists = await building?.value ?? build()
        cached = lists
        return lists
    }

    nonisolated static func build() -> Lists {
        let manager = NSFontManager.shared
        let names = manager.availableFontNames(with: .fixedPitchFontMask) ?? []
        var seen = Set<String>()
        var fixed: [FontChoice] = []
        for name in names where !name.hasPrefix(".") && seen.insert(name).inserted {
            let font = CTFontCreateWithName(name as CFString, 12, nil)
            let display = CTFontCopyDisplayName(font) as String
            fixed.append(FontChoice(postScriptName: name, displayName: display.isEmpty ? name : display))
        }
        fixed.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        let families = manager.availableFontFamilies.filter { !$0.hasPrefix(".") }
        return Lists(fixedPitch: fixed, families: families)
    }
}
