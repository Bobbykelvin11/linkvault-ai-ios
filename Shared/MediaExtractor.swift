import Foundation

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

/// Turns a shared link into one downloadable public URL (direct file, or the best media on a public page).
enum MediaResolver {
    struct Target {
        let url: URL
        let category: FileCategory
        let pageTitle: String?
    }

    static func resolve(_ url: URL) async throws -> Target {
        let direct = FileCategory.from(fileExtension: url.pathExtension, mime: nil)
        if direct != .other { return Target(url: url, category: direct, pageTitle: nil) }
        let (data, response) = try await MediaExtractor.fetchLimited(url, limit: 3_000_000)
        let mime = (response.mimeType ?? "").lowercased()
        guard mime.contains("html"), !data.isEmpty else {
            return Target(url: response.url ?? url, category: FileCategory.from(fileExtension: "", mime: response.mimeType), pageTitle: nil)
        }
        let scan = MediaExtractor.scan(html: String(decoding: data, as: UTF8.self), baseURL: response.url ?? url)
        guard let best = scan.media.first else { throw DownloadError.noPublicMedia }
        return Target(url: best.url, category: best.category, pageTitle: scan.title)
    }
}
