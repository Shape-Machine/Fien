import Foundation

/// The colors of the window chrome (sidebar, tab strip, tabs, panels, borders) for a theme.
/// Themes that define VS Code workbench colors (such as the built-in GitHub themes) use them;
/// others get shades derived from the editor background.
public struct InterfacePalette: Sendable, Equatable {
    public var sidebar: ThemeColor
    public var sidebarForeground: ThemeColor
    public var tabBar: ThemeColor
    public var activeTab: ThemeColor
    public var activeTabForeground: ThemeColor
    public var inactiveTabForeground: ThemeColor
    public var panel: ThemeColor
    public var border: ThemeColor
    public var selection: ThemeColor
    public var secondary: ThemeColor

    public init(_ t: Theme) {
        let w = t.workbench
        let derivedBar = t.background.mixed(with: ThemeColor(r: 0, g: 0, b: 0), fraction: t.isDark ? 0.25 : 0.06)
        let derivedBorder = t.isDark ? ThemeColor(r: 1, g: 1, b: 1, a: 0.08) : ThemeColor(r: 0, g: 0, b: 0, a: 0.1)
        tabBar = w[.tabBarBackground] ?? derivedBar
        sidebar = w[.sidebarBackground] ?? tabBar
        sidebarForeground = w[.sidebarForeground] ?? t.foreground
        activeTab = w[.activeTabBackground] ?? t.background
        activeTabForeground = w[.activeTabForeground] ?? t.foreground
        inactiveTabForeground = w[.inactiveTabForeground] ?? t.gutterForeground
        panel = w[.panelBackground] ?? tabBar
        border = w[.tabBorder] ?? w[.border] ?? derivedBorder
        selection = w[.listActiveSelectionBackground] ?? w[.listInactiveSelectionBackground] ?? t.selection
        secondary = w[.descriptionForeground] ?? t.gutterForeground
    }
}

extension ThemeColor {
    /// This color blended toward `other` by `fraction` (0 = self, 1 = other), keeping this alpha.
    public func mixed(with other: ThemeColor, fraction f: Double) -> ThemeColor {
        ThemeColor(r: r + (other.r - r) * f, g: g + (other.g - g) * f, b: b + (other.b - b) * f, a: a)
    }
}
