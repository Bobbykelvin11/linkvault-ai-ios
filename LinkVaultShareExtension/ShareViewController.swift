import SwiftUI
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var model: ShareModel!
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let model = ShareModel()
        self.model = model
        model.close = { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
        let host = UIHostingController(rootView: ShareCardView(model: model))
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        Task { await model.start(with: items) }
    }
}

@MainActor
final class ShareModel: ObservableObject {
    @Published var message = "Reading link…"
    @Published var icon = "link"
    @Published var busy = true
    @Published var failed = false
    @Published var showDone = false
    @Published var progress: Double?
    var close: () -> Void = {}
    private var started = false

    init() {
        let downloader = BackgroundDownloader.shared
        downloader.role = .shareExtension
        downloader.onFileReady = { staged, meta, response in
            InboxWriter.store(staged: staged, meta: meta, response: response)
        }
        downloader.onFailure = { _, error in
            LocalNotifier.post(title: "LinkVault download failed", body: error.localizedDescription)
        }
    }

    /// The popup stays open until the link is fully resolved AND the background task is
    /// confirmed by iOS — only then does it dismiss, so nothing gets killed mid-way.
    func start(with items: [NSExtensionItem]) async {
        guard !started else { return }
        started = true
        guard let link = await ShareInput.findURL(in: items) else {
            fail("No link found in what you shared. Try Copy Link and paste it into LinkVault AI.")
            return
        }
        let service = MediaResolver.service(for: link.host ?? "")
        message = service == .web ? "Finding the file…" : "Finding \(service.rawValue) media…"
        let resolution: Resolution
        do {
            resolution = try await MediaResolver.resolve(link)
        } catch {
            fail(error.localizedDescription)
            return
        }
        let items = Array(resolution.items.prefix(20))
        if SharedConfig.groupContainer != nil {
            let identifier = SharedConfig.extensionSessionPrefix + UUID().uuidString
            for item in items {
                BackgroundDownloader.shared.start(item.url, source: link, name: item.suggestedName, identifier: identifier)
            }
            let accepted = await BackgroundDownloader.shared.taskCount(identifier: identifier)
            if accepted == 0 {
                await fallbackDownload(items, source: link)
                return
            }
            icon = "checkmark.circle.fill"
            busy = false
            message = "Downloading \(describe(items)) in background ✓\nKeep watching — it'll appear in LinkVault AI."
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            close()
        } else {
            await fallbackDownload(items, source: link)
        }
    }

    private func describe(_ items: [ResolvedMedia]) -> String {
        let videos = items.filter { $0.category == .video }.count
        let photos = items.filter { $0.category == .image }.count
        if items.count == 1 { return videos == 1 ? "1 video" : (photos == 1 ? "1 photo" : "1 file") }
        if videos == items.count { return "\(videos) videos" }
        if photos == items.count { return "\(photos) photos" }
        return "\(items.count) files"
    }

    /// No App Group in this install's signature: download inside the popup with a progress bar,
    /// save media to Photos, and queue the link so LinkVault AI adds it to the Library on next open.
    private func fallbackDownload(_ items: [ResolvedMedia], source: URL) async {
        HandoffQueue.enqueue(source)
        icon = "arrow.down.circle"
        busy = false
        var saved = 0
        var lastError: Error?
        for (index, item) in items.enumerated() {
            message = "Downloading \(index + 1) of \(items.count)… keep this open.\n(This install's signature has no App Group, so full background mode is off.)"
            progress = 0
            do {
                let (staged, response) = try await ForegroundDownload.run(item.url) { [weak self] value in
                    Task { @MainActor in self?.progress = value }
                }
                do {
                    try DownloadValidator.validate(fileAt: staged, response: response)
                } catch {
                    try? FileManager.default.removeItem(at: staged)
                    throw error
                }
                let name = FileNaming.fileName(suggested: item.suggestedName ?? response.suggestedFilename, url: response.url ?? item.url, mime: response.mimeType)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let local = folder.appendingPathComponent(name)
                try FileManager.default.moveItem(at: staged, to: local)
                let category = FileCategory.from(fileExtension: local.pathExtension, mime: response.mimeType)
                if category == .image || category == .video {
                    try await PhotoSaver.save(fileURL: local, isVideo: category == .video)
                    saved += 1
                }
            } catch {
                lastError = error
            }
        }
        progress = nil
        if saved > 0 {
            icon = "checkmark.circle.fill"
            message = "Saved \(saved) to Photos ✅\nLinkVault AI will also add it to your Library when you open it."
        } else if let lastError {
            fail("\(lastError.localizedDescription)\nThe link is queued — open LinkVault AI to try again.")
            return
        } else {
            icon = "tray.and.arrow.down.fill"
            message = "Queued — open LinkVault AI and it'll download into your Library."
        }
        showDone = true
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        close()
    }

    private func fail(_ text: String) {
        failed = true
        busy = false
        progress = nil
        icon = "exclamationmark.triangle.fill"
        message = text
        showDone = true
    }
}

final class ObservationBox {
    var observation: NSKeyValueObservation?
}

enum ForegroundDownload {
    static func run(_ url: URL, onProgress: @escaping (Double) -> Void) async throws -> (URL, URLResponse) {
        var request = URLRequest(url: url)
        request.setValue(kUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60
        let box = ObservationBox()
        defer { box.observation?.invalidate() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, URLResponse), Error>) in
            let task = URLSession.shared.downloadTask(with: request) { temp, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let temp, let response else {
                    continuation.resume(throwing: DownloadError.noFile)
                    return
                }
                let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                do {
                    try FileManager.default.moveItem(at: temp, to: staged)
                    continuation.resume(returning: (staged, response))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            box.observation = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
                onProgress(progress.fractionCompleted)
            }
            task.resume()
        }
    }
}

enum ShareInput {
    static func findURL(in items: [NSExtensionItem]) async -> URL? {
        let preferred = [UTType.url.identifier, UTType.plainText.identifier, UTType.text.identifier, UTType.propertyList.identifier]
        for item in items {
            for provider in item.attachments ?? [] {
                var types = preferred.filter { provider.hasItemConformingToTypeIdentifier($0) }
                let extra = provider.registeredTypeIdentifiers.filter { type in
                    let lower = type.lowercased()
                    return !types.contains(type) && !lower.contains("image") && !lower.contains("movie") && !lower.contains("video") && !lower.contains("audio")
                }
                types += extra
                for type in types {
                    if let value = await load(provider, type), let url = link(fromAny: value) {
                        return url
                    }
                }
            }
            if let text = item.attributedContentText?.string, let url = LinkDetector.firstLink(in: text) { return url }
            if let text = item.attributedTitle?.string, let url = LinkDetector.firstLink(in: text) { return url }
        }
        return nil
    }

    static func link(fromAny value: Any) -> URL? {
        if let url = value as? URL {
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" { return url }
            if url.isFileURL, let text = try? String(contentsOf: url, encoding: .utf8) { return LinkDetector.firstLink(in: text) }
            return nil
        }
        if let text = value as? String { return LinkDetector.firstLink(in: text) }
        if let attributed = value as? NSAttributedString { return LinkDetector.firstLink(in: attributed.string) }
        if let dict = value as? [AnyHashable: Any] {
            if let results = dict[NSExtensionJavaScriptPreprocessingResultsKey], let url = link(fromAny: results) { return url }
            for key in ["URL", "url", "link", "href"] {
                if let v = dict[key], let url = link(fromAny: v) { return url }
            }
            for v in dict.values { if let url = link(fromAny: v) { return url } }
            return nil
        }
        if let array = value as? [Any] {
            for v in array { if let url = link(fromAny: v) { return url } }
            return nil
        }
        if let data = value as? Data {
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
               !(plist is Data), let url = link(fromAny: plist) {
                return url
            }
            if let text = String(data: data, encoding: .utf8) { return LinkDetector.firstLink(in: text) }
        }
        return nil
    }

    private static func load(_ provider: NSItemProvider, _ type: String) async -> NSSecureCoding? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }
}

struct ShareCardView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { model.close() }
            VStack(spacing: 14) {
                HStack {
                    Image(systemName: "sparkles")
                    Text("LinkVault AI").font(.headline)
                    Spacer()
                    Button { model.close() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                    }
                }
                Image(systemName: model.icon)
                    .font(.system(size: 42))
                    .foregroundStyle(model.failed ? Color.orange : Color.accentColor)
                Text(model.message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                if let progress = model.progress {
                    ProgressView(value: progress)
                } else if model.busy {
                    ProgressView()
                }
                if model.showDone {
                    Button("Done") { model.close() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding()
        }
    }
}
