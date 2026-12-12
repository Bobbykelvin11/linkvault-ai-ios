import Photos
import SwiftUI
import UIKit
import UserNotifications

struct DownloaderView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var appState: AppState
    @State private var linkText = ""
    @State private var isWorking = false
    @State private var scan: PageScan?
    @State private var selected = Set<String>()
    @State private var errorText: String?
    @State private var filter: LibraryFilter = .all
    @FocusState private var fieldFocused: Bool
    @AppStorage(AppSettings.autoSavePhotosKey) private var autoSavePhotos = false
    @AppStorage(SharedConfig.notifyKey, store: SharedConfig.sharedDefaults) private var notifyShares = true
    @AppStorage(SharedConfig.cobaltURLKey, store: SharedConfig.sharedDefaults) private var cobaltURL = ""
    @AppStorage(SharedConfig.cobaltKeyKey, store: SharedConfig.sharedDefaults) private var cobaltKey = ""

    private var trimmedLink: String { linkText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleMedia: [ExtractedMedia] {
        guard let scan else { return [] }
        return scan.media.filter { filter.matches($0.category) }
    }

    var body: some View {
        NavigationStack {
            List {
                linkSection
                if let errorText {
                    Section {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                    }
                }
                if let message = downloads.lastMessage {
                    Section {
                        HStack(alignment: .top) {
                            Label(message, systemImage: "info.circle").font(.subheadline)
                            Spacer()
                            Button { downloads.lastMessage = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                if !downloads.active.isEmpty { activeSection }
                if let scan { scanSection(scan) }
                shareSection
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("LinkVault AI")
        }
    }

    private var linkSection: some View {
        Section {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    TextField("Paste any public link…", text: $linkText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($fieldFocused)
                        .submitLabel(.go)
                        .onSubmit { go() }
                    if !linkText.isEmpty {
                        Button {
                            linkText = ""
                            scan = nil
                            errorText = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack {
                    Button { paste() } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                        .buttonStyle(.bordered)
                    Button { appState.askAI(aboutURL: trimmedLink) } label: { Label("Ask AI", systemImage: "sparkles") }
                        .buttonStyle(.bordered)
                        .disabled(trimmedLink.isEmpty)
                    Spacer()
                    Button { go() } label: {
                        if isWorking {
                            ProgressView().frame(width: 60)
                        } else {
                            Label("Get", systemImage: "arrow.down.circle.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking || trimmedLink.isEmpty)
                }
            }
            .padding(.vertical, 4)
        } footer: {
            Text("Paste a direct file link (video, photo, IPA, APK, PDF, ZIP, MP3…) or a public web page and LinkVault finds the media on it. Private, paywalled or DRM-protected content isn't supported.")
        }
    }

    private var shareSection: some View {
        Section {
            Toggle("Auto-save downloaded media to Photos", isOn: $autoSavePhotos)
                .onChange(of: autoSavePhotos) { isOn in
                    if isOn { Task { _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly) } }
                }
            Toggle("Notify when share downloads finish", isOn: $notifyShares)
                .onChange(of: notifyShares) { isOn in
                    if isOn { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                }
            VStack(alignment: .leading, spacing: 6) {
                Text("Cobalt server (optional)").font(.footnote).foregroundStyle(.secondary)
                TextField("https://your-cobalt-instance.example", text: $cobaltURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Cobalt API key (if your server needs one)", text: $cobaltKey)
            }
            if SharedConfig.groupContainer != nil {
                Label("Background share downloads: ready", systemImage: "checkmark.seal.fill")
                    .font(.footnote).foregroundStyle(.green)
            } else {
                Label("Background share downloads limited: this install's signature has no App Group, so shared links download while the popup is open or when you next open LinkVault.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("Share from any app")
        } footer: {
            Text("In TikTok, Safari, X or any app tap Share → LinkVault AI. A small popup starts the download in the background and closes by itself — you stay in the app you're using. Finished files appear in Library and in the Files app. Works with public TikTok, X, Reddit, Instagram, Facebook, Snapchat Spotlight, Pinterest and web links. YouTube (and a backup for the others) needs your own Cobalt server URL above.")
        }
    }

    private var activeSection: some View {
        Section("Downloading") {
            ForEach(downloads.active) { download in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(download.fileName).font(.subheadline).lineLimit(1)
                        Spacer()
                        Button { downloads.cancel(download.id) } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.borderless)
                    }
                    if download.expected > 0 {
                        ProgressView(value: download.fraction)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text(download.progressText).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private func scanSection(_ scan: PageScan) -> some View {
        Section {
            if scan.media.isEmpty {
                Text("No public images, videos or files were found on this page. Some sites only load media after sign-in or protect it.")
                    .font(.subheadline)
                Button { downloads.download(scan.pageURL, allowWebPage: true) } label: { Label("Save the page itself", systemImage: "doc.text") }
            } else {
                Picker("Type", selection: $filter) {
                    ForEach(LibraryFilter.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                HStack {
                    Button(selected.isEmpty ? "Select all" : "Clear") {
                        if selected.isEmpty {
                            selected = Set(visibleMedia.map { $0.id })
                        } else {
                            selected.removeAll()
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button { downloadBatch() } label: {
                        Label(selected.isEmpty ? "Download All (\(visibleMedia.count))" : "Download \(selected.count)", systemImage: "square.and.arrow.down.on.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(visibleMedia.isEmpty)
                }
                ForEach(visibleMedia) { media in
                    MediaRow(
                        media: media,
                        isSelected: selected.contains(media.id),
                        toggle: { toggle(media) },
                        download: { downloads.download(media.url, suggestedName: media.suggestedName) }
                    )
                }
            }
        } header: {
            Text(scan.title ?? scan.pageURL.host ?? "Web page").lineLimit(2)
        } footer: {
            Text("\(scan.media.count) item(s) found on \(scan.pageURL.host ?? "this page").")
        }
    }

    private func paste() {
        if let text = UIPasteboard.general.string {
            linkText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let url = UIPasteboard.general.url {
            linkText = url.absoluteString
        }
        if !trimmedLink.isEmpty { go() }
    }

    private func toggle(_ media: ExtractedMedia) {
        if selected.contains(media.id) {
            selected.remove(media.id)
        } else {
            selected.insert(media.id)
        }
    }

    private func downloadBatch() {
        let targets = selected.isEmpty ? visibleMedia : visibleMedia.filter { selected.contains($0.id) }
        for media in targets { downloads.download(media.url, suggestedName: media.suggestedName) }
        selected.removeAll()
    }

    private func go() {
        errorText = nil
        guard let url = DownloadManager.normalizedURL(from: linkText) else {
            errorText = DownloadError.invalidURL.localizedDescription
            return
        }
        linkText = url.absoluteString
        fieldFocused = false
        isWorking = true
        scan = nil
        selected.removeAll()
        filter = .all
        Task {
            do {
                let result = try await downloads.inspect(url)
                switch result {
                case .directFile(let fileURL, let name):
                    downloads.download(fileURL, suggestedName: name)
                case .page(let pageScan):
                    scan = pageScan
                }
            } catch {
                errorText = error.localizedDescription
            }
            isWorking = false
        }
    }
}

struct MediaRow: View {
    let media: ExtractedMedia
    let isSelected: Bool
    let toggle: () -> Void
    let download: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").font(.title3)
            }
            .buttonStyle(.borderless)
            thumb
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(media.displayName).font(.subheadline).lineLimit(2)
                Text("\(media.category.title) • \(media.source)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(media.url.host ?? "").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: download) {
                Image(systemName: "arrow.down.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private var thumb: some View {
        if media.category == .image {
            AsyncImage(url: media.url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Color(.tertiarySystemFill)
            Image(systemName: media.category.icon).foregroundStyle(.secondary)
        }
    }
}
