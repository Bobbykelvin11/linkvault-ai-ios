import AVFoundation
import Foundation
import ImageIO
import NaturalLanguage
import PDFKit
import UIKit
import Vision

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role
    var text: String
}

struct SocialPack {
    var hooks: [String]
    var captions: [String]
    var hashtags: [String]

    func formatted(title: String?) -> String {
        var out = "✨ Short-form pack" + (title.map { " for \($0)" } ?? "") + "\n\n🎣 Hooks:\n"
        out += hooks.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        out += "\n\n💬 Captions:\n" + captions.map { "• \($0)" }.joined(separator: "\n")
        out += "\n\n#️⃣ Hashtags:\n" + hashtags.joined(separator: " ")
        return out
    }
}

struct ItemAnalysis {
    var headline: String
    var tags: [String]
    var text: String
    var summary: String
    var keywords: [String]
    var language: String?
    var details: [String]
    var pack: SocialPack

    var formattedReport: String {
        var lines = ["🔍 \(headline)"]
        lines += details.map { "• \($0)" }
        if !tags.isEmpty { lines.append("\n🏷️ Vision tags: " + tags.joined(separator: ", ")) }
        if !keywords.isEmpty { lines.append("🔑 Keywords: " + keywords.joined(separator: ", ")) }
        if let language { lines.append("🌍 Language: \(language)") }
        if !summary.isEmpty { lines.append("\n📝 Summary:\n\(summary)") }
        if !text.isEmpty {
            lines.append("\n📄 Text found:\n" + String(text.prefix(800)) + (text.count > 800 ? "…" : ""))
        }
        lines.append("\n" + pack.formatted(title: nil))
        return lines.joined(separator: "\n")
    }
}

enum AIError: LocalizedError {
    case badEndpoint
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .badEndpoint: return "The endpoint URL is not valid."
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .badResponse: return "The endpoint returned an unexpected response."
        }
    }
}

/// Free, offline AI built only on Apple frameworks (Vision + NaturalLanguage). No API key needed.
enum OnDeviceAI {
    static let welcomeText = """
    👋 Hi! I'm LinkVault AI — I run 100% on your iPhone, free and offline (no API key).

    Try:
    • Paste a link → I check it and summarize the page
    • Attach a downloaded file (📎 above) → tags, text (OCR), summary
    • "Give me hooks and hashtags for gym motivation"
    • "Organize my library"
    • Paste a long text → I summarize it
    """

    static let stopwords: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "you", "your", "are", "was", "were", "have", "has", "had", "not", "but", "all", "any", "can", "will", "just", "into", "about", "they", "them", "their", "there", "what", "when", "where", "which", "who", "how", "why", "our", "out", "get", "got", "one", "two", "more", "most", "some", "such", "than", "then", "very", "also", "its", "over", "only", "new", "use", "using", "used", "page", "click", "here", "home", "menu", "search", "login", "sign", "cookie", "cookies", "privacy", "policy", "terms", "copyright", "rights", "reserved", "download", "file", "image", "video", "jpg", "png", "mp4", "http", "https", "www", "com", "thing", "things", "way", "time", "lot", "something"]

    static let socialWords: Set<String> = ["hook", "hooks", "caption", "captions", "hashtag", "hashtags", "post", "tiktok", "viral", "reel", "reels", "script", "short", "shorts", "idea", "ideas", "content", "give", "make", "write"]

    // MARK: Images & video frames

    static func loadCGImage(_ url: URL, maxPixel: Int = 2048) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func videoFrame(_ url: URL, maxPixel: CGFloat = 1280) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        var seconds = 0.5
        if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
            seconds = min(duration.seconds * 0.25, 5)
        }
        do {
            let result = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
            return result.image
        } catch {
            return nil
        }
    }

    static func thumbnail(for item: DownloadItem, maxPixel: Int) async -> UIImage? {
        switch item.category {
        case .image:
            return loadCGImage(item.fileURL, maxPixel: maxPixel).map { UIImage(cgImage: $0) }
        case .video:
            if let frame = await videoFrame(item.fileURL, maxPixel: CGFloat(maxPixel)) { return UIImage(cgImage: frame) }
            return nil
        default:
            return nil
        }
    }

    // MARK: Vision

    static func recognizeText(_ image: CGImage) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.joined(separator: "\n"))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func classify(_ image: CGImage) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNClassifyImageRequest()
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([request])
                    let labels = (request.results ?? [])
                        .filter { $0.confidence > 0.3 }
                        .prefix(8)
                        .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
                    continuation.resume(returning: Array(labels))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func quickTags(for item: DownloadItem) async -> [String] {
        var image: CGImage?
        if item.category == .image { image = loadCGImage(item.fileURL, maxPixel: 1024) }
        if item.category == .video { image = await videoFrame(item.fileURL, maxPixel: 1024) }
        guard let image, let labels = try? await classify(image) else { return [] }
        return Array(labels.prefix(5))
    }

    // MARK: NaturalLanguage

    static func keywords(from text: String, limit: Int = 10) -> [String] {
        let sample = String(text.prefix(20000))
        guard !sample.trimmed.isEmpty else { return [] }
        var counts: [String: Int] = [:]
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .nameType])
        tagger.string = sample
        let range = sample.startIndex..<sample.endIndex
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .omitOther, .joinNames]
        let nameTags: [NLTag] = [.personalName, .placeName, .organizationName]
        tagger.enumerateTags(in: range, unit: .word, scheme: .nameType, options: options) { tag, tokenRange in
            if let tag, nameTags.contains(tag) {
                let word = String(sample[tokenRange]).trimmed.lowercased()
                if word.count > 2 { counts[word, default: 0] += 3 }
            }
            return true
        }
        tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass, options: options) { tag, tokenRange in
            if tag == .noun {
                let word = String(sample[tokenRange]).lowercased()
                if word.count > 2, word.count < 25, !OnDeviceAI.stopwords.contains(word), word.rangeOfCharacter(from: .letters) != nil {
                    counts[word, default: 0] += 1
                }
            }
            return true
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit)
            .map { $0.key }
    }

    static func languageName(for text: String) -> String? {
        guard text.count > 20, let language = NLLanguageRecognizer.dominantLanguage(for: text) else { return nil }
        return Locale.current.localizedString(forLanguageCode: language.rawValue) ?? language.rawValue
    }

    static func summarize(_ text: String, sentences count: Int = 3) -> String {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if sentence.count > 20 { sentences.append(sentence) }
            return sentences.count < 400
        }
        if sentences.count <= count { return sentences.joined(separator: " ") }
        let top = keywords(from: text, limit: 25)
        var weights: [String: Double] = [:]
        for (index, word) in top.enumerated() { weights[word] = Double(top.count - index) }
        let scored = sentences.enumerated().map { (index, sentence) -> (Int, Double) in
            let lower = sentence.lowercased()
            var score = 0.0
            for (word, weight) in weights where lower.contains(word) { score += weight }
            score /= max(1, Double(lower.count).squareRoot() / 6)
            if index == 0 { score *= 1.3 }
            return (index, score)
        }
        let chosen = scored.sorted { $0.1 > $1.1 }.prefix(count).map { $0.0 }.sorted()
        return chosen.map { sentences[$0] }.joined(separator: " ")
    }

    // MARK: Social pack

    static func socialPack(keywords: [String], category: FileCategory, title: String?) -> SocialPack {
        let topics = keywords.isEmpty ? [category == .video ? "this clip" : "this"] : keywords
        let main = topics[0]
        let second = topics.count > 1 ? topics[1] : main
        let hooks = [
            "Nobody is talking about \(main)… 👀",
            "Watch this before you scroll past \(main)",
            "POV: you finally found the best \(main) content",
            "3 things about \(main) you didn't know",
            "Wait for the \(second) at the end 🤯",
            "If you love \(main), this one's for you"
        ]
        let captions = [
            "\(main.capitalized) like you've never seen it. Save this for later 🔖",
            "Which part got you — the \(main) or the \(second)? 👇",
            "Send this to the friend who needs to see \(main) 😂",
            "Part 1 of my \(main) series. Follow for part 2 ➡️"
        ]
        var tags: [String] = []
        for topic in topics {
            let cleaned = topic.lowercased().filter { $0.isLetter || $0.isNumber }
            if cleaned.count > 2 { tags.append("#" + cleaned) }
        }
        switch category {
        case .video: tags += ["#fyp", "#foryou", "#viral", "#reels", "#tiktok"]
        case .image: tags += ["#photooftheday", "#aesthetic", "#fyp", "#explore"]
        default: tags += ["#fyp", "#tips", "#viral"]
        }
        var unique: [String] = []
        for tag in tags where !unique.contains(tag) { unique.append(tag) }
        return SocialPack(hooks: hooks, captions: captions, hashtags: Array(unique.prefix(12)))
    }

    // MARK: Files

    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func filenameWords(_ name: String) -> [String] {
        let base = (name as NSString).deletingPathExtension.lowercased()
        let junk: Set<String> = ["img", "image", "video", "vid", "download", "copy", "final", "file", "untitled", "photo", "screenshot", "trim", "edit", "new"]
        return base.components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count > 2 && !junk.contains($0) && !OnDeviceAI.stopwords.contains($0) }
            .prefix(5)
            .map { $0 }
    }

    static func documentText(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf", let document = PDFDocument(url: url) {
            var out = ""
            for index in 0..<min(document.pageCount, 15) {
                if let pageText = document.page(at: index)?.string { out += pageText + "\n" }
                if out.count > 20000 { break }
            }
            return out.trimmed
        }
        let textExtensions: Set<String> = ["txt", "md", "csv", "json", "xml", "srt", "vtt", "log", "html", "htm", "rtf", "yaml", "yml"]
        guard textExtensions.contains(ext), let data = try? Data(contentsOf: url) else { return "" }
        let raw = String(decoding: data.prefix(400_000), as: UTF8.self)
        let text = (ext == "html" || ext == "htm") ? MediaExtractor.plainText(fromHTML: raw) : raw
        return String(text.prefix(20000))
    }

    static func appDetails(_ item: DownloadItem) -> [String] {
        switch item.fileExtension {
        case "ipa":
            return ["iOS app package (.ipa).", "To install: sign it with your Apple certificate in your signing tool (e.g. Sideloadly or ESign), then install.", "Only install apps from sources you trust."]
        case "apk", "xapk", "apks", "aab":
            return ["Android app package (.\(item.fileExtension)).", "iPhone can't run it — tap Share to send it to your Android phone (Drive, Telegram, email…).", "Only install apps from sources you trust."]
        default:
            return ["Installer package (.\(item.fileExtension)). Share it to the device that can run it."]
        }
    }

    static func analyze(_ item: DownloadItem) async -> ItemAnalysis {
        let url = item.fileURL
        var tags: [String] = []
        var text = ""
        var details: [String] = ["\(item.category.title) • \(item.sizeText) • .\(item.fileExtension.isEmpty ? "?" : item.fileExtension)"]
        if let host = URL(string: item.sourceURL)?.host { details.append("Source: \(host)") }

        switch item.category {
        case .image:
            if let image = loadCGImage(url) {
                details.append("Resolution: \(image.width)×\(image.height)")
                tags = (try? await classify(image)) ?? []
                text = (try? await recognizeText(image)) ?? ""
            } else {
                details.append("This image format couldn't be decoded.")
            }
        case .video, .audio:
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
                details.append("Duration: \(formatDuration(duration.seconds))")
            }
            if item.category == .video {
                if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first,
                   let size = try? await track.load(.naturalSize) {
                    details.append("Frame: \(Int(abs(size.width)))×\(Int(abs(size.height)))")
                }
                if let frame = await videoFrame(url) {
                    tags = (try? await classify(frame)) ?? []
                    text = (try? await recognizeText(frame)) ?? ""
                }
            }
        case .app:
            details += appDetails(item)
        case .document, .other:
            text = documentText(url)
        }

        var keywords: [String] = []
        let candidates = tags.map { $0.lowercased() } + OnDeviceAI.keywords(from: text, limit: 8) + filenameWords(item.fileName)
        for word in candidates where !keywords.contains(word) { keywords.append(word) }
        keywords = Array(keywords.prefix(12))
        let cleanText = text.trimmed
        let summary = cleanText.count > 240 ? summarize(cleanText, sentences: 3) : ""
        return ItemAnalysis(
            headline: item.fileName,
            tags: tags,
            text: cleanText,
            summary: summary,
            keywords: keywords,
            language: languageName(for: cleanText),
            details: details,
            pack: socialPack(keywords: keywords, category: item.category, title: item.fileName)
        )
    }

    // MARK: Links

    static func firstLink(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }

    static func inspectURL(_ url: URL) -> String {
        let host = (url.host ?? "?").lowercased()
        var lines = ["🔎 Link check: \(host)"]
        lines.append(url.scheme?.lowercased() == "https" ? "• Encrypted (HTTPS) ✅" : "• Not encrypted (HTTP) ⚠️ — never type passwords here")
        let ext = url.pathExtension.lowercased()
        let category = FileCategory.from(fileExtension: ext, mime: nil)
        if category != .other {
            lines.append("• Direct \(category.title.lowercased()) file (.\(ext)) — tap Get in the Download tab.")
        } else {
            lines.append("• Web page — LinkVault will scan it for public images, videos and file links.")
        }
        if host.hasPrefix("xn--") || host.contains(".xn--") {
            lines.append("• ⚠️ Uses look-alike (punycode) characters — double-check the site name.")
        }
        if host.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil {
            lines.append("• ⚠️ Raw IP address instead of a domain — be careful.")
        }
        let shorteners: Set<String> = ["bit.ly", "t.co", "tinyurl.com", "goo.gl", "is.gd", "cutt.ly", "rb.gy", "ow.ly", "shorturl.at"]
        if shorteners.contains(host) {
            lines.append("• Short link — the real destination is hidden until it opens.")
        }
        if category == .app {
            lines.append("• ⚠️ App packages can contain anything. Only install apps from sources you trust.")
        }
        return lines.joined(separator: "\n")
    }

    static func fetchPage(_ url: URL) async throws -> (title: String?, text: String) {
        let (data, response) = try await MediaExtractor.fetchLimited(url, limit: 2_000_000)
        guard !data.isEmpty else { return (nil, "") }
        let html = String(decoding: data, as: UTF8.self)
        let isHTML = (response.mimeType ?? "").lowercased().contains("html")
        let title = isHTML ? MediaExtractor.pageTitle(html) : nil
        var text = isHTML ? MediaExtractor.plainText(fromHTML: html) : html
        if isHTML, let description = MediaExtractor.pageDescription(html) { text = description + "\n" + text }
        return (title, String(text.prefix(30000)))
    }

    static func organizeReport(_ items: [DownloadItem]) -> String {
        guard !items.isEmpty else { return "Your library is empty. Paste a link in the Download tab to get started." }
        let total = items.reduce(Int64(0)) { $0 + $1.byteCount }
        var lines = ["📂 Library: \(items.count) files, \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"]
        for category in FileCategory.allCases {
            let group = items.filter { $0.category == category }
            guard !group.isEmpty else { continue }
            let size = group.reduce(Int64(0)) { $0 + $1.byteCount }
            lines.append("• \(category.title): \(group.count) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))")
        }
        lines.append("\nLargest files:")
        for item in items.sorted(by: { $0.byteCount > $1.byteCount }).prefix(3) {
            lines.append("• \(item.fileName) — \(item.sizeText)")
        }
        let duplicates = Dictionary(grouping: items) { "\($0.byteCount)-\($0.fileExtension)" }.values.filter { $0.count > 1 }
        if duplicates.isEmpty {
            lines.append("\nNo duplicates found ✅")
        } else {
            lines.append("\nPossible duplicates (same size & type):")
            for group in duplicates.prefix(5) { lines.append("• " + group.map { $0.fileName }.joined(separator: " = ")) }
        }
        let untagged = items.filter { ($0.category == .image || $0.category == .video) && $0.tags.isEmpty }.count
        if untagged > 0 { lines.append("\n💡 \(untagged) photo/video file(s) have no AI tags yet — open one and tap Ask AI.") }
        lines.append("💡 Swipe left on a file in Library to delete it. Everything also lives in Files > On My iPhone > LinkVault AI > Downloads.")
        return lines.joined(separator: "\n")
    }

    // MARK: Offline assistant

    static func reply(to prompt: String, item: DownloadItem?, library: [DownloadItem]) async -> String {
        let lower = prompt.lowercased()
        let wantsSocial = ["hook", "caption", "hashtag", "tiktok", "post", "viral", "reel", "script"].contains { lower.contains($0) }
        let wantsOrganize = ["organi", "clean up", "cleanup", "duplicate", "storage", "library"].contains { lower.contains($0) }
        let wantsText = ["ocr", "read text", "extract text", "text in", "what does it say"].contains { lower.contains($0) }

        if let url = firstLink(in: prompt) {
            var out = inspectURL(url)
            do {
                let page = try await fetchPage(url)
                if !page.text.isEmpty {
                    out += "\n\n📝 \(page.title ?? (url.host ?? "Page"))"
                    let summary = summarize(page.text, sentences: 3)
                    if !summary.isEmpty { out += "\n" + summary }
                    let words = keywords(from: page.text, limit: 8)
                    if !words.isEmpty { out += "\n\n🔑 Keywords: " + words.joined(separator: ", ") }
                    if let language = languageName(for: page.text) { out += "\n🌍 Language: \(language)" }
                    if wantsSocial { out += "\n\n" + socialPack(keywords: words, category: .video, title: page.title).formatted(title: nil) }
                }
            } catch {
                out += "\n\nCouldn't read the page: \(error.localizedDescription)"
            }
            return out
        }

        if wantsOrganize { return organizeReport(library) }

        if let item {
            let analysis = await analyze(item)
            if wantsSocial { return analysis.pack.formatted(title: item.fileName) }
            if wantsText {
                return analysis.text.isEmpty ? "I couldn't find readable text in \(item.fileName)." : "📄 Text in \(item.fileName):\n\n" + String(analysis.text.prefix(4000))
            }
            return analysis.formattedReport
        }

        if wantsSocial {
            let words = keywords(from: prompt, limit: 6).filter { !socialWords.contains($0) }
            return socialPack(keywords: words, category: .video, title: nil).formatted(title: nil)
        }

        if prompt.count > 280 {
            var out = "📝 Summary:\n" + summarize(prompt, sentences: 3)
            let words = keywords(from: prompt, limit: 8)
            if !words.isEmpty { out += "\n\n🔑 Keywords: " + words.joined(separator: ", ") }
            if let language = languageName(for: prompt) { out += "\n🌍 Language: \(language)" }
            return out
        }

        return welcomeText
    }

    // MARK: Optional OpenAI-compatible endpoint (off by default)

    static func remoteChat(endpoint: String, model: String, apiKey: String, system: String, history: [ChatMessage]) async throws -> String {
        var base = endpoint.trimmed
        while base.hasSuffix("/") { base.removeLast() }
        let full = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: full), url.scheme != nil else { throw AIError.badEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.trimmed.isEmpty { request.setValue("Bearer \(apiKey.trimmed)", forHTTPHeaderField: "Authorization") }
        var messages: [[String: String]] = [["role": "system", "content": system]]
        for message in history {
            messages.append(["role": message.role == .user ? "user" : "assistant", "content": message.text])
        }
        let payload: [String: Any] = ["model": model, "messages": messages, "temperature": 0.7]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw AIError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let choices = json?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        guard let content = message?["content"] as? String else { throw AIError.badResponse }
        return content.trimmed
    }
}
