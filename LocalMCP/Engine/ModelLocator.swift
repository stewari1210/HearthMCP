import CryptoKit
import Foundation

/// Locates user-supplied `.litertlm` model weights in `Documents/` (Finder File Sharing)
/// or via a security-scoped `Files` picker bookmark persisted in `UserDefaults`.
public enum ModelLocator {
    public struct LocatedModel: Equatable, Hashable, Sendable {
        public enum Source: String, Sendable {
            case documentsFolder = "Documents Folder"
            case filesBookmark = "Files Picker"
        }

        public let url: URL
        public let fileName: String
        public let sizeBytes: Int64
        public let source: Source
        public let isSecurityScoped: Bool

        public var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        }
    }

    private static let bookmarkKey = "hearthmcp.model.securityScopedBookmark"

    /// Discover all `.litertlm` files inside the app's `Documents/` directory.
    public static func discoverInDocuments() -> [LocatedModel] {
        guard let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: docsURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var models: [LocatedModel] = []
        for item in items where item.pathExtension.lowercased() == "litertlm" {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey])
            let size = Int64(values?.fileSize ?? 0)
            if size > 0 {
                models.append(
                    LocatedModel(
                        url: item,
                        fileName: item.lastPathComponent,
                        sizeBytes: size,
                        source: .documentsFolder,
                        isSecurityScoped: false
                    )
                )
            }
        }
        return models.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    /// Locate the active model: prefers security-scoped bookmark if valid, otherwise first `.litertlm` in `Documents/`.
    public static func locateActiveModel() -> LocatedModel? {
        if let bookmarked = resolveBookmarkedModel() {
            return bookmarked
        }
        return discoverInDocuments().first
    }

    /// Persist a user-picked `.litertlm` URL via security-scoped bookmark.
    public static func saveBookmark(for url: URL) throws -> LocatedModel {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let bookmarkData = try url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmarkData, forKey: bookmarkKey)

        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values?.fileSize ?? 0)
        return LocatedModel(
            url: url,
            fileName: url.lastPathComponent,
            sizeBytes: size,
            source: .filesBookmark,
            isSecurityScoped: true
        )
    }

    public static func clearBookmark() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
    }

    private static func resolveBookmarkedModel() -> LocatedModel? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else {
            return nil
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        if isStale, let refreshed = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values?.fileSize ?? 0)
        return LocatedModel(
            url: url,
            fileName: url.lastPathComponent,
            sizeBytes: size,
            source: .filesBookmark,
            isSecurityScoped: true
        )
    }

    /// Compute streaming SHA-256 (8 MB chunks) so multi-GB models never spike RAM.
    public static func sha256(of url: URL, isSecurityScoped: Bool = false) throws -> String {
        let accessed = isSecurityScoped ? url.startAccessingSecurityScopedResource() : false
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 8 * 1024 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
