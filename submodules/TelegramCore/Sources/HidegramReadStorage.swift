import Foundation
import Darwin

// A single replaceable snapshot per installation and account. The optional thread is never
// folded into its parent. Wire IDs are integers, never untrusted Postbox PeerId decodes.
struct HidegramPosition: Codable, Equatable {
    struct Scope: Codable, Hashable {
        let namespace: Int32
        let peer: Int64
        let thread: Int64?
    }
    let scope: Scope
    let through: Int32

    var valid: Bool {
        guard (0...2).contains(scope.namespace), scope.peer > 0, scope.peer <= 0x00ff_ffff_ffff_ffff,
              through > 0, through < Int32.max - 1 else { return false }
        if let thread = scope.thread {
            // Topics use a cloud message id. Monoforums use a packed cloud peer.
            return scope.namespace == 2 && thread > 0 && thread < (1 << 59) && ((thread >> 32) & 7) <= 2
        }
        return true
    }
}

struct HidegramPositions {
    static let limit = 2048
    private(set) var values: [HidegramPosition.Scope: Int32] = [:]
    private(set) var order: [HidegramPosition.Scope] = []

    var rows: [HidegramPosition] {
        return order.compactMap { scope in values[scope].map { HidegramPosition(scope: scope, through: $0) } }
    }

    @discardableResult
    mutating func record(_ row: HidegramPosition) -> Bool {
        guard row.valid, row.through > (values[row.scope] ?? 0) else { return false }
        if values.updateValue(row.through, forKey: row.scope) != nil {
            order.removeAll { $0 == row.scope }
        }
        order.append(row.scope)
        if order.count > Self.limit { values.removeValue(forKey: order.removeFirst()) }
        return true
    }
}

struct HidegramSnapshot: Codable {
    let version: Int
    let account: String
    let device: UUID
    let rows: [HidegramPosition]

    static let maxBytes = 262144

    static func decode(_ bytes: Data, account: String, device: UUID) -> HidegramSnapshot? {
        guard bytes.count <= maxBytes, let file = try? JSONDecoder().decode(Self.self, from: bytes),
              file.version == 1, file.account == account, file.device == device,
              file.rows.count <= HidegramPositions.limit, file.rows.allSatisfy({ $0.valid }) else { return nil }
        return file
    }
}

enum HidegramFolder {
    enum Failure: Error { case unsafe, unavailable, tooMany, notCloud }
    static let manager = FileManager.default

    static func directory(_ url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey])
        guard url.isFileURL, info.isDirectory == true, info.isSymbolicLink != true, info.isAliasFile != true else {
            throw Failure.unsafe
        }
    }

    static func bookmark(_ url: URL) throws -> Data {
        #if os(macOS)
        if let scoped = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return scoped
        }
        #endif
        return try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        #if os(macOS)
        let scoped = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        if let url = scoped, !stale { return url }
        #endif
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw Failure.unavailable }
        return url
    }

    static func access<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #if os(iOS)
        guard scoped else { throw Failure.unavailable }
        #endif
        try directory(url)
        guard manager.isUbiquitousItem(at: url) else { throw Failure.notCloud }
        return try body()
    }

    private static func regular(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size <= HidegramSnapshot.maxBytes else { throw Failure.unsafe }
    }

    private static func read(_ url: URL) throws -> Data {
        try regular(url)
        var error: NSError?
        var bytes: Data?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { source in
            guard source.standardizedFileURL == url.standardizedFileURL else { return }
            let fd = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                  info.st_size <= HidegramSnapshot.maxBytes else { return }
            var buffer = Data(count: Int(info.st_size))
            let size = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if size == buffer.count { bytes = buffer }
        }
        guard error == nil, let bytes else { throw Failure.unavailable }
        return bytes
    }

    private static func write(_ bytes: Data, to url: URL) throws {
        guard bytes.count <= HidegramSnapshot.maxBytes else { throw Failure.unsafe }
        var error: NSError?
        var saved = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { target in
            guard target.standardizedFileURL == url.standardizedFileURL else { return }
            do {
                try directory(target.deletingLastPathComponent())
                if manager.fileExists(atPath: target.path) { try regular(target) }
                // Keep the temporary file inside the picker grant. Foundation's atomic write
                // can select a replacement directory outside a provider's security scope.
                let temp = target.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".tmp")
                try bytes.write(to: temp, options: .withoutOverwriting)
                guard Darwin.rename(temp.path, target.path) == 0 else {
                    try? manager.removeItem(at: temp)
                    return
                }
                saved = true
            } catch {}
        }
        guard error == nil, saved else { throw Failure.unavailable }
    }

    // The caller holds access to the selected folder for this whole operation.
    static func exchange(root: URL, local: HidegramSnapshot, merged: inout HidegramPositions) throws -> Bool {
        try directory(root)
        let folder = root.appendingPathComponent("Hidegram-Reads-v1-" + local.account, isDirectory: true)
        if !manager.fileExists(atPath: folder.path) {
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                guard manager.fileExists(atPath: folder.path) else { throw error }
            }
        }
        try directory(folder)
        guard let files = manager.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]) else {
            throw Failure.unavailable
        }
        var complete = true
        var own: [HidegramPosition]?
        var seen = 0
        var snapshots = 0
        for case let file as URL in files {
            seen += 1
            guard seen <= 128 else { throw Failure.tooMany }
            var name = file.lastPathComponent
            let placeholder = name.hasPrefix(".") && name.hasSuffix(".icloud")
            if placeholder { name = String(name.dropFirst().dropLast(7)) }
            guard name.hasSuffix(".json"), let device = UUID(uuidString: String(name.dropLast(5))),
                  name == device.uuidString + ".json" else { continue }
            snapshots += 1
            guard snapshots <= 16 else { throw Failure.tooMany }
            let url = folder.appendingPathComponent(name)
            // Reject aliases and links before asking a provider to download anything.
            var info = stat()
            guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
                if device == local.device { throw Failure.unsafe }
                complete = false
                continue
            }
            if placeholder || (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus == .notDownloaded {
                try? manager.startDownloadingUbiquitousItem(at: url)
                if device == local.device { throw Failure.unavailable }
                complete = false
                continue
            }
            guard let data = try? read(url), let snapshot = HidegramSnapshot.decode(data, account: local.account, device: device) else {
                if device == local.device { throw Failure.unsafe }
                complete = false
                continue
            }
            if device == local.device {
                own = snapshot.rows
            }
            for row in snapshot.rows { merged.record(row) }
        }
        if !local.rows.isEmpty && own != local.rows {
            guard own != nil || snapshots < 16 else { throw Failure.tooMany }
            // A crash can leave the file newer than the local preferences. Avoid
            // rolling back any positions from this installation on its next write.
            var outgoing = HidegramPositions()
            let captured = Set(local.rows.map { $0.scope })
            for row in own ?? [] where row.scope.namespace != 2 || captured.contains(row.scope) { outgoing.record(row) }
            for row in local.rows { outgoing.record(row) }
            if outgoing.rows != own {
                let snapshot = HidegramSnapshot(version: 1, account: local.account, device: local.device, rows: outgoing.rows)
                try write(JSONEncoder().encode(snapshot), to: folder.appendingPathComponent(local.device.uuidString + ".json"))
            }
        }
        return complete
    }
}
