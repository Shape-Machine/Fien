import AppKit
import ImageIO

/// Where an image reference points. Only local files are ever read: remote references render
/// as a placeholder (no network loads from the editor).
enum MDImageSource: Hashable, Sendable {
    case file(URL)
    case remote(String)
    case unresolved(String)

    /// Resolves `src` (as written in `![alt](src)`) against the document's folder.
    static func resolve(_ raw: String, documentDirectory: URL?) -> MDImageSource {
        let src = raw.trimmingCharacters(in: .whitespaces)
        let lower = src.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") || lower.hasPrefix("data:") || lower.hasPrefix("ftp:") {
            return .remote(src)
        }
        if lower.hasPrefix("file://") {
            guard let u = URL(string: src), u.isFileURL else { return .unresolved(src) }
            return .file(u.standardizedFileURL)
        }
        // Any other scheme ("mailto:", "x-app:") is not a local path.
        if let colon = src.firstIndex(of: ":"), colon > src.startIndex, src[..<colon].allSatisfy({ $0.isLetter }), src[..<colon].count > 1 {
            return .unresolved(src)
        }
        let path = src.removingPercentEncoding ?? src
        guard !path.isEmpty else { return .unresolved(src) }
        if path.hasPrefix("/") { return .file(URL(fileURLWithPath: path).standardizedFileURL) }
        if path.hasPrefix("~/") { return .file(URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL) }
        guard let dir = documentDirectory else { return .unresolved(src) }
        return .file(dir.appendingPathComponent(path).standardizedFileURL)
    }
}

/// Image size scaled to fit `maxWidth` and `maxHeight`, keeping the aspect ratio (never upscaled).
func mdFitImageSize(_ size: CGSize, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
    guard size.width > 0, size.height > 0 else { return .zero }
    let s = min(1, maxWidth / size.width, maxHeight / size.height)
    return CGSize(width: max(1, floor(size.width * s)), height: max(1, floor(size.height * s)))
}

/// Loads local images for the live preview: sizes synchronously from the file header (cheap,
/// needed for row heights), pixels asynchronously.
@MainActor
final class MarkdownImageStore {
    enum Entry {
        /// Unreadable when last tried (retried after a while: the file may appear).
        case missing(Date)
        case sized(CGSize)
        case loaded(CGImage, CGSize)
    }
    private var entries: [URL: Entry] = [:]
    private var loading: Set<URL> = []
    /// Bumped whenever an entry changes (row heights / drawing depend on it).
    private(set) var generation = 0
    var onChange: (() -> Void)?
    nonisolated static let maxFileBytes = 64 << 20

    /// Point size of the image at `url`, or nil when it can't be read.
    func size(of url: URL) -> CGSize? {
        if let e = entries[url] {
            switch e {
            case .missing(let t): if Date().timeIntervalSince(t) < 3 { return nil }
            case .sized(let s), .loaded(_, let s): return s
            }
        }
        let s = Self.readSize(url)
        entries[url] = s.map { .sized($0) } ?? .missing(Date())
        return s
    }

    /// The decoded image, starting a background load on first request.
    func image(at url: URL) -> CGImage? {
        if case .loaded(let img, _)? = entries[url] { return img }
        guard size(of: url) != nil, !loading.contains(url) else { return nil }
        loading.insert(url)
        // Decode off the main actor; apply the result back on it.
        Task { [weak self] in
            let img = await Task.detached(priority: .userInitiated) {
                Self.decode(url).map(SendableImage.init)
            }.value
            guard let self else { return }
            self.loading.remove(url)
            if let img = img?.image {
                let s = self.size(of: url) ?? CGSize(width: img.width, height: img.height)
                self.entries[url] = .loaded(img, s)
            } else {
                self.entries[url] = .missing(Date())
            }
            self.generation += 1
            self.onChange?()
        }
        return nil
    }

    func invalidateAll() {
        entries.removeAll()
        generation += 1
    }

    nonisolated static func readSize(_ url: URL) -> CGSize? {
        guard url.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) != .typeDirectory,
              let size = attrs[.size] as? Int, size > 0, size <= maxFileBytes,
              let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        // Retina images (@2x / 144 dpi) report pixels: use their point size.
        var scale = 1.0
        if let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, dpi > 72 { scale = dpi / 72 }
        else if url.deletingPathExtension().lastPathComponent.hasSuffix("@2x") { scale = 2 }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let rotated = orientation >= 5 && orientation <= 8
        return rotated ? CGSize(width: h / scale, height: w / scale) : CGSize(width: w / scale, height: h / scale)
    }

    nonisolated static func decode(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Thumbnail API applies EXIF orientation and caps memory for huge images.
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

private struct SendableImage: @unchecked Sendable { let image: CGImage }
