import Foundation

/// What the Markdown preview does with a navigation. The page itself is loaded once; after that
/// nothing navigates it (so raw HTML can't swap in another page with a meta refresh or a script),
/// and clicked links leave the preview only when they are safe to hand to the system.
public enum PreviewLinkPolicy: Equatable, Sendable {
    /// Let the web view load it (the first load, or a jump within the page).
    case allow
    /// Ignore it.
    case cancel
    /// Open in the default browser or mail app.
    case openExternally
    /// Show the file in Finder (never open or run it).
    case reveal

    public static func decide(url: URL?, pageURL: URL?, isLinkClick: Bool, isFirstLoad: Bool) -> PreviewLinkPolicy {
        if isFirstLoad { return .allow }
        guard let url else { return .cancel }
        // A fragment link on the same page (#heading).
        if url.fragment != nil, let page = pageURL, strip(url) == strip(page) { return .allow }
        guard isLinkClick else { return .cancel }
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto": return .openExternally
        case "file": return .reveal
        default: return .cancel
        }
    }

    private static func strip(_ u: URL) -> String {
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        c?.fragment = nil
        return c?.string ?? u.absoluteString
    }
}
