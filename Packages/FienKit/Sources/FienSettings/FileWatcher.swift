import Foundation

/// Watches a single file for changes, including atomic "write temp + rename" saves used by most
/// editors. Watches the file's vnode for in-place writes and the parent directory for renames,
/// creations and deletions. The handler is called on the main queue, debounced.
public final class FileWatcher: @unchecked Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "fien.filewatcher")
    private let handler: @Sendable () -> Void
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var lastSignature: Signature?
    private var stopped = false

    private struct Signature: Equatable {
        var exists: Bool
        var modified: Date?
        var size: Int?
        var inode: Int?
    }

    public init(url: URL, handler: @escaping @Sendable () -> Void) {
        self.url = url
        self.handler = handler
        // Arm synchronously so no change between init and the first event is missed.
        lastSignature = signature()
        armDirectory()
        armFile()
    }

    deinit {
        fileSource?.cancel()
        dirSource?.cancel()
    }

    public func stop() {
        queue.async { [self] in
            stopped = true
            fileSource?.cancel(); fileSource = nil
            dirSource?.cancel(); dirSource = nil
            pending?.cancel()
        }
    }

    private func signature() -> Signature {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return Signature(
            exists: attrs != nil,
            modified: attrs?[.modificationDate] as? Date,
            size: (attrs?[.size] as? NSNumber)?.intValue,
            inode: (attrs?[.systemFileNumber] as? NSNumber)?.intValue
        )
    }

    private func armFile() {
        fileSource?.cancel()
        fileSource = nil
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke, .attrib], queue: queue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                // The file was replaced: re-open the new one shortly.
                self.armFile()
            }
            self.changed()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileSource = src
    }

    private func armDirectory() {
        let dir = url.deletingLastPathComponent()
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        src.setEventHandler { [weak self] in self?.changed() }
        src.setCancelHandler { close(fd) }
        src.resume()
        dirSource = src
    }

    private func changed() {
        guard !stopped else { return }
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            let sig = self.signature()
            // Re-arm if the inode changed (atomic replace) or the file re-appeared.
            if sig.inode != self.lastSignature?.inode || self.fileSource == nil { self.armFile() }
            guard sig != self.lastSignature else { return }
            self.lastSignature = sig
            let handler = self.handler
            DispatchQueue.main.async { handler() }
        }
        pending = item
        queue.asyncAfter(deadline: .now() + .milliseconds(60), execute: item)
    }
}
