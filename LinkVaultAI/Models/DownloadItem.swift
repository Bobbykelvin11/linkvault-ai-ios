import Foundation

enum FileCategory: String, Codable, CaseIterable, Identifiable {
    case video, image, app, audio, document, other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .video: return "Video"
        case .image: return "Image"
        case .app: return "App"
        case .audio: return "Audio"
        case .document: return "Document"
        case .other: return "File"
        }
    }

    var icon: String {
        switch self {
        case .video: return "film"
        case .image: return "photo"
        case .app: return "app.badge"
        case .audio: return "waveform"
        case .document: return "doc.richtext"
        case .other: return "doc"
        }
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi", "3gp", "flv", "wmv"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff", "svg", "avif"]
    static let appExtensions: Set<String> = ["ipa", "apk", "xapk", "apks", "aab", "dmg", "exe", "msi", "deb"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff"]
    static let documentExtensions: Set<String> = ["pdf", "zip", "rar", "7z", "tar", "gz", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "json", "epub", "md", "rtf", "srt", "vtt"]

    /// Extensions worth scanning for inside raw page source.
    static var scanExtensions: [String] {
        let set = videoExtensions.union(imageExtensions).union(appExtensions).union(audioExtensions).union(["pdf", "zip", "epub"]).subtracting(["svg"])
        return set.sorted { $0.count > $1.count }
    }

    static func from(fileExtension ext: String, mime: String?) -> FileCategory {
        let e = ext.lowercased()
        if videoExtensions.contains(e) { return .video }
        if imageExtensions.contains(e) { return .image }
        if appExtensions.contains(e) { return .app }
        if audioExtensions.contains(e) { return .audio }
        if documentExtensions.contains(e) { return .document }
        if let m = mime?.lowercased() {
            if m.hasPrefix("video/") { return .video }
            if m.hasPrefix("image/") { return .image }
            if m.hasPrefix("audio/") { return .audio }
            if m.contains("android.package-archive") || m.contains("itunes.ipa") { return .app }
            if m.hasPrefix("text/") || m.contains("pdf") || m.contains("zip") || m.contains("json") || m.contains("msword") || m.contains("officedocument") { return .document }
        }
        return .other
    }
}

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

enum AppPaths {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Visible in the Files app under On My iPhone > LinkVault AI > Downloads.
    static var downloads: URL {
        let dir = documents.appendingPathComponent("Downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var history: URL { documents.appendingPathComponent(".linkvault-history.json") }
}

@MainActor
final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()

    @Published private(set) var items: [DownloadItem] = []

    private init() {
        load()
    }

    func add(_ item: DownloadItem) {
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
