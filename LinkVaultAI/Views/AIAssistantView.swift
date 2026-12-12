import SwiftUI
import UIKit

@MainActor
final class AIAssistantModel: ObservableObject {
    @Published var messages: [ChatMessage] = [ChatMessage(role: .assistant, text: OnDeviceAI.welcomeText)]
    @Published var isThinking = false
    @Published var focusItemID: UUID?

    var focusItem: DownloadItem? {
        guard let focusItemID else { return nil }
        return DownloadStore.shared.items.first { $0.id == focusItemID }
    }

    func handle(_ request: AIRequest) {
        if let id = request.itemID {
            focusItemID = id
            analyzeFocus()
        } else if let url = request.url {
            send(display: "🔎 Check & summarize: \(url)", prompt: "summarize this link \(url)")
        }
    }

    func send(_ text: String) {
        send(display: text, prompt: text)
    }

    func send(display: String, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isThinking else { return }
        messages.append(ChatMessage(role: .user, text: display))
        isThinking = true
        let item = focusItem
        let library = DownloadStore.shared.items
        let history = Array(messages.suffix(12))
        Task {
            let answer = await AIAssistantModel.produceReply(prompt: trimmed, item: item, library: library, history: history)
            self.messages.append(ChatMessage(role: .assistant, text: answer))
            self.isThinking = false
        }
    }

    func analyzeFocus() {
        guard let item = focusItem, !isThinking else { return }
        messages.append(ChatMessage(role: .user, text: "🔍 Analyze \(item.fileName)"))
        isThinking = true
        Task {
            let analysis = await OnDeviceAI.analyze(item)
            DownloadStore.shared.applyAnalysis(id: item.id, tags: analysis.keywords, summary: analysis.summary, text: analysis.text)
            self.messages.append(ChatMessage(role: .assistant, text: analysis.formattedReport))
            self.isThinking = false
        }
    }

    func quickHooks() {
        if let item = focusItem {
            send(display: "✨ Hooks, captions & hashtags for \(item.fileName)", prompt: "hooks captions hashtags")
        } else {
            send(display: "✨ Hooks, captions & hashtags", prompt: "hooks captions hashtags")
        }
    }

    func quickText() {
        guard let item = focusItem else {
            messages.append(ChatMessage(role: .assistant, text: "Attach a photo, video or PDF first (📎 above), then tap Extract Text."))
            return
        }
        send(display: "📄 Extract text from \(item.fileName)", prompt: "extract text ocr")
    }

    func quickOrganize() {
        send(display: "🗂️ Organize my library", prompt: "organize library")
    }

    func quickClipboard() {
        let text = UIPasteboard.general.string ?? UIPasteboard.general.url?.absoluteString ?? ""
        if OnDeviceAI.firstLink(in: text) != nil {
            send(display: "🔎 Check link: \(text)", prompt: "summarize this link \(text)")
        } else {
            messages.append(ChatMessage(role: .assistant, text: "Copy a link first, then tap Check Copied Link again."))
        }
    }

    func clear() {
        messages = [ChatMessage(role: .assistant, text: OnDeviceAI.welcomeText)]
    }

    nonisolated static func produceReply(prompt: String, item: DownloadItem?, library: [DownloadItem], history: [ChatMessage]) async -> String {
        let defaults = UserDefaults.standard
        let endpoint = (defaults.string(forKey: "ai.endpoint") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if defaults.bool(forKey: "ai.useCustom"), !endpoint.isEmpty {
            var context = ""
            if let item { context = await OnDeviceAI.analyze(item).formattedReport }
            let system = "You are LinkVault AI, a concise assistant inside an iPhone downloader app used by a short-form video creator. Help with downloaded files, links, captions, hooks and hashtags." + (context.isEmpty ? "" : "\n\nAttached file analysis:\n" + context)
            var model = (defaults.string(forKey: "ai.model") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if model.isEmpty { model = "gpt-4o-mini" }
            do {
                return try await OnDeviceAI.remoteChat(endpoint: endpoint, model: model, apiKey: defaults.string(forKey: "ai.apiKey") ?? "", system: system, history: history)
            } catch {
                let offline = await OnDeviceAI.reply(to: prompt, item: item, library: library)
                return "⚠️ Custom AI endpoint failed: \(error.localizedDescription)\nHere's the free on-device answer instead:\n\n" + offline
            }
        }
        return await OnDeviceAI.reply(to: prompt, item: item, library: library)
    }
}

struct AIAssistantView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var store: DownloadStore
    @StateObject private var model = AIAssistantModel()
    @State private var input = ""
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                contextBar
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(model.messages) { message in
                                MessageBubble(message: message).id(message.id)
                            }
                            if model.isThinking {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Thinking on-device…").font(.footnote).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 4)
                            }
                        }
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: model.messages.count) { _ in
                        if let last = model.messages.last?.id {
                            withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
                quickActions
                inputBar
            }
            .navigationTitle("AI Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { model.clear() } label: { Image(systemName: "trash") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { AISettingsView() }
            .onAppear { consumeRequest(appState.aiRequest) }
            .onChange(of: appState.aiRequest) { request in consumeRequest(request) }
        }
    }

    private func consumeRequest(_ request: AIRequest?) {
        guard let request else { return }
        appState.aiRequest = nil
        model.handle(request)
    }

    private var contextBar: some View {
        Menu {
            Button { model.focusItemID = nil } label: { Label("No file (general chat)", systemImage: "bubble.left") }
            ForEach(Array(store.items.prefix(30))) { item in
                Button { model.focusItemID = item.id } label: { Label(item.fileName, systemImage: item.category.icon) }
            }
        } label: {
            HStack {
                Image(systemName: "paperclip")
                Text(model.focusItem?.fileName ?? "Attach a downloaded file").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .font(.subheadline)
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal)
            .padding(.top, 6)
        }
    }

    private var quickActions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Analyze File", "wand.and.stars") {
                    if model.focusItem == nil {
                        model.messages.append(ChatMessage(role: .assistant, text: "Attach a file first with the 📎 menu above (or tap Ask AI on any file in Library)."))
                    } else {
                        model.analyzeFocus()
                    }
                }
                chip("Hooks & Hashtags", "sparkles") { model.quickHooks() }
                chip("Extract Text", "text.viewfinder") { model.quickText() }
                chip("Check Copied Link", "link") { model.quickClipboard() }
                chip("Organize Library", "folder.badge.gearshape") { model.quickOrganize() }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }

    private func chip(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.caption)
        }
        .buttonStyle(.bordered)
        .disabled(model.isThinking)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Ask anything, paste a link or text…", text: $input, axis: .vertical)
                .lineLimit(1...5)
                .padding(10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Button {
                let text = input
                input = ""
                model.send(text)
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
            }
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isThinking)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            Text(message.text)
                .font(.subheadline)
                .textSelection(.enabled)
                .padding(12)
                .foregroundStyle(message.role == .user ? Color.white : Color.primary)
                .background(
                    message.role == .user ? Color.accentColor : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }
}

struct AISettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ai.useCustom") private var useCustom = false
    @AppStorage("ai.endpoint") private var endpoint = ""
    @AppStorage("ai.model") private var modelName = "gpt-4o-mini"
    @AppStorage("ai.apiKey") private var apiKey = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("On-device AI is always available — free, offline, no API key.", systemImage: "iphone")
                    Label("Vision: text recognition (OCR) + image tags", systemImage: "eye")
                    Label("NaturalLanguage: summaries, keywords, language", systemImage: "text.bubble")
                } header: {
                    Text("Built-in")
                }
                Section {
                    Toggle("Use custom endpoint for chat", isOn: $useCustom)
                    TextField("Base URL, e.g. http://192.168.1.10:11434/v1", text: $endpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Model name", text: $modelName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("API key (optional)", text: $apiKey)
                } header: {
                    Text("Optional OpenAI-compatible endpoint")
                } footer: {
                    Text("Off by default. Works with any OpenAI-compatible server (for example a free local Ollama or LM Studio server on your Wi-Fi). If it fails, LinkVault falls back to the on-device AI. The key is stored only on this phone.")
                }
            }
            .navigationTitle("AI Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
