import SwiftUI
import Foundation
import Security

private struct ChatUser: Codable {
    let id: Int
    let name: String
    let admin: Bool
    let muted_until: Double
}

private struct ChatMessage: Codable, Identifiable {
    let id: Int
    let user_id: Int
    let name: String
    let body: String
    let admin: Int
    let created: Double
}

private struct ChatReply: Codable {
    let ok: Bool?
    let token: String?
    let me: ChatUser?
    let revision: Int?
    let messages: [ChatMessage]?
    let error: String?
}

private enum ChatVault {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "tpd.community.chat",
        kSecAttrAccount as String: "session"
    ]
    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ token: String) throws {
        let attrs: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ChatError.message("Não foi possível salvar a sessão com segurança.") }
    }
    static func clear() { SecItemDelete(query as CFDictionary) }
}

private enum ChatError: LocalizedError {
    case message(String)
    case unauthorized
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .unauthorized: return "Reconectando ao chat…"
        }
    }
}

@MainActor
private final class ChatStore: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var me: ChatUser?
    @Published var status = "Conectando…"
    @Published var error = ""
    @Published var busy = false
    private var token = ChatVault.load() ?? ""
    private var revision = -1

    private func request(_ route: String, body: [String: Any]? = nil) async throws -> ChatReply {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "PatchAPIBaseURL") as? String,
              let base = URL(string: raw), base.scheme == "https",
              let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/chat/" + route)
        else { throw ChatError.message("Endereço da API do chat não configurado.") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw ChatError.message("Resposta inválida do chat.") }
        if http.statusCode == 401 { throw ChatError.unauthorized }
        let reply = try JSONDecoder().decode(ChatReply.self, from: data)
        guard (200...299).contains(http.statusCode), reply.ok == true else {
            throw ChatError.message(reply.error ?? "Não foi possível concluir a operação.")
        }
        return reply
    }

    func listen(accessKey: String?) async {
        var needsRoleSync = true
        revision = -1
        while !Task.isCancelled {
            do {
                if token.isEmpty {
                    let reply = try await request("session", body: [:])
                    guard let session = reply.token else { throw ChatError.message("Sessão inválida.") }
                    try ChatVault.save(session)
                    token = session
                    me = reply.me
                }
                if needsRoleSync {
                    _ = try await request("admin/logout", body: [:])
                    if let accessKey {
                        do { _ = try await request("admin", body: ["key": accessKey]) }
                        catch ChatError.message(_) { /* Ordinary license: participant only. */ }
                    }
                    needsRoleSync = false
                }
                let reply = try await request("messages?after=\(revision)")
                try Task.checkCancellation()
                me = reply.me
                messages = reply.messages ?? []
                revision = reply.revision ?? revision
                status = "Ao vivo"
            } catch is CancellationError { return }
            catch ChatError.unauthorized {
                ChatVault.clear(); token = ""; me = nil; revision = -1; needsRoleSync = true
                status = "Reconectando…"
            } catch {
                if Task.isCancelled { return }
                status = "Sem conexão · tentando novamente"
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            }
        }
    }

    func action(_ route: String, _ body: [String: Any]) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            let reply = try await request(route, body: body)
            if let user = reply.me { me = user }
            error = ""
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

struct CommunityChatView: View {
    @EnvironmentObject private var license: LicenseSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var chat = ChatStore()
    @State private var draft = ""
    @State private var nickname = ""
    @State private var showName = false
    @State private var deleting: ChatMessage?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Circle().fill(chat.status == "Ao vivo" ? Color.red : .gray).frame(width: 6, height: 6)
                    Text(chat.status).font(.caption)
                    Spacer()
                    if chat.me?.admin == true { Label("ADMIN", systemImage: "checkmark.shield.fill").font(.caption.bold()).foregroundStyle(.red) }
                }.foregroundStyle(.secondary).padding(12)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if chat.messages.isEmpty { Text("Seja o primeiro a conversar!").foregroundStyle(.secondary).padding() }
                            ForEach(chat.messages) { message in
                                messageRow(message).id(message.id)
                            }
                        }.padding(16)
                    }
                    .onChange(of: chat.messages.last?.id) { id in
                        if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
                if !chat.error.isEmpty { Text(chat.error).font(.caption).foregroundStyle(.red).padding(.horizontal).accessibilityAddTraits(.updatesFrequently) }
                HStack(alignment: .bottom, spacing: 10) {
                    TextField("Sua mensagem…", text: $draft, axis: .vertical)
                        .lineLimit(1...5).padding(12)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                        .onChange(of: draft) { value in if value.count > 1000 { draft = String(value.prefix(1000)) } }
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.headline).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(Color.red, in: Circle())
                    }.accessibilityLabel("Enviar mensagem")
                        .disabled(chat.busy || chat.me == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(12)
                Text(chat.me?.admin == true ? "Links HTTP e HTTPS ficam clicáveis." : "Somente o administrador pode publicar links.")
                    .font(.caption2).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            .background(Color.black)
            .navigationTitle("Chat geral")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Fechar") { dismiss() } }

            }
            .task(id: scenePhase) {
                if scenePhase == .active { await chat.listen(accessKey: license.chatAccessKey()) }
            }
            .sheet(isPresented: $showName) { nameForm }
            .alert("Apagar esta mensagem para todos?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Cancelar", role: .cancel) { deleting = nil }
                Button("Apagar", role: .destructive) {
                    if let message = deleting { Task { _ = await chat.action("delete", ["id": message.id]) } }
                    deleting = nil
                }
            }
        }.preferredColorScheme(.dark).tint(.red)
    }

    private func nicknameColor(for userID: Int) -> Color {
        // Stable across devices and launches; spaced hues keep nearby IDs distinct.
        let hue = (Double(userID) * 0.618033988749895).truncatingRemainder(dividingBy: 1)
        return Color(hue: hue, saturation: 0.48, brightness: 1.0)
    }

    private func messageRow(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(message.name).font(.subheadline.bold())
                    .foregroundStyle(nicknameColor(for: message.user_id))
                if message.admin == 1 { Image(systemName: "checkmark.shield.fill").foregroundStyle(.red) }
                Spacer()
                Text(Date(timeIntervalSince1970: message.created), style: .time).font(.caption2).foregroundStyle(.secondary)
            }
            Text(displayText(message)).font(.body).textSelection(.enabled).tint(.red)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
        .contextMenu {
            if chat.me?.admin == true {
                Button("Apagar mensagem", role: .destructive) { deleting = message }
                if message.user_id != chat.me?.id {
                    Button("Silenciar por 1 hora") { Task { _ = await chat.action("mute", ["id": message.user_id, "muted": true]) } }
                    Button("Liberar usuário") { Task { _ = await chat.action("mute", ["id": message.user_id, "muted": false]) } }
                }
            }
        }
    }

    private func displayText(_ message: ChatMessage) -> AttributedString {
        let result = NSMutableAttributedString(string: message.body)
        if message.admin == 1, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(message.body.startIndex..., in: message.body)
            for match in detector.matches(in: message.body, range: range) {
                if let url = match.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                    result.addAttribute(.link, value: url, range: match.range)
                }
            }
        }
        return AttributedString(result)
    }

    private func send() {
        if chat.me?.name.isEmpty != false { showName = true; return }
        let text = draft
        Task { if await chat.action("messages", ["text": text]), draft == text { draft = "" } }
    }

    private var nameForm: some View {
        NavigationStack {
            Form {
                Section("Escolha seu apelido para conversar") {
                    TextField("Apelido", text: $nickname).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("De 3 a 24 caracteres. O nome fica salvo nesta sessão.").font(.caption)
                }
                if !chat.error.isEmpty { Text(chat.error).foregroundStyle(.red) }
                Button("Registrar e enviar") {
                    Task {
                        if await chat.action("name", ["name": nickname]) { showName = false; send() }
                    }
                }.disabled(chat.busy || nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.navigationTitle("Seu nome")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { showName = false } } }
        }.preferredColorScheme(.dark).tint(.red)
    }

}
