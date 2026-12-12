import Foundation

struct ResolvedMedia {
    let url: URL
    let category: FileCategory
    var suggestedName: String?
}

struct Resolution {
    let source: URL
    let service: String
    let title: String?
    let items: [ResolvedMedia]
}

enum ResolveError: LocalizedError {
    case privateOrRemoved(String)
    case needsCobalt(String)
    case notAPost(String)
    case nothingFound(String)
    case cobalt(String)

    var errorDescription: String? {
        switch self {
        case .privateOrRemoved(let service):
            return "Couldn't get this \(service) post. It may be private, deleted, age-restricted or need sign-in — only public posts can be downloaded."
        case .needsCobalt(let service):
            return "\(service) videos need a Cobalt server. Add your own Cobalt instance in the Download tab (Share from any app → Cobalt server), then try again."
        case .notAPost(let message):
            return message
        case .nothingFound(let place):
            return "No downloadable video, photo or file was found on \(place). Private, sign-in-only or protected media can't be downloaded."
        case .cobalt(let code):
            return "Your Cobalt server couldn't process this link (\(code))."
        }
    }
}

/// Turns a shared link into the real public media URL(s). Public posts only:
/// no logins, no private content, no DRM.
enum MediaResolver {
    enum Service: String {
        case tiktok = "TikTok", twitter = "X", reddit = "Reddit", instagram = "Instagram", facebook = "Facebook"
        case youtube = "YouTube", snapchat = "Snapchat", pinterest = "Pinterest", web = "Web"
    }

    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    static func service(for host: String) -> Service {
        let h = host.lowercased()
        func match(_ domains: [String]) -> Bool { domains.contains { h == $0 || h.hasSuffix("." + $0) } }
        if match(["tiktok.com"]) { return .tiktok }
        if match(["x.com", "twitter.com", "fxtwitter.com", "vxtwitter.com", "fixupx.com", "fixvx.com"]) { return .twitter }
        if match(["reddit.com", "redd.it"]) { return .reddit }
        if match(["instagram.com", "instagr.am", "ddinstagram.com"]) { return .instagram }
        if match(["facebook.com", "fb.watch", "fb.com"]) { return .facebook }
        if match(["youtube.com", "youtu.be", "youtube-nocookie.com"]) { return .youtube }
        if match(["snapchat.com"]) { return .snapchat }
        if match(["pinterest.com", "pin.it"]) || h.contains("pinterest.") { return .pinterest }
        return .web
    }

    static func resolve(_ input: URL) async throws -> Resolution {
        let svc = service(for: input.host ?? "")
        if svc == .web { return try await resolveWeb(input) }
        do {
            switch svc {
            case .tiktok: return try await resolveTikTok(input)
            case .twitter: return try await resolveTwitter(input)
            case .reddit: return try await resolveReddit(input)
            case .instagram: return try await resolveInstagram(input)
            case .facebook: return try await resolveFacebook(input)
            case .youtube: return try await resolveYouTube(input)
            case .snapchat: return try await resolveSnapchat(input)
            case .pinterest: return try await resolvePinterest(input)
            case .web: return try await resolveWeb(input)
            }
        } catch let error as ResolveError {
            if case .notAPost = error { throw error }
            if case .needsCobalt = error { throw error }
            if let viaCobalt = try? await resolveViaCobalt(input, service: svc.rawValue) { return viaCobalt }
            throw error
        } catch {
            if let viaCobalt = try? await resolveViaCobalt(input, service: svc.rawValue) { return viaCobalt }
            throw ResolveError.privateOrRemoved(svc.rawValue)
        }
    }

    // MARK: - Filters

    static func isJunk(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if url.absoluteString.lowercased().hasPrefix("data:") { return true }
        if path.hasSuffix(".svg") || path.hasSuffix(".ico") { return true }
        let words = ["favicon", "apple-touch-icon", "logo", "sprite", "avatar", "/icon", "icon-", "icon_", "-icon", "_icon", "icons/", "badge", "emoji", "pixel", "tracking", "1x1", "spacer", "blank.gif", "placeholder", "default-profile", "profile_images", "profile_pic"]
        return words.contains { path.contains($0) }
    }

    static func isDownloadableMime(_ mime: String) -> Bool {
        let m = mime.lowercased()
        if m.isEmpty || m.contains("html") || m == "image/svg+xml" { return false }
        if m.hasPrefix("video/") || m.hasPrefix("image/") || m.hasPrefix("audio/") { return true }
        let types = ["application/octet-stream", "binary/octet-stream", "application/zip", "application/x-zip-compressed", "application/pdf", "application/vnd.android.package-archive", "application/x-itunes-ipa", "application/x-ios-app", "application/epub+zip", "application/x-rar-compressed", "application/vnd.rar", "application/x-7z-compressed", "application/x-apple-diskimage", "application/gzip", "application/x-tar", "application/mp4", "application/msword"]
        return types.contains(m) || m.contains("officedocument")
    }

    // MARK: - HTTP helpers

    static func request(_ url: URL, ua: String = kUserAgent, accept: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        return req
    }

    static func getJSON(_ url: URL, ua: String = kUserAgent) async throws -> Any {
        let (data, response) = try await URLSession.shared.data(for: request(url, ua: ua, accept: "application/json"))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw DownloadError.httpStatus(code) }
        return try JSONSerialization.jsonObject(with: data)
    }

    static func getHTML(_ url: URL, ua: String = kUserAgent) async throws -> (html: String, finalURL: URL) {
        let (data, response) = try await URLSession.shared.data(for: request(url, ua: ua, accept: "text/html,application/xhtml+xml,*/*;q=0.8"))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        return (String(decoding: data.prefix(5_000_000), as: UTF8.self), response.url ?? url)
    }

    /// Follows redirects (short links like vm.tiktok.com, pin.it, redd.it) to the canonical URL.
    static func finalURL(_ url: URL) async -> URL {
        var head = request(url)
        head.httpMethod = "HEAD"
        if let result = try? await URLSession.shared.data(for: head), let final = result.1.url, final != url {
            return final
        }
        if let page = try? await getHTML(url) { return page.finalURL }
        return url
    }

    static func isDownloadable(_ url: URL) async -> Bool {
        var head = request(url)
        head.httpMethod = "HEAD"
        guard let result = try? await URLSession.shared.data(for: head),
              let http = result.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
        return isDownloadableMime(http.mimeType ?? "")
    }

    // MARK: - Text helpers

    static func unescape(_ s: String) -> String {
        var r = s
        let pairs: [(String, String)] = [("\\u0026", "&"), ("\\u002F", "/"), ("\\u002f", "/"), ("\\u003D", "="), ("\\u003d", "="), ("\\u0025", "%"), ("\\/", "/"), ("&amp;", "&")]
        for (from, to) in pairs { r = r.replacingOccurrences(of: from, with: to) }
        return r
    }

    static func captures(_ pattern: String, in text: String, limit: Int = 60) -> [String] {
        MediaExtractor.regexMatches(pattern, in: text).prefix(limit).compactMap { MediaExtractor.substring(text, $0, 1) }
    }

    static func firstURL(patterns: [String], in html: String) -> URL? {
        for pattern in patterns {
            for raw in captures(pattern, in: html) {
                if let url = URL(string: unescape(raw)), let scheme = url.scheme, scheme.hasPrefix("http") { return url }
            }
        }
        return nil
    }

    static func metaContent(_ html: String, keys: [String]) -> [String] {
        var found: [String: String] = [:]
        for match in MediaExtractor.regexMatches(#"<meta\b[^>]*>"#, in: html) {
            guard let tag = MediaExtractor.substring(html, match, 0) else { continue }
            let a = MediaExtractor.attributes(of: tag)
            let key = (a["property"] ?? a["name"] ?? a["itemprop"] ?? "").lowercased()
            if keys.contains(key), found[key] == nil, let content = a["content"], !content.isEmpty {
                found[key] = MediaExtractor.decodeEntities(content)
            }
        }
        return keys.compactMap { found[$0] }
    }

    static func scriptJSON(id: String, in html: String) -> Any? {
        let pattern = "<script[^>]*id=\"" + NSRegularExpression.escapedPattern(for: id) + "\"[^>]*>(.*?)<" + "/" + "script>"
        guard let body = captures(pattern, in: html, limit: 1).first, let data = body.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func findStrings(forKeys keys: Set<String>, in object: Any, limit: Int = 20) -> [String] {
        var out: [String] = []
        func walk(_ value: Any) {
            if out.count >= limit { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if keys.contains(key), let s = child as? String, s.hasPrefix("http") {
                        out.append(s)
                    } else {
                        walk(child)
                    }
                }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(object)
        return out
    }

    static func dig(_ object: Any?, _ path: [Any]) -> Any? {
        var current = object
        for step in path {
            if let key = step as? String {
                current = (current as? [String: Any])?[key]
            } else if let index = step as? Int, let array = current as? [Any], index >= 0, index < array.count {
                current = array[index]
            } else {
                return nil
            }
        }
        return current
    }

    static func cleanName(_ title: String?, fallback: String) -> String {
        let withoutTags = (title ?? "").replacingOccurrences(of: #"#\S+"#, with: "", options: .regularExpression)
        let allowed = withoutTags.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_" }
        var name = String(String.UnicodeScalarView(allowed)).split(separator: " ").joined(separator: " ")
        if name.count > 50 { name = String(name.prefix(50)).trimmed }
        return name.isEmpty ? fallback : name
    }

    static func single(_ source: URL, _ service: Service, title: String?, url: URL, category: FileCategory, name: String?) -> Resolution {
        Resolution(source: source, service: service.rawValue, title: title, items: [ResolvedMedia(url: url, category: category, suggestedName: name)])
    }

    // MARK: - TikTok (tikwm public API, then page JSON)

    static func resolveTikTok(_ url: URL) async throws -> Resolution {
        var canonical = url
        let host = (url.host ?? "").lowercased()
        if host.hasPrefix("vm.") || host.hasPrefix("vt.") || url.path.hasPrefix("/t/") {
            canonical = await finalURL(url)
        }
        if var comps = URLComponents(url: canonical, resolvingAgainstBaseURL: false) {
            comps.query = nil
            comps.fragment = nil
            canonical = comps.url ?? canonical
        }
        let tikwm = URL(string: "https://www.tikwm.com")!
        let encoded = canonical.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? canonical.absoluteString
        if let api = URL(string: "https://www.tikwm.com/api/?url=\(encoded)&hd=1"),
           let json = try? await getJSON(api) as? [String: Any],
           (json["code"] as? Int) == 0,
           let data = json["data"] as? [String: Any] {
            let title = data["title"] as? String
            let id = data["id"].map { "\($0)" } ?? "video"
            let base = cleanName(title, fallback: "tiktok_\(id)")
            if let images = data["images"] as? [String], !images.isEmpty {
                let items = images.enumerated().compactMap { pair -> ResolvedMedia? in
                    guard let u = URL(string: pair.element, relativeTo: tikwm)?.absoluteURL else { return nil }
                    return ResolvedMedia(url: u, category: .image, suggestedName: "\(base) \(pair.offset + 1).jpg")
                }
                if !items.isEmpty { return Resolution(source: url, service: "TikTok", title: title, items: items) }
            }
            for key in ["hdplay", "play", "wmplay"] {
                if let s = data[key] as? String, !s.isEmpty, let u = URL(string: s, relativeTo: tikwm)?.absoluteURL {
                    return single(url, .tiktok, title: title, url: u, category: .video, name: base + ".mp4")
                }
            }
        }
        let page = try await getHTML(canonical)
        if let json = scriptJSON(id: "__UNIVERSAL_DATA_FOR_REHYDRATION__", in: page.html) ?? scriptJSON(id: "SIGI_STATE", in: page.html) {
            let found = findStrings(forKeys: ["playAddr", "downloadAddr"], in: json)
            if let s = found.first, let u = URL(string: unescape(s)) {
                return single(url, .tiktok, title: nil, url: u, category: .video, name: "tiktok.mp4")
            }
        }
        throw ResolveError.privateOrRemoved("TikTok")
    }

    // MARK: - X / Twitter (FxTwitter, then VxTwitter)

    static func resolveTwitter(_ url: URL) async throws -> Resolution {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let statusIndex = parts.firstIndex(where: { $0 == "status" || $0 == "statuses" }), statusIndex + 1 < parts.count else {
            throw ResolveError.notAPost("That X link isn't a post. Share a post link (it contains /status/).")
        }
        let user = statusIndex > 0 ? parts[statusIndex - 1] : "i"
        let id = String(parts[statusIndex + 1].prefix { $0.isNumber })
        guard !id.isEmpty else { throw ResolveError.notAPost("That X link isn't a post.") }
        var items: [ResolvedMedia] = []
        var title: String?
        var sawPost = false

        if let api = URL(string: "https://api.fxtwitter.com/\(user)/status/\(id)"),
           let json = try? await getJSON(api) as? [String: Any],
           let tweet = json["tweet"] as? [String: Any] {
            sawPost = true
            title = tweet["text"] as? String
            let all = ((tweet["media"] as? [String: Any])?["all"] as? [[String: Any]]) ?? []
            for (index, media) in all.enumerated() {
                let type = ((media["type"] as? String) ?? "").lowercased()
                let name = "x_\(user)_\(id)_\(index + 1)"
                if type == "photo", var s = media["url"] as? String {
                    if !s.contains("name=") { s += (s.contains("?") ? "&" : "?") + "name=orig" }
                    if let u = URL(string: s) {
                        let ext = u.pathExtension.isEmpty ? "jpg" : u.pathExtension
                        items.append(ResolvedMedia(url: u, category: .image, suggestedName: "\(name).\(ext)"))
                    }
                } else if type == "video" || type == "gif", let u = bestTwitterVideo(media) {
                    items.append(ResolvedMedia(url: u, category: .video, suggestedName: name + ".mp4"))
                }
            }
        }
        if items.isEmpty, let api = URL(string: "https://api.vxtwitter.com/\(user)/status/\(id)"),
           let json = try? await getJSON(api) as? [String: Any] {
            sawPost = true
            title = title ?? json["text"] as? String
            let extended = (json["media_extended"] as? [[String: Any]]) ?? []
            for (index, media) in extended.enumerated() {
                guard let s = media["url"] as? String, let u = URL(string: s) else { continue }
                let type = ((media["type"] as? String) ?? "").lowercased()
                let category: FileCategory = (type == "video" || type == "gif") ? .video : .image
                let ext = category == .video ? "mp4" : (u.pathExtension.isEmpty ? "jpg" : u.pathExtension)
                items.append(ResolvedMedia(url: u, category: category, suggestedName: "x_\(user)_\(id)_\(index + 1).\(ext)"))
            }
            if items.isEmpty, let urls = json["mediaURLs"] as? [String] {
                for (index, s) in urls.enumerated() {
                    guard let u = URL(string: s) else { continue }
                    let category = FileCategory.from(fileExtension: u.pathExtension, mime: nil)
                    items.append(ResolvedMedia(url: u, category: category == .other ? .image : category, suggestedName: "x_\(user)_\(id)_\(index + 1).\(u.pathExtension.isEmpty ? "jpg" : u.pathExtension)"))
                }
            }
        }
        if !items.isEmpty { return Resolution(source: url, service: "X", title: title, items: items) }
        if sawPost { throw ResolveError.notAPost("This X post has no photo or video to download.") }
        throw ResolveError.privateOrRemoved("X")
    }

    static func bestTwitterVideo(_ media: [String: Any]) -> URL? {
        var best: (url: String, bitrate: Int)?
        let lists = [(media["variants"] as? [[String: Any]]) ?? [], (media["formats"] as? [[String: Any]]) ?? []]
        for list in lists {
            for variant in list {
                guard let s = variant["url"] as? String else { continue }
                let type = ((variant["content_type"] as? String) ?? (variant["container"] as? String) ?? "").lowercased()
                guard type.contains("mp4") || s.lowercased().contains(".mp4") else { continue }
                let bitrate = (variant["bitrate"] as? Int) ?? 0
                if best == nil || bitrate > (best?.bitrate ?? 0) { best = (s, bitrate) }
            }
        }
        if let best, let u = URL(string: best.url) { return u }
        if let s = media["url"] as? String { return URL(string: s) }
        return nil
    }

    // MARK: - Reddit (public .json)

    static func resolveReddit(_ url: URL) async throws -> Resolution {
        var postURL = url
        let host = (url.host ?? "").lowercased()
        if host == "v.redd.it" || host == "redd.it" || url.path.contains("/s/") {
            postURL = await finalURL(url)
        }
        if (postURL.host ?? "").lowercased() == "v.redd.it" {
            let id = postURL.pathComponents.filter { $0 != "/" }.first ?? ""
            for quality in ["DASH_1080.mp4", "DASH_720.mp4", "DASH_480.mp4", "DASH_360.mp4"] {
                if let u = URL(string: "https://v.redd.it/\(id)/\(quality)"), await isDownloadable(u) {
                    return single(url, .reddit, title: nil, url: u, category: .video, name: "reddit_\(id).mp4")
                }
            }
            throw ResolveError.privateOrRemoved("Reddit")
        }
        guard var comps = URLComponents(url: postURL, resolvingAgainstBaseURL: false) else { throw ResolveError.privateOrRemoved("Reddit") }
        comps.query = nil
        comps.fragment = nil
        var path = comps.path
        while path.hasSuffix("/") { path.removeLast() }
        guard path.contains("/comments/") else { throw ResolveError.notAPost("That Reddit link isn't a post.") }
        comps.path = path + ".json"
        comps.host = "www.reddit.com"
        guard let jsonURL = comps.url,
              let listing = try await getJSON(jsonURL) as? [Any],
              let first = listing.first as? [String: Any],
              let children = (first["data"] as? [String: Any])?["children"] as? [[String: Any]],
              var post = children.first?["data"] as? [String: Any] else {
            throw ResolveError.privateOrRemoved("Reddit")
        }
        if let cross = (post["crosspost_parent_list"] as? [[String: Any]])?.first { post = cross }
        let title = post["title"] as? String
        let base = cleanName(title, fallback: "reddit_\((post["id"] as? String) ?? "post")")

        let videoPaths: [[Any]] = [["secure_media", "reddit_video", "fallback_url"], ["media", "reddit_video", "fallback_url"], ["preview", "reddit_video_preview", "fallback_url"]]
        for videoPath in videoPaths {
            if let s = dig(post, videoPath) as? String, let u = URL(string: unescape(s)) {
                if let viaCobalt = try? await resolveViaCobalt(url, service: "Reddit") { return viaCobalt }
                return single(url, .reddit, title: title, url: u, category: .video, name: base + ".mp4")
            }
        }
        if let metadata = post["media_metadata"] as? [String: Any] {
            let ordered = ((post["gallery_data"] as? [String: Any])?["items"] as? [[String: Any]])?.compactMap { $0["media_id"] as? String }
            let order = ordered ?? metadata.keys.sorted()
            var items: [ResolvedMedia] = []
            for (index, key) in order.enumerated() {
                guard let meta = metadata[key] as? [String: Any], let source = meta["s"] as? [String: Any] else { continue }
                guard let s = (source["u"] as? String) ?? (source["gif"] as? String) ?? (source["mp4"] as? String),
                      let u = URL(string: unescape(s)) else { continue }
                let category = FileCategory.from(fileExtension: u.pathExtension, mime: meta["m"] as? String)
                let ext = u.pathExtension.isEmpty ? "jpg" : u.pathExtension
                items.append(ResolvedMedia(url: u, category: category == .other ? .image : category, suggestedName: "\(base) \(index + 1).\(ext)"))
            }
            if !items.isEmpty { return Resolution(source: url, service: "Reddit", title: title, items: items) }
        }
        if let s = (post["url_overridden_by_dest"] as? String) ?? (post["url"] as? String), let u = URL(string: unescape(s)) {
            let category = FileCategory.from(fileExtension: u.pathExtension, mime: nil)
            if category == .image || category == .video || (u.host ?? "").contains("i.redd.it") {
                let ext = u.pathExtension.isEmpty ? "jpg" : u.pathExtension
                return single(url, .reddit, title: title, url: u, category: category == .other ? .image : category, name: "\(base).\(ext)")
            }
        }
        if let s = dig(post, ["preview", "images", 0, "source", "url"]) as? String, let u = URL(string: unescape(s)) {
            return single(url, .reddit, title: title, url: u, category: .image, name: base + ".jpg")
        }
        throw ResolveError.notAPost("This Reddit post has no video or photo to download.")
    }

    // MARK: - Instagram (public posts & reels via public embed data)

    static func resolveInstagram(_ url: URL) async throws -> Resolution {
        if let viaCobalt = try? await resolveViaCobalt(url, service: "Instagram") { return viaCobalt }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let kindIndex = parts.firstIndex(where: { ["p", "reel", "reels", "tv"].contains($0) }), kindIndex + 1 < parts.count else {
            throw ResolveError.notAPost("Only public Instagram post and reel links work (not stories, highlights or profiles).")
        }
        let code = parts[kindIndex + 1]
        let base = "instagram_\(code)"
        var items: [ResolvedMedia] = []
        if let embed = URL(string: "https://www.instagram.com/p/\(code)/embed/captioned/"), let page = try? await getHTML(embed) {
            let html = page.html
            for (index, raw) in captures(#""video_url"\s*:\s*"([^"]+)""#, in: html).enumerated() {
                if let u = URL(string: unescape(raw)), !items.contains(where: { $0.url == u }) {
                    items.append(ResolvedMedia(url: u, category: .video, suggestedName: "\(base)_\(index + 1).mp4"))
                }
            }
            if items.isEmpty {
                var images = captures(#""display_url"\s*:\s*"([^"]+)""#, in: html)
                if images.isEmpty {
                    for tag in captures(#"(<img[^>]*EmbeddedMediaImage[^>]*>)"#, in: html) {
                        if let src = MediaExtractor.attributes(of: tag)["src"] { images.append(MediaExtractor.decodeEntities(src)) }
                    }
                }
                for (index, raw) in images.enumerated() {
                    if let u = URL(string: unescape(raw)), !isJunk(u), !items.contains(where: { $0.url == u }) {
                        items.append(ResolvedMedia(url: u, category: .image, suggestedName: "\(base)_\(index + 1).jpg"))
                    }
                }
            }
        }
        if items.isEmpty, let postURL = URL(string: "https://www.instagram.com/p/\(code)/"), let page = try? await getHTML(postURL) {
            if let s = metaContent(page.html, keys: ["og:video:secure_url", "og:video:url", "og:video"]).first, let u = URL(string: s) {
                items.append(ResolvedMedia(url: u, category: .video, suggestedName: base + ".mp4"))
            }
        }
        if items.isEmpty { throw ResolveError.privateOrRemoved("Instagram") }
        return Resolution(source: url, service: "Instagram", title: nil, items: items)
    }

    // MARK: - Facebook (public videos)

    static func resolveFacebook(_ url: URL) async throws -> Resolution {
        var target = url
        if (url.host ?? "").contains("fb.watch") || url.path.contains("/share/") {
            target = await finalURL(url)
        }
        let page = try await getHTML(target, ua: desktopUA)
        let patterns = [
            #""browser_native_hd_url"\s*:\s*"([^"]+)""#,
            #""playable_url_quality_hd"\s*:\s*"([^"]+)""#,
            #""browser_native_sd_url"\s*:\s*"([^"]+)""#,
            #""playable_url"\s*:\s*"([^"]+)""#,
            #"hd_src\s*:\s*"([^"]+)""#,
            #"sd_src\s*:\s*"([^"]+)""#
        ]
        if let u = firstURL(patterns: patterns, in: page.html) {
            return single(url, .facebook, title: nil, url: u, category: .video, name: "facebook_video.mp4")
        }
        if let s = metaContent(page.html, keys: ["og:video:secure_url", "og:video:url", "og:video"]).first,
           let u = URL(string: s), !(u.host ?? "").contains("facebook.com") {
            return single(url, .facebook, title: nil, url: u, category: .video, name: "facebook_video.mp4")
        }
        if target.path.contains("photo"), let s = metaContent(page.html, keys: ["og:image"]).first,
           let u = URL(string: s), (u.host ?? "").contains("fbcdn"), !isJunk(u) {
            return single(url, .facebook, title: nil, url: u, category: .image, name: "facebook_photo.jpg")
        }
        throw ResolveError.privateOrRemoved("Facebook")
    }

    // MARK: - YouTube (needs a Cobalt server)

    static func resolveYouTube(_ url: URL) async throws -> Resolution {
        if let viaCobalt = try await resolveViaCobalt(url, service: "YouTube") { return viaCobalt }
        throw ResolveError.needsCobalt("YouTube")
    }

    // MARK: - Snapchat Spotlight (public)

    static func resolveSnapchat(_ url: URL) async throws -> Resolution {
        var target = url
        if url.path.hasPrefix("/t/") || (url.host ?? "").hasPrefix("t.") {
            target = await finalURL(url)
        }
        let page = try await getHTML(target)
        let patterns = [#""contentUrl"\s*:\s*"([^"]+)""#, #""mediaUrl"\s*:\s*"([^"]+)""#, #""snapUrl"\s*:\s*"([^"]+)""#]
        if let u = firstURL(patterns: patterns, in: page.html), !isJunk(u) {
            let category = FileCategory.from(fileExtension: u.pathExtension, mime: nil)
            return single(url, .snapchat, title: nil, url: u, category: category == .other ? .video : category, name: "snapchat_spotlight.mp4")
        }
        if let s = metaContent(page.html, keys: ["og:video:secure_url", "og:video:url", "og:video"]).first, let u = URL(string: s) {
            return single(url, .snapchat, title: nil, url: u, category: .video, name: "snapchat_spotlight.mp4")
        }
        throw ResolveError.privateOrRemoved("Snapchat")
    }

    // MARK: - Pinterest

    static func resolvePinterest(_ url: URL) async throws -> Resolution {
        var target = url
        if (url.host ?? "").contains("pin.it") { target = await finalURL(url) }
        let page = try await getHTML(target)
        let html = unescape(page.html)
        let id = target.pathComponents.filter { $0 != "/" }.last ?? "pin"
        let videos = captures(#"(https://v1\.pinimg\.com/videos/[^"'\s<>\\]+?\.mp4)"#, in: html)
        if let s = videos.first(where: { $0.contains("720p") }) ?? videos.first, let u = URL(string: s) {
            return single(url, .pinterest, title: nil, url: u, category: .video, name: "pinterest_\(id).mp4")
        }
        let originals = captures(#"(https://i\.pinimg\.com/originals/[^"'\s<>\\]+?\.(?:jpg|jpeg|png|gif|webp))"#, in: html)
        if let s = originals.first, let u = URL(string: s) {
            return single(url, .pinterest, title: nil, url: u, category: .image, name: "pinterest_\(id).\(u.pathExtension)")
        }
        if let s = metaContent(page.html, keys: ["og:image"]).first, let u = URL(string: s), (u.host ?? "").contains("pinimg.com"), !isJunk(u) {
            return single(url, .pinterest, title: nil, url: u, category: .image, name: "pinterest_\(id).jpg")
        }
        throw ResolveError.privateOrRemoved("Pinterest")
    }

    // MARK: - Any other public web page or direct file

    static func resolveWeb(_ url: URL) async throws -> Resolution {
        let ext = url.pathExtension.lowercased()
        let direct = FileCategory.from(fileExtension: ext, mime: nil)
        if direct != .other {
            return single(url, .web, title: nil, url: url, category: direct, name: nil)
        }
        let (data, response) = try await MediaExtractor.fetchLimited(url, limit: 3_000_000)
        let mime = (response.mimeType ?? "").lowercased()
        let final = response.url ?? url
        if !mime.contains("html") {
            if isDownloadableMime(mime) || mime.hasPrefix("text/plain") || mime.contains("json") {
                let category = FileCategory.from(fileExtension: final.pathExtension, mime: mime)
                return single(url, .web, title: nil, url: final, category: category, name: nil)
            }
            throw ResolveError.nothingFound(url.host ?? "that link")
        }
        let html = String(decoding: data, as: UTF8.self)
        let title = MediaExtractor.pageTitle(html)
        var items: [ResolvedMedia] = []
        for raw in captures(#""contentUrl"\s*:\s*"([^"]+)""#, in: html) {
            if let u = URL(string: unescape(raw), relativeTo: final)?.absoluteURL, !isJunk(u) {
                let category = FileCategory.from(fileExtension: u.pathExtension, mime: nil)
                if category == .video || category == .audio { items.append(ResolvedMedia(url: u, category: category, suggestedName: nil)) }
            }
        }
        let scan = MediaExtractor.scan(html: html, baseURL: final)
        for media in scan.media where media.category == .video && !items.contains(where: { $0.url == media.url }) {
            items.append(ResolvedMedia(url: media.url, category: .video, suggestedName: nil))
        }
        if items.isEmpty {
            items = scan.media.filter { $0.category == .app || $0.category == .document || $0.category == .audio }
                .map { ResolvedMedia(url: $0.url, category: $0.category, suggestedName: nil) }
        }
        if items.isEmpty {
            let images = scan.media.filter { $0.category == .image }
            let preview = images.filter { $0.source == "Preview image" }
            let chosen = preview.isEmpty ? Array(images.prefix(30)) : [preview[0]]
            items = chosen.map { ResolvedMedia(url: $0.url, category: .image, suggestedName: nil) }
        }
        if items.isEmpty { throw ResolveError.nothingFound(url.host ?? "that page") }
        return Resolution(source: url, service: url.host ?? "Web", title: title, items: Array(items.prefix(30)))
    }

    // MARK: - Optional Cobalt server (user-configured)

    static func resolveViaCobalt(_ url: URL, service: String) async throws -> Resolution? {
        let defaults = SharedConfig.sharedDefaults ?? .standard
        var base = (defaults.string(forKey: SharedConfig.cobaltURLKey) ?? "").trimmed
        guard !base.isEmpty else { return nil }
        if !base.lowercased().hasPrefix("http") { base = "https://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        guard let endpoint = URL(string: base + "/") else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = (defaults.string(forKey: SharedConfig.cobaltKeyKey) ?? "").trimmed
        if !key.isEmpty { req.setValue(key.contains(" ") ? key : "Api-Key \(key)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString, "videoQuality": "1080", "filenameStyle": "basic"])
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ResolveError.cobalt("unexpected response") }
        let status = ((json["status"] as? String) ?? "").lowercased()
        switch status {
        case "redirect", "tunnel", "stream", "success":
            guard let s = json["url"] as? String, let u = URL(string: s) else { throw ResolveError.cobalt("no media URL") }
            let filename = json["filename"] as? String
            let category = filename.map { FileCategory.from(fileExtension: ($0 as NSString).pathExtension, mime: nil) } ?? .video
            return Resolution(source: url, service: service, title: filename, items: [ResolvedMedia(url: u, category: category == .other ? .video : category, suggestedName: filename)])
        case "picker":
            let picker = (json["picker"] as? [[String: Any]]) ?? []
            var items: [ResolvedMedia] = []
            for (index, entry) in picker.enumerated() {
                guard let s = entry["url"] as? String, let u = URL(string: s) else { continue }
                let isPhoto = ((entry["type"] as? String) ?? "") == "photo"
                items.append(ResolvedMedia(url: u, category: isPhoto ? .image : .video, suggestedName: "\(service.lowercased())_\(index + 1).\(isPhoto ? "jpg" : "mp4")"))
            }
            if items.isEmpty { throw ResolveError.cobalt("empty picker") }
            return Resolution(source: url, service: service, title: nil, items: items)
        default:
            let code = ((json["error"] as? [String: Any])?["code"] as? String) ?? (json["text"] as? String) ?? "unknown error"
            throw ResolveError.cobalt(code)
        }
    }
}
