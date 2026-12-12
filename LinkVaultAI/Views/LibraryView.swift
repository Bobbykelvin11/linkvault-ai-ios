import AVKit
import QuickLook
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var store: DownloadStore
    @State private var filter: LibraryFilter = .all
    @State private var search = ""

    private var filtered: [DownloadItem] {
        store.items.filter { item in
            guard filter.matches(item.category) else { return false }
            guard !search.isEmpty else { return true }
            return item.fileName.localizedCaseInsensitiveContains(search) || item.tags.contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Filter", selection: $filter) {
                    ForEach(LibraryFilter.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if filtered.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "tray").font(.system(size: 44)).foregroundStyle(.secondary)
                        Text(store.items.isEmpty ? "No downloads yet" : "Nothing in this category").font(.headline)
                        Text("Paste a link in the Download tab.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    List {
                        ForEach(filtered) { item in
                            NavigationLink(value: item.id) {
                                LibraryRow(item: item)
                            }
                        }
                        .onDelete { offsets in
                            let doomed = offsets.map { filtered[$0] }
                            for item in doomed { store.delete(item) }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { store.refresh() }
                }
            }
            .navigationTitle("Library")
            .searchable(text: $search, prompt: "Search files or AI tags")
            .navigationDestination(for: UUID.self) { id in
                if let item = store.items.first(where: { $0.id == id }) {
                    ItemDetailView(item: item)
                } else {
                    Text("This file was removed.").foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct LibraryRow: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 12) {
            FileThumbnail(item: item)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.fileName).font(.subheadline).lineLimit(2)
                Text("\(item.category.title) • \(item.sizeText) • \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !item.tags.isEmpty {
                    Text(item.tags.prefix(4).map { "#" + $0.replacingOccurrences(of: " ", with: "") }.joined(separator: " "))
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct FileThumbnail: View {
    let item: DownloadItem
    var size: CGFloat = 56
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: item.category.icon).font(.title3).foregroundStyle(.secondary)
            }
            if item.category == .video {
                Image(systemName: "play.fill")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(5)
                    .background(Color.black.opacity(0.5), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: item.id) {
            image = await OnDeviceAI.thumbnail(for: item, maxPixel: 200)
        }
    }
}

struct ItemDetailView: View {
    let item: DownloadItem
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var store: DownloadStore
    @Environment(\.dismiss) private var dismiss
    @State private var status: String?
    @State private var saving = false
    @State private var previewURL: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PreviewPane(item: item)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.fileName).font(.headline)
                    Text("\(item.category.title) • \(item.sizeText) • \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let host = URL(string: item.sourceURL)?.host {
                        Text("From \(host)").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !item.tags.isEmpty {
                    Text(item.tags.map { "#" + $0.replacingOccurrences(of: " ", with: "") }.joined(separator: "  "))
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                }
                if let summary = item.summary, !summary.isEmpty {
                    Text(summary).font(.footnote).padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                }

                VStack(spacing: 10) {
                    Button { appState.askAI(about: item) } label: {
                        Label("Ask AI about this file", systemImage: "sparkles").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if item.category == .image || item.category == .video {
                        Button { saveToPhotos() } label: {
                            Label(saving ? "Saving…" : "Save to Photos", systemImage: "photo.on.rectangle.angled").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(saving)
                    }

                    ShareLink(item: item.fileURL) {
                        Label("Share / Save to Files", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    if item.category == .document || item.category == .other || item.category == .audio {
                        Button { previewURL = item.fileURL } label: {
                            Label("Quick Look", systemImage: "eye").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(role: .destructive) {
                        store.delete(item)
                        dismiss()
                    } label: {
                        Label("Delete", systemImage: "trash").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)

                if let status {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                if item.category == .app {
                    Text(OnDeviceAI.appDetails(item).joined(separator: "\n"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .navigationTitle(item.category.title)
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($previewURL)
    }

    private func saveToPhotos() {
        saving = true
        status = nil
        Task {
            do {
                try await PhotoSaver.save(item)
                status = "✅ Saved to Photos."
            } catch {
                status = "Couldn't save: \(error.localizedDescription)"
            }
            saving = false
        }
    }
}

struct PreviewPane: View {
    let item: DownloadItem
    @State private var player: AVPlayer?
    @State private var image: UIImage?

    var body: some View {
        Group {
            switch item.category {
            case .image:
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 220)
                }
            case .video, .audio:
                VideoPlayer(player: player)
                    .frame(height: item.category == .audio ? 120 : 320)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            default:
                VStack(spacing: 8) {
                    Image(systemName: item.category.icon).font(.system(size: 60)).foregroundStyle(.secondary)
                    Text(item.fileExtension.uppercased()).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: item.id) {
            if item.category == .image {
                image = await OnDeviceAI.thumbnail(for: item, maxPixel: 2048)
            }
            if (item.category == .video || item.category == .audio) && player == nil {
                player = AVPlayer(url: item.fileURL)
            }
        }
        .onDisappear { player?.pause() }
    }
}
