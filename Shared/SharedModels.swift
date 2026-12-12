import Foundation
import UniformTypeIdentifiers

let kUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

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

enum DownloadError: LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case noFile
    case photosDenied
    case noPublicMedia
    case emptyFile
    case tooSmall(Int64)
    case webPageInsteadOfFile

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a valid link."
        case .httpStatus(let code):
            if code == 401 || code == 403 {
                return "The site refused access (HTTP \(code)). The file may be private, expired or protected."
            }
            return "The server returned HTTP \(code)."
        case .noFile:
            return "The download finished without a file."
        case .photosDenied:
            return "Photos access was denied. Turn it on in Settings > LinkVault AI > Photos."
        case .emptyFile:
            return "The download was empty. The link may have expired — try sharing it again."
        case .tooSmall(let bytes):
            return "The server sent only \(bytes) bytes, not a real video, photo or file. The post may be private or the link expired."
        case .webPageInsteadOfFile:
            return "This link returned a web page instead of a downloadable file (often a sign-in wall, a bot check or an error page), so nothing was saved."
        case .noPublicMedia:
            return "No public video, photo or file was found at that link. Private, sign-in-only or protected media can't be downloaded."
        }
    }
}

enum FileNaming {
    static func sanitize(_ name: String) -> String {
        let decoded = name.removingPercentEncoding ?? name
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        var cleaned = decoded.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 120 {
            let ext = (cleaned as NSString).pathExtension
            let base = String((cleaned as NSString).deletingPathExtension.prefix(100))
            cleaned = ext.isEmpty ? base : base + "." + ext
        }
        return cleaned.isEmpty ? "download" : cleaned
    }

    static func fileName(suggested: String?, url: URL, mime: String?) -> String {
        var name = suggested ?? ""
        if name.isEmpty || name.hasPrefix("Unknown") { name = url.lastPathComponent }
        if name.isEmpty || name == "/" { name = url.host ?? "download" }
        name = sanitize(name)
        let ext = (name as NSString).pathExtension
        if ext.isEmpty || ext.count > 5, let mime, let preferred = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += "." + preferred
        }
        return name
    }

    static func uniqueDestination(for name: String) -> URL {
        let dir = AppPaths.downloads
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)")
            counter += 1
        }
        return candidate
    }
}


enum LinkDetector {
    static func firstLink(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }
}
