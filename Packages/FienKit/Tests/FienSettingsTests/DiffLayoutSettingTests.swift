import Foundation
import Testing
@testable import FienSettings

@Suite struct DiffLayoutSettingTests {
    @Test func defaultsToSideBySide() {
        #expect(Settings().diffLayout == .sideBySide)
        #expect(Settings().jsonValue(forKey: "diff_layout") == .string("side_by_side"))
    }

    @Test func decodesKnownValuesAndIgnoresOthers() {
        #expect(Settings(json: ["diff_layout": .string("unified")]).diffLayout == .unified)
        #expect(Settings(json: ["diff_layout": .string("Side_By_Side")]).diffLayout == .sideBySide)
        #expect(Settings(json: ["diff_layout": .string("diagonal")]).diffLayout == .sideBySide)
        #expect(Settings(json: ["diff_layout": .bool(true)]).diffLayout == .sideBySide)
    }

    @Test func roundTripsThroughTheKeyPath() {
        #expect(Settings.jsonKey(for: \Settings.diffLayout) == "diff_layout")
        var s = Settings()
        s.diffLayout = .unified
        #expect(s.jsonValue(forKey: "diff_layout") == .string("unified"))
    }
}
