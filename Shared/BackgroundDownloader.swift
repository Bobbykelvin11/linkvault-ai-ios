import Foundation
import UIKit
import UserNotifications

enum SharedConfig {
    static let appGroupID = "group.com.bobbymedia.linkvaultai"
    static let backgroundSessionID = "com.bobbymedia.linkvaultai.bgdownload"
    /// Each share gets its own background session so two extension processes never fight over one identifier.
    static let extensionSessionPrefix = "com.bobbymedia.linkvaultai.bgdownload.share."
    static let notifyKey = "notifyOnShareDownload"
    static let cobaltURLKey = "cobalt.url"
    static let cobaltKeyKey = "cobalt.apiKey"

    /// nil when the installed signature has no App Group entitlement.
    static var groupContainer: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var sharedInbox: URL? {
        guard let container = groupContainer else { return nil }
        let dir = container.appendingPathComponent("Inbox", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var sharedDefaults: UserDefaults? {
        groupContainer == nil ? nil : UserDefaults(suiteName: appGroupID)
    }
}

struct DownloadMeta: Codable {
    var source: String
    var resolved: String
    var name: String?
}

struct InboxEntry: Codable {
    var meta: DownloadMeta
    var mime: String?
    var suggestedName: String?
    var fileName: String
    var createdAt: Date
}

/// Background URLSession downloads shared by the app and the Share Extension.
final class BackgroundDownloader: NSObject, URLSessionDownloadDelegate {
    enum Role { case app, shareExtension }

    static let shared = BackgroundDownloader()

    var role: Role = .app
    /// Called on the session queue after the finished file was moved to a safe staging location.
    var onFileReady: ((URL, DownloadMeta, URLResponse?) -> Void)?
    var onFailure: ((DownloadMeta, Error) -> Void)?

    private var sessions: [String: URLSession] = [:]
    private var completionHandlers: [String: () -> Void] = [:]
    private let lock = NSLock()

    func session(identifier: String) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[identifier] { return existing }
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        if SharedConfig.groupContainer != nil {
            config.sharedContainerIdentifier = SharedConfig.appGroupID
        }
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        sessions[identifier] = session
        return session
    }

    @discardableResult
    func start(_ url: URL, source: URL, name: String?, identifier: String) -> URLSessionDownloadTask {
        var request = URLRequest(url: url)
        request.setValue(kUserAgent, forHTTPHeaderField: "User-Agent")
        let task = session(identifier: identifier).downloadTask(with: request)
        let meta = DownloadMeta(source: source.absoluteString, resolved: url.absoluteString, name: name)
        if let data = try? JSONEncoder().encode(meta) {
            task.taskDescription = String(decoding: data, as: UTF8.self)
        }
        task.resume()
        return task
    }

    /// Number of tasks iOS has accepted for this session (used to confirm the download really started).
    func taskCount(identifier: String) async -> Int {
        await session(identifier: identifier).allTasks.count
    }

    /// Called from application(_:handleEventsForBackgroundURLSession:completionHandler:).
    func handleEvents(identifier: String, completion: @escaping () -> Void) {
        lock.lock()
        completionHandlers[identifier] = completion
        lock.unlock()
        _ = session(identifier: identifier)
    }

    private func meta(for task: URLSessionTask) -> DownloadMeta {
        if let text = task.taskDescription, let data = text.data(using: .utf8),
           let meta = try? JSONDecoder().decode(DownloadMeta.self, from: data) {
            return meta
        }
        let url = task.originalRequest?.url?.absoluteString ?? ""
        return DownloadMeta(source: url, resolved: url, name: nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let meta = meta(for: downloadTask)
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            onFailure?(meta, DownloadError.httpStatus(http.statusCode))
            return
        }
        let stagingDir: URL
        if role == .shareExtension, let inbox = SharedConfig.sharedInbox {
            stagingDir = inbox
        } else {
            stagingDir = FileManager.default.temporaryDirectory
        }
        let staged = stagingDir.appendingPathComponent(UUID().uuidString + ".download")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            try DownloadValidator.validate(fileAt: staged, response: downloadTask.response)
            onFileReady?(staged, meta, downloadTask.response)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            onFailure?(meta, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        onFailure?(meta(for: task), error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        lock.lock()
        let handler = completionHandlers.removeValue(forKey: identifier)
        lock.unlock()
        DispatchQueue.main.async { handler?() }
    }
}

/// Written by the Share Extension when it is still alive at the end of a download;
/// the main app moves these into its Library the next time it becomes active.
enum InboxWriter {
    static func store(staged: URL, meta: DownloadMeta, response: URLResponse?) {
        guard let inbox = SharedConfig.sharedInbox else { return }
        let entry = InboxEntry(meta: meta, mime: response?.mimeType, suggestedName: response?.suggestedFilename, fileName: staged.lastPathComponent, createdAt: Date())
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: inbox.appendingPathComponent(staged.lastPathComponent + ".json"), options: .atomic)
        }
        let name = FileNaming.fileName(suggested: response?.suggestedFilename ?? meta.name, url: URL(string: meta.resolved) ?? inbox, mime: response?.mimeType)
        LocalNotifier.post(title: "Downloaded ✅", body: "\(name) is in LinkVault AI")
    }
}

/// Without App Groups the extension can't write into the app's container, so links are queued on a
/// named pasteboard (shared by apps from the same developer team) and the app downloads them on next open.
enum HandoffQueue {
    private static let pasteboardType = "com.bobbymedia.linkvaultai.handoff-queue"

    private static var board: UIPasteboard? {
        UIPasteboard(name: UIPasteboard.Name("com.bobbymedia.linkvaultai.handoff"), create: true)
    }

    static func pending() -> [String] {
        guard let data = board?.data(forPasteboardType: pasteboardType),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }

    static func enqueue(_ url: URL) {
        var list = pending()
        if !list.contains(url.absoluteString) { list.append(url.absoluteString) }
        write(list)
    }

    static func drain() -> [URL] {
        let list = pending()
        if !list.isEmpty { write([]) }
        return list.compactMap { URL(string: $0) }
    }

    private static func write(_ list: [String]) {
        guard let board, let data = try? JSONEncoder().encode(list) else { return }
        board.setData(data, forPasteboardType: pasteboardType)
    }
}

enum LocalNotifier {
    static var enabled: Bool {
        (SharedConfig.sharedDefaults ?? .standard).object(forKey: SharedConfig.notifyKey) as? Bool ?? true
    }

    static func post(title: String, body: String) {
        guard enabled else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
