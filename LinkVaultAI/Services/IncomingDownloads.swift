import Foundation
import UIKit

enum AppSettings {
    static let autoSavePhotosKey = "autoSaveToPhotos"
}

extension PhotoSaver {
    static func save(_ item: DownloadItem) async throws {
        try await save(fileURL: item.fileURL, isVideo: item.category == .video)
    }
}

/// Finalizes downloads started by the Share Extension: moves them into Documents/Downloads
/// (Library tab + Files app), records them in history, notifies and optionally saves to Photos.
enum IncomingDownloads {
    private static var configured = false

    static func configure() {
        guard !configured else { return }
        configured = true
        let downloader = BackgroundDownloader.shared
        downloader.role = .app
        downloader.onFileReady = { staged, meta, response in
            finalize(staged: staged, meta: meta, mime: response?.mimeType, suggestedName: response?.suggestedFilename, notify: true)
        }
        downloader.onFailure = { meta, error in
            LocalNotifier.post(title: "Download failed", body: "\(URL(string: meta.source)?.host ?? "Link"): \(error.localizedDescription)")
        }
    }

    static func finalize(staged: URL, meta: DownloadMeta, mime: String?, suggestedName: String?, notify: Bool) {
        let resolved = URL(string: meta.resolved) ?? URL(string: meta.source) ?? AppPaths.downloads
        let name = FileNaming.fileName(suggested: meta.name ?? suggestedName, url: resolved, mime: mime)
        let destination = FileNaming.uniqueDestination(for: name)
        do {
            try FileManager.default.moveItem(at: staged, to: destination)
        } catch {
            return
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let item = DownloadItem(
            id: UUID(),
            sourceURL: meta.source,
            fileName: destination.lastPathComponent,
            mimeType: mime,
            byteCount: size,
            category: FileCategory.from(fileExtension: destination.pathExtension, mime: mime),
            createdAt: Date(),
            tags: [],
            extractedText: nil,
            summary: nil
        )
        Task { @MainActor in
            DownloadStore.shared.add(item)
            autoSaveIfNeeded(item)
            if item.category == .image || item.category == .video {
                let tags = await OnDeviceAI.quickTags(for: item)
                if !tags.isEmpty { DownloadStore.shared.setTags(tags, for: item.id) }
            }
        }
        if notify {
            LocalNotifier.post(title: "Downloaded \(item.category.title.lowercased()) ✅", body: "\(item.fileName) is in your LinkVault AI Library")
        }
    }

    /// Picks up files the Share Extension finished while it was still running.
    static func importInbox() {
        guard let inbox = SharedConfig.sharedInbox else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        for json in files where json.pathExtension == "json" {
            guard let data = try? Data(contentsOf: json),
                  let entry = try? JSONDecoder().decode(InboxEntry.self, from: data) else {
                try? FileManager.default.removeItem(at: json)
                continue
            }
            let staged = inbox.appendingPathComponent(entry.fileName)
            if FileManager.default.fileExists(atPath: staged.path) {
                finalize(staged: staged, meta: entry.meta, mime: entry.mime, suggestedName: entry.suggestedName, notify: false)
            }
            try? FileManager.default.removeItem(at: json)
        }
    }

    @MainActor
    static func autoSaveIfNeeded(_ item: DownloadItem) {
        guard UserDefaults.standard.bool(forKey: AppSettings.autoSavePhotosKey),
              item.category == .image || item.category == .video else { return }
        Task { try? await PhotoSaver.save(item) }
    }
}
