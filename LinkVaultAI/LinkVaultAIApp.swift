import SwiftUI

@main
struct LinkVaultAIApp: App {
    @StateObject private var store = DownloadStore.shared
    @StateObject private var downloads = DownloadManager()
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(downloads)
                .environmentObject(appState)
        }
    }
}

struct AIRequest: Equatable {
    let id = UUID()
    var itemID: UUID? = nil
    var url: String? = nil
}

@MainActor
final class AppState: ObservableObject {
    enum Tab: Hashable { case download, library, ai }

    @Published var tab: Tab = .download
    @Published var aiRequest: AIRequest?

    func askAI(about item: DownloadItem) {
        aiRequest = AIRequest(itemID: item.id)
        tab = .ai
    }

    func askAI(aboutURL text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        aiRequest = AIRequest(url: trimmed)
        tab = .ai
    }
}

struct ContentView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        TabView(selection: $appState.tab) {
            DownloaderView()
                .tabItem { Label("Download", systemImage: "arrow.down.circle") }
                .tag(AppState.Tab.download)
            LibraryView()
                .tabItem { Label("Library", systemImage: "folder") }
                .tag(AppState.Tab.library)
            AIAssistantView()
                .tabItem { Label("AI", systemImage: "sparkles") }
                .tag(AppState.Tab.ai)
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
