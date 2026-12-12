import Foundation

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "All", videos = "Videos", images = "Images", apps = "Apps", files = "Files"

    var id: String { rawValue }

    func matches(_ category: FileCategory) -> Bool {
        switch self {
        case .all: return true
        case .videos: return category == .video
        case .images: return category == .image
        case .apps: return category == .app
        case .files: return category == .audio || category == .document || category == .other
        }
    }
}

struct DownloadItem: Identifiable, Codable, Hashable {
    var id: UUID
    var sourceURL: String
    var fileName: String
    var mimeType: String?
    var byteCount: Int64
    var category: FileCategory
    var createdAt: Date
    var tags: [String]
    var extractedText: String?
    var summary: String?

    var fileURL: URL { AppPaths.downloads.appendingPathComponent(fileName) }
    var fileExtension: String { (fileName as NSString).pathExtension.lowercased() }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file) }
}

@MainActor
final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()

    @Published private(set) var items: [DownloadItem] = []

    private init() {
        load()
    }

    func add(_ item: DownloadItem) {
        items.removeAll { $0.fileName == item.fileName }
        items.insert(item, at: 0)
        save()
    }

    func delete(_ item: DownloadItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        items.removeAll { $0.id == item.id }
        save()
    }

    func setTags(_ tags: [String], for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].tags = tags
        save()
    }

    func applyAnalysis(id: UUID, tags: [String], summary: String, text: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if !tags.isEmpty { items[index].tags = tags }
        if !summary.isEmpty { items[index].summary = summary }
        if !text.isEmpty { items[index].extractedText = String(text.prefix(4000)) }
        save()
    }

    func refresh() {
        items = items.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
        importOrphans()
        save()
    }

    private func load() {
        if let data = try? Data(contentsOf: AppPaths.history),
           let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = decoded.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
        }
        importOrphans()
    }

    /// Picks up files that were dropped into the Downloads folder through the Files app.
    private func importOrphans() {
        let known = Set(items.map { $0.fileName })
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .isDirectoryKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: AppPaths.downloads, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        var added = false
        for url in files where !known.contains(url.lastPathComponent) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { continue }
            items.append(DownloadItem(
                id: UUID(),
                sourceURL: "Files app",
                fileName: url.lastPathComponent,
                mimeType: nil,
                byteCount: Int64(values?.fileSize ?? 0),
                category: FileCategory.from(fileExtension: url.pathExtension, mime: nil),
                createdAt: values?.creationDate ?? Date(),
                tags: [],
                extractedText: nil,
                summary: nil
            ))
            added = true
        }
        if added {
            items.sort { $0.createdAt > $1.createdAt }
            save()
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: AppPaths.history, options: .atomic)
        } catch {
            print("LinkVault: failed to save history: \(error)")
        }
    }
}
