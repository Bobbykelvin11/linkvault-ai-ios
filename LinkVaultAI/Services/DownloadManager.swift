import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

let kUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

struct ActiveDownload: Identifiable {
    let id: UUID
    let url: URL
    var fileName: String
    var received: Int64 = 0
    var expected: Int64 = 0

    var fraction: Double { expected > 0 ? min(1, Double(received) / Double(expected)) : 0 }

    var progressText: String {
        let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        guard expected > 0 else { return got + " received" }
        let total = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
        return "\(got) of \(total) (\(Int(fraction * 100))%)"
    }
}

struct ExtractedMedia: Identifiable, Hashable {
    let url: URL
    let category: FileCategory
    let source: String

    var id: String { url.absoluteString }

    var displayName: String {
        let name = url.lastPathComponent
        if name.isEmpty || name == "/" { return url.host ?? "file" }
        return name.removingPercentEncoding ?? name
    }
}

struct PageScan {
    let pageURL: URL
    let title: String?
    let media: [ExtractedMedia]
}

enum InspectResult {
    case directFile(URL)
    case page(PageScan)
}

enum DownloadError: LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case noFile
    case photosDenied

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
        }
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published var active: [ActiveDownload] = []
    @Published var lastMessage: String?

    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var observers: [UUID: NSKeyValueObservation] = [:]

    nonisolated static func normalizedURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let found = OnDeviceAI.firstLink(in: trimmed) { return found }
        let candidate = trimmed.lowercased().hasPrefix("http") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), url.host != nil else { return nil }
        return url
    }

    /// Decides whether a link is a direct file or a public web page and, for pages,
    /// extracts the public media they reference.
    nonisolated func inspect(_ url: URL) async throws -> InspectResult {
        if FileCategory.from(fileExtension: url.pathExtension, mime: nil) != .other {
            return .directFile(url)
        }
        let (data, response) = try await MediaExtractor.fetchLimited(url, limit: 3_000_000)
        let mime = (response.mimeType ?? "").lowercased()
        guard mime.contains("html"), !data.isEmpty else {
            return .directFile(response.url ?? url)
        }
        let html = String(decoding: data, as: UTF8.self)
        return .page(MediaExtractor.scan(html: html, baseURL: response.url ?? url))
    }

    func download(_ url: URL, suggestedName: String? = nil) {
        let id = UUID()
        let fallbackName = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? (url.host ?? "download") : url.lastPathComponent
        active.insert(ActiveDownload(id: id, url: url, fileName: suggestedName ?? (fallbackName.removingPercentEncoding ?? fallbackName)), at: 0)

        var request = URLRequest(url: url)
        request.setValue(kUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60

        let task = URLSession.shared.downloadTask(with: request) { [weak self] tempURL, response, error in
            var staged: URL?
            var failure: Error? = error
            if let tempURL, error == nil {
                let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                do {
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                    staged = destination
                } catch {
                    failure = error
                }
            }
            let stagedURL = staged
            let finalError = failure
            Task { @MainActor in
                self?.finish(id: id, sourceURL: url, staged: stagedURL, response: response, error: finalError)
            }
        }

        observers[id] = task.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] progress, _ in
            let received = progress.completedUnitCount
            let expected = progress.totalUnitCount
            Task { @MainActor in
                self?.updateProgress(id: id, received: received, expected: expected)
            }
        }
        tasks[id] = task
        task.resume()
    }

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
    }

    private func updateProgress(id: UUID, received: Int64, expected: Int64) {
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        active[index].received = received
        active[index].expected = expected
    }

    private func finish(id: UUID, sourceURL: URL, staged: URL?, response: URLResponse?, error: Error?) {
        observers[id]?.invalidate()
        observers[id] = nil
        tasks[id] = nil
        active.removeAll { $0.id == id }

        if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                lastMessage = "Download cancelled."
            } else {
                lastMessage = "Download failed: \(error.localizedDescription)"
            }
            return
        }
        guard let staged else {
            lastMessage = DownloadError.noFile.localizedDescription
            return
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: staged)
            lastMessage = DownloadError.httpStatus(http.statusCode).localizedDescription
            return
        }

        let mime = response?.mimeType
        let name = FileNaming.fileName(suggested: response?.suggestedFilename, url: response?.url ?? sourceURL, mime: mime)
        let destination = FileNaming.uniqueDestination(for: name)
        do {
            try FileManager.default.moveItem(at: staged, to: destination)
        } catch {
            lastMessage = "Couldn't save the file: \(error.localizedDescription)"
            return
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let category = FileCategory.from(fileExtension: destination.pathExtension, mime: mime)

        let item = DownloadItem(
            id: UUID(),
            sourceURL: sourceURL.absoluteString,
            fileName: destination.lastPathComponent,
            mimeType: mime,
            byteCount: size,
            category: category,
            createdAt: Date(),
            tags: [],
            extractedText: nil,
            summary: nil
        )
        DownloadStore.shared.add(item)
        lastMessage = "Saved \(item.fileName) (\(item.sizeText)) to your Library."

        if category == .image || category == .video {
            Task {
                let tags = await OnDeviceAI.quickTags(for: item)
                if !tags.isEmpty { DownloadStore.shared.setTags(tags, for: item.id) }
            }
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

enum PhotoSaver {
    static func save(_ item: DownloadItem) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw DownloadError.photosDenied }
        let isVideo = item.category == .video
        var fileURL = item.fileURL
        let photoFriendly: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif"]
        if !isVideo, !photoFriendly.contains(item.fileExtension),
           let image = UIImage(contentsOfFile: item.fileURL.path),
           let data = image.jpegData(compressionQuality: 0.95) {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            try data.write(to: temp)
            fileURL = temp
        }
        let target = fileURL
        try await PHPhotoLibrary.shared().performChanges {
            if isVideo {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: target)
            } else {
                _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: target)
            }
        }
    }
}

/// Finds public media referenced by a web page (Open Graph / Twitter cards, video, source,
/// img, links and plain media URLs in the page source). It never bypasses logins, paywalls or DRM.
enum MediaExtractor {
    static func fetchLimited(_ url: URL, limit: Int) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.setValue(kUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            bytes.task.cancel()
            throw DownloadError.httpStatus(http.statusCode)
        }
        let mime = (response.mimeType ?? "").lowercased()
        guard mime.contains("html") || mime.hasPrefix("text/") else {
            bytes.task.cancel()
            return (Data(), response)
        }
        var data = Data()
        data.reserveCapacity(256_000)
        for try await byte in bytes {
            data.append(byte)
            if data.count >= limit { break }
        }
        bytes.task.cancel()
        return (data, response)
    }

    static func regexMatches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func substring(_ text: String, _ result: NSTextCheckingResult, _ group: Int) -> String? {
        guard group < result.numberOfRanges, let range = Range(result.range(at: group), in: text) else { return nil }
        return String(text[range])
    }

    static func attributes(of tag: String) -> [String: String] {
        var attrs: [String: String] = [:]
        for match in regexMatches(#"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, in: tag) {
            guard let name = substring(tag, match, 1)?.lowercased() else { continue }
            let value = substring(tag, match, 2) ?? substring(tag, match, 3) ?? substring(tag, match, 4) ?? ""
            if attrs[name] == nil { attrs[name] = value }
        }
        return attrs
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        let pairs: [(String, String)] = [("&quot;", "\""), ("&#34;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&#x2F;", "/"), ("&#47;", "/"), ("&nbsp;", " "), ("&amp;", "&")]
        for (key, value) in pairs {
            result = result.replacingOccurrences(of: key, with: value)
        }
        return result
    }

    static func largestFromSrcset(_ srcset: String) -> String? {
        var best: (url: String, score: Double)?
        for part in srcset.split(separator: ",") {
            let pieces = part.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard let first = pieces.first else { continue }
            var score = 1.0
            if pieces.count > 1 {
                let descriptor = pieces[1].lowercased()
                score = Double(descriptor.dropLast()) ?? 1
            }
            if best == nil || score > (best?.score ?? 0) {
                best = (String(first), score)
            }
        }
        return best?.url
    }

    static func pageTitle(_ html: String) -> String? {
        for match in regexMatches(#"<meta\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            let key = (a["property"] ?? a["name"] ?? "").lowercased()
            if key == "og:title" || key == "twitter:title", let content = a["content"], !content.trimmed.isEmpty {
                return decodeEntities(content).trimmed
            }
        }
        if let match = regexMatches(#"<title[^>]*>(.*?)</title>"#, in: html).first, let title = substring(html, match, 1) {
            let cleaned = decodeEntities(title).trimmed
            return cleaned.isEmpty ? nil : cleaned
        }
        return nil
    }

    static func pageDescription(_ html: String) -> String? {
        for match in regexMatches(#"<meta\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            let key = (a["property"] ?? a["name"] ?? "").lowercased()
            if key == "description" || key == "og:description" || key == "twitter:description", let content = a["content"], !content.trimmed.isEmpty {
                return decodeEntities(content).trimmed
            }
        }
        return nil
    }

    static func plainText(fromHTML html: String) -> String {
        var text = html
        let blockPatterns = [#"<script\b[^>]*>.*?<\/script>"#, #"<style\b[^>]*>.*?</style>"#, #"<noscript\b[^>]*>.*?</noscript>"#, #"<svg\b[^>]*>.*?</svg>"#, #"<!--.*?-->"#]
        for pattern in blockPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"<(br|/p|/div|/h[1-6]|/li|/tr)\b[^>]*>"#, options: [.caseInsensitive]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n")
        }
        if let regex = try? NSRegularExpression(pattern: #"<[^>]+>"#, options: []) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        text = decodeEntities(text)
        let lines = text.components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    static func scan(html: String, baseURL: URL) -> PageScan {
        var results: [ExtractedMedia] = []
        var seen = Set<String>()

        func add(_ raw: String?, source: String, category forced: FileCategory? = nil) {
            guard let raw, results.count < 400 else { return }
            var s = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            s = s.replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\u002F", with: "/")
                .replacingOccurrences(of: "\\u0026", with: "&")
            let lower = s.lowercased()
            if s.isEmpty || lower.hasPrefix("data:") || lower.hasPrefix("javascript:") || lower.hasPrefix("blob:") || lower.hasPrefix("#") || lower.hasPrefix("mailto:") { return }
            if lower.contains("favicon") || lower.contains("spacer.gif") || lower.contains("1x1") { return }
            if s.hasPrefix("//") { s = (baseURL.scheme ?? "https") + ":" + s }
            guard let resolved = URL(string: s, relativeTo: baseURL) ?? URL(string: s.replacingOccurrences(of: " ", with: "%20"), relativeTo: baseURL) else { return }
            let url = resolved.absoluteURL
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            let key = url.absoluteString
            if seen.contains(key) { return }
            let byExtension = FileCategory.from(fileExtension: url.pathExtension, mime: nil)
            let category = byExtension != .other ? byExtension : (forced ?? .other)
            if category == .other { return }
            seen.insert(key)
            results.append(ExtractedMedia(url: url, category: category, source: source))
        }

        for match in regexMatches(#"<meta\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            let key = (a["property"] ?? a["name"] ?? a["itemprop"] ?? "").lowercased()
            let content = a["content"]
            switch key {
            case "og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream", "contenturl":
                add(content, source: "Page video", category: .video)
            case "og:image", "og:image:url", "og:image:secure_url", "twitter:image", "twitter:image:src", "thumbnailurl", "image":
                add(content, source: "Preview image", category: .image)
            case "og:audio", "og:audio:url", "og:audio:secure_url":
                add(content, source: "Page audio", category: .audio)
            default:
                break
            }
        }

        for match in regexMatches(#"<(video|audio)\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let isAudio = substring(html, match, 1)?.lowercased() == "audio"
            let a = attributes(of: tag)
            add(a["src"], source: isAudio ? "Audio player" : "Video player", category: isAudio ? .audio : .video)
            add(a["poster"], source: "Video cover", category: .image)
        }

        for match in regexMatches(#"<source\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            let type = (a["type"] ?? "").lowercased()
            let category: FileCategory = type.hasPrefix("audio") ? .audio : (type.hasPrefix("image") ? .image : .video)
            add(a["src"], source: "Media source", category: category)
            if let srcset = a["srcset"] { add(largestFromSrcset(srcset), source: "Image (hi-res)", category: .image) }
        }

        for match in regexMatches(#"<img\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            if let srcset = a["srcset"] ?? a["data-srcset"] { add(largestFromSrcset(srcset), source: "Image (hi-res)", category: .image) }
            add(a["data-src"] ?? a["data-original"] ?? a["data-lazy-src"], source: "Image", category: .image)
            add(a["src"], source: "Image", category: .image)
        }

        for match in regexMatches(#"<link\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            let a = attributes(of: tag)
            if (a["rel"] ?? "").lowercased() == "image_src" { add(a["href"], source: "Preview image", category: .image) }
        }

        for match in regexMatches(#"<a\b[^>]*>"#, in: html) {
            guard let tag = substring(html, match, 0) else { continue }
            add(attributes(of: tag)["href"], source: "Linked file")
        }

        let unescaped = html.replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/")
        let extensions = FileCategory.scanExtensions.joined(separator: "|")
        let rawPattern = #"https?://[^\s"'<>\\()]+?\.(?:"# + extensions + #")(?:\?[^\s"'<>\\()]*)?(?=["'\s<>\\),]|$)"#
        for match in regexMatches(rawPattern, in: unescaped) {
            add(substring(unescaped, match, 0), source: "Found in page code")
        }

        let order: [FileCategory] = [.video, .app, .audio, .document, .image, .other]
        let sorted = results.enumerated().sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs.element.category) ?? 9
            let r = order.firstIndex(of: rhs.element.category) ?? 9
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map { $0.element }

        return PageScan(pageURL: baseURL, title: pageTitle(html), media: sorted)
    }
}
