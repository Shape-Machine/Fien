import AppKit
import Observation
import SwiftUI

/// The interface font (sidebar, tabs, palette, status, find bar), set from the
/// `ui_font_family` / `ui_font_size` settings. Views that read it redraw when it changes.
@MainActor @Observable
public final class InterfaceFont {
    public static let shared = InterfaceFont()

    /// The size interface sizes are designed at; `size / baseSize` scales every interface font.
    public static let baseSize: Double = 13

    /// A font family name; "" means the system font.
    public private(set) var family = ""
    public private(set) var size: Double = InterfaceFont.baseSize
    @ObservationIgnored private var cache: [String: NSFont] = [:]

    /// NSFontManager weights: 5 regular, 6 medium, 8 semibold, 9 bold, 3 light.
    static func managerWeight(_ weight: NSFont.Weight) -> Int {
        let w = weight.rawValue
        if w < NSFont.Weight.thin.rawValue { return 1 }
        if w < NSFont.Weight.light.rawValue { return 2 }
        if w < NSFont.Weight.regular.rawValue { return 3 }
        if w < NSFont.Weight.medium.rawValue { return 5 }
        if w < NSFont.Weight.semibold.rawValue { return 6 }
        if w < NSFont.Weight.bold.rawValue { return 8 }
        if w < NSFont.Weight.heavy.rawValue { return 9 }
        return 11
    }

    public func update(family: String, size: Double) {
        var f = family.trimmingCharacters(in: .whitespaces)
        // Unknown fonts fall back to the system font. Accept family names and PostScript names.
        if !f.isEmpty, !NSFontManager.shared.availableFontFamilies.contains(f) {
            f = NSFont(name: f, size: 12)?.familyName ?? ""
        }
        let s = min(max(size, 9), 24)
        if f != self.family || s != self.size { cache = [:] }
        if f != self.family { self.family = f }
        if s != self.size { self.size = s }
    }

    public var scale: CGFloat { CGFloat(size / Self.baseSize) }

    /// `designSize` is the size at the default 13pt interface font.
    public func font(_ designSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        let s = designSize * scale
        guard !family.isEmpty else { return .system(size: s, weight: weight) }
        // Resolve through AppKit: SwiftUI's Font.custom misses many family names (e.g. Nerd Fonts).
        return Font(nsFont(designSize, weight: Self.nsWeight(weight)) as CTFont)
    }

    static func nsWeight(_ w: Font.Weight) -> NSFont.Weight {
        switch w {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }

    public func nsFont(_ designSize: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let s = designSize * scale
        guard !family.isEmpty else { return .systemFont(ofSize: s, weight: weight) }
        let key = "\(s)|\(weight.rawValue)"
        if let f = cache[key] { return f }
        // Pick the family member closest to the weight (by the font manager's 0–15 scale).
        let target = Self.managerWeight(weight)
        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        let upright = members.filter { (($0[3] as? NSNumber)?.uintValue ?? 0) & NSFontTraitMask.italicFontMask.rawValue == 0 }
        let best = (upright.isEmpty ? members : upright).min { a, b in
            abs(((a[2] as? NSNumber)?.intValue ?? 5) - target) < abs(((b[2] as? NSNumber)?.intValue ?? 5) - target)
        }
        let f = (best?[0] as? String).flatMap { NSFont(name: $0, size: s) } ?? .systemFont(ofSize: s, weight: weight)
        cache[key] = f
        return f
    }
}

public extension Font {
    /// The interface font at `designSize` (the size it would be with the default 13pt interface font).
    @MainActor static func ui(_ designSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        InterfaceFont.shared.font(designSize, weight: weight)
    }
}
