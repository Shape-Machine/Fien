import AppKit
import CoreGraphics
import Foundation

/// An sRGB color with straight (non-premultiplied) alpha. All components are in `0...1`.
public struct ThemeColor: Sendable, Hashable, Codable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = Self.clamp(r)
        self.g = Self.clamp(g)
        self.b = Self.clamp(b)
        self.a = Self.clamp(a)
    }

    /// Parses `#RGB`, `#RGBA`, `#RRGGBB` or `#RRGGBBAA` (the `#` is optional).
    /// Invalid input yields opaque magenta so mistakes are visible; use `parse(_:)` to detect errors.
    public init(hex: String) {
        self = Self.parse(hex) ?? ThemeColor(r: 1, g: 0, b: 1, a: 1)
    }

    /// Failable hex parser. Accepts `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, with or without `#`.
    public static func parse(_ string: String) -> ThemeColor? {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard [3, 4, 6, 8].contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        if s.count <= 4 { s = String(s.flatMap { [$0, $0] }) }
        guard let value = UInt64(s, radix: 16) else { return nil }
        let hasAlpha = s.count == 8
        let v = hasAlpha ? value : (value << 8) | 0xFF
        return ThemeColor(
            r: Double((v >> 24) & 0xFF) / 255,
            g: Double((v >> 16) & 0xFF) / 255,
            b: Double((v >> 8) & 0xFF) / 255,
            a: Double(v & 0xFF) / 255
        )
    }

    /// `#RRGGBB` or `#RRGGBBAA` (when not opaque), uppercase.
    public var hexString: String {
        func c(_ x: Double) -> String { String(format: "%02X", Int((x * 255).rounded())) }
        return "#" + c(r) + c(g) + c(b) + (a < 1 ? c(a) : "")
    }

    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    public var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }

    public func withAlpha(_ alpha: Double) -> ThemeColor {
        ThemeColor(r: r, g: g, b: b, a: alpha)
    }

    /// Source-over compositing of `self` on top of `background`.
    public func blended(over background: ThemeColor) -> ThemeColor {
        let outA = a + background.a * (1 - a)
        guard outA > 0 else { return ThemeColor(r: 0, g: 0, b: 0, a: 0) }
        func mix(_ s: Double, _ d: Double) -> Double { (s * a + d * background.a * (1 - a)) / outA }
        return ThemeColor(r: mix(r, background.r), g: mix(g, background.g), b: mix(b, background.b), a: outA)
    }

    /// WCAG relative luminance (0 = black, 1 = white), ignoring alpha.
    public var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    private static func clamp(_ x: Double) -> Double { min(1, max(0, x.isNaN ? 0 : x)) }
}
