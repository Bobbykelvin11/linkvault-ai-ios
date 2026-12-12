import Foundation

/// Refuses to save web pages, error pages, empty or tiny responses as "downloads".
enum DownloadValidator {
    static func validate(fileAt url: URL, response: URLResponse?, allowWebPage: Bool = false) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw DownloadError.emptyFile }
        if allowWebPage { return }
        let mime = (response?.mimeType ?? "").lowercased()
        var head = ""
        if let handle = try? FileHandle(forReadingFrom: url) {
            let data = handle.readData(ofLength: 1024)
            try? handle.close()
            head = String(decoding: data, as: UTF8.self).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let looksLikeHTML = mime.contains("text/html") || mime.contains("xhtml")
            || head.hasPrefix("<!doctype html") || head.hasPrefix("<html")
            || (head.hasPrefix("<") && head.contains("<head"))
        if looksLikeHTML { throw DownloadError.webPageInsteadOfFile }
        if mime.contains("json"), head.hasPrefix("{"), size < 4096 { throw DownloadError.webPageInsteadOfFile }
        if size < 512 { throw DownloadError.tooSmall(size) }
    }
}
