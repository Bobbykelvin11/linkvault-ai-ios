import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        IncomingDownloads.configure()
        UNUserNotificationCenter.current().delegate = self
        if LocalNotifier.enabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        return true
    }

    /// iOS wakes the app here when a Share Extension background download finishes.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        IncomingDownloads.configure()
        BackgroundDownloader.shared.handleEvents(identifier: identifier, completion: completionHandler)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct LinkVaultAIApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = DownloadStore.shared
    @StateObject private var downloads = DownloadManager()
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(downloads)
                .environmentObject(appState)
                .onAppear { processIncoming() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { processIncoming() }
        }
    }

    private func processIncoming() {
        IncomingDownloads.configure()
        IncomingDownloads.importInbox()
        for url in HandoffQueue.drain() {
            downloads.downloadResolving(url)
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
