import Foundation
import UIKit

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

enum InspectResult {
    case directFile(URL, String?)
    case page(PageScan)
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

    /// Resolves a link (TikTok, X, Reddit, Instagram, Facebook, YouTube via Cobalt, Snapchat, Pinterest,
    /// direct files and public web pages) into real media URLs.
    nonisolated func inspect(_ url: URL) async throws -> InspectResult {
        let resolution = try await MediaResolver.resolve(url)
        if resolution.items.count == 1, let only = resolution.items.first {
            return .directFile(only.url, only.suggestedName)
        }
        let media = resolution.items.map { ExtractedMedia(url: $0.url, category: $0.category, source: resolution.service, suggestedName: $0.suggestedName) }
        return .page(PageScan(pageURL: url, title: resolution.title, media: media))
    }

    func download(_ url: URL, suggestedName: String? = nil, allowWebPage: Bool = false) {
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
                self?.finish(id: id, sourceURL: url, preferredName: suggestedName, allowWebPage: allowWebPage, staged: stagedURL, response: response, error: finalError)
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

    /// Used for links handed over by the Share Extension when App Groups are unavailable.
    func downloadResolving(_ url: URL) {
        Task {
            do {
                let resolution = try await MediaResolver.resolve(url)
                for item in resolution.items.prefix(20) {
                    download(item.url, suggestedName: item.suggestedName)
                }
            } catch {
                lastMessage = "Couldn't get the shared link: \(error.localizedDescription)"
            }
        }
    }

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
    }

    private func updateProgress(id: UUID, received: Int64, expected: Int64) {
        guard let index = active.firstIndex(where: { $0.id == id }) else { return }
        active[index].received = received
        active[index].expected = expected
    }

    private func finish(id: UUID, sourceURL: URL, preferredName: String?, allowWebPage: Bool, staged: URL?, response: URLResponse?, error: Error?) {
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
        do {
            try DownloadValidator.validate(fileAt: staged, response: response, allowWebPage: allowWebPage)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            lastMessage = error.localizedDescription
            return
        }

        let mime = response?.mimeType
        let name = FileNaming.fileName(suggested: preferredName ?? response?.suggestedFilename, url: response?.url ?? sourceURL, mime: mime)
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
        IncomingDownloads.autoSaveIfNeeded(item)

        if category == .image || category == .video {
            Task {
                let tags = await OnDeviceAI.quickTags(for: item)
                if !tags.isEmpty { DownloadStore.shared.setTags(tags, for: item.id) }
            }
        }
    }
}

