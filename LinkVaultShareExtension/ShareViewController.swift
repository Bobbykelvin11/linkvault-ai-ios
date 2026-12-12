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

    func start(with items: [NSExtensionItem]) async {
        guard !started else { return }
        started = true
        guard let link = await ShareInput.findURL(in: items) else {
            fail("No link found in what you shared.")
            return
        }
        message = "Finding the media on \(link.host ?? "this link")…"
        let target: MediaResolver.Target
        do {
            target = try await MediaResolver.resolve(link)
        } catch {
            fail(error.localizedDescription)
            return
        }
        if SharedConfig.groupContainer != nil {
            BackgroundDownloader.shared.start(target.url, source: link, name: nil, identifier: SharedConfig.extensionSessionPrefix + UUID().uuidString)
            icon = "arrow.down.circle.fill"
            busy = false
            message = "Downloading in background…\nKeep scrolling — it'll appear in LinkVault AI."
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            close()
        } else {
            await fallbackDownload(target)
        }
    }

    /// No App Group in this signature: download in-process while the popup is open,
    /// and queue the link so the app adds it to the Library on next open.
    private func fallbackDownload(_ target: MediaResolver.Target) async {
        HandoffQueue.enqueue(target.url)
        icon = "arrow.down.circle"
        busy = true
        message = "Downloading… keep this open for a moment.\n(This install's signature has no App Group, so full background mode is off.)"
        do {
            var request = URLRequest(url: target.url)
            request.setValue(kUserAgent, forHTTPHeaderField: "User-Agent")
            let (temp, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw DownloadError.httpStatus(http.statusCode)
            }
            let name = FileNaming.fileName(suggested: response.suggestedFilename, url: response.url ?? target.url, mime: response.mimeType)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let local = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: temp, to: local)
            let category = FileCategory.from(fileExtension: local.pathExtension, mime: response.mimeType)
            if category == .image || category == .video {
                try await PhotoSaver.save(fileURL: local, isVideo: category == .video)
                icon = "checkmark.circle.fill"
                message = "Saved \(name) to Photos ✅\nIt'll also be added to LinkVault AI when you open it."
            } else {
                icon = "tray.and.arrow.down.fill"
                message = "\(name) is queued — open LinkVault AI and it'll download into your Library."
            }
            busy = false
            showDone = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            close()
        } catch {
            fail("Couldn't finish here (\(error.localizedDescription)). The link is queued — open LinkVault AI to download it.")
        }
    }

    private func fail(_ text: String) {
        failed = true
        busy = false
        icon = "exclamationmark.triangle.fill"
        message = text
        showDone = true
    }
}

enum ShareInput {
    static func findURL(in items: [NSExtensionItem]) async -> URL? {
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let value = await load(provider, UTType.url.identifier),
                   let url = link(from: value) {
                    return url
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let value = await load(provider, UTType.plainText.identifier),
                   let url = link(from: value) {
                    return url
                }
            }
            if let text = item.attributedContentText?.string, let url = LinkDetector.firstLink(in: text) {
                return url
            }
        }
        return nil
    }

    private static func link(from value: NSSecureCoding) -> URL? {
        if let url = value as? URL {
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" { return url }
            return nil
        }
        if let text = value as? String { return LinkDetector.firstLink(in: text) }
        if let attributed = value as? NSAttributedString { return LinkDetector.firstLink(in: attributed.string) }
        if let data = value as? Data, let text = String(data: data, encoding: .utf8) { return LinkDetector.firstLink(in: text) }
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
                if model.busy {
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
