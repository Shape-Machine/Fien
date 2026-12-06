import SwiftUI

/// Semantic text styles in the interface font, so views that would use `.caption`, `.callout`,
/// `.title3`… follow the user's `ui_font_family` / `ui_font_size` instead of the system font.
public extension InterfaceFont {
    /// The macOS point size and default weight of `style` at the default 13pt interface font.
    nonisolated static func designMetrics(for style: Font.TextStyle) -> (size: CGFloat, weight: Font.Weight) {
        switch style {
        case .largeTitle: (26, .regular)
        case .title: (22, .regular)
        case .title2: (17, .regular)
        case .title3: (15, .regular)
        case .headline: (13, .bold)
        case .subheadline: (11, .regular)
        case .body: (13, .regular)
        case .callout: (12, .regular)
        case .footnote: (10, .regular)
        case .caption: (10, .regular)
        case .caption2: (10, .regular)
        @unknown default: (13, .regular)
        }
    }
}

public extension Font {
    /// The interface font at the size of `style` (scaled by the interface font size).
    /// `weight` nil uses the style's own weight (bold for `.headline`).
    @MainActor static func ui(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> Font {
        let m = InterfaceFont.designMetrics(for: style)
        return InterfaceFont.shared.font(m.size, weight: weight ?? m.weight)
    }

    /// A monospaced system font at `designSize`, scaled with the interface font size
    /// (for key chords and similar inline code in interface text).
    @MainActor static func uiMonospaced(_ designSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: designSize * InterfaceFont.shared.scale, weight: weight, design: .monospaced)
    }
}

/// Makes the interface font (`ui_font_family` / `ui_font_size`) the default font of everything
/// inside; views with their own `.font(.ui(…))` keep theirs. It reads the observable
/// `InterfaceFont`, so a font change re-renders the content in place: no view, hosting view or
/// window is rebuilt. Apply it at the root of each hosting view (hosting views don't inherit
/// the environment of the view that made them).
public struct InterfaceFontScope<Content: View>: View {
    let content: Content

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        content.font(.ui(.body))
    }
}

public extension View {
    /// Applies the interface font as the default font (see `InterfaceFontScope`).
    func interfaceFont() -> some View { InterfaceFontScope { self } }
}
