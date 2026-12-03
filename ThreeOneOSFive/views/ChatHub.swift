import SwiftUI
import Foundation
import Combine
import AVFoundation
import CryptoKit
import PhotosUI

struct ChatMessage: Identifiable, Equatable, Codable {
    let id: Int
    let name: String
    let app: String
    let text: String
    let replyTo: Int?
    let at: Double
    let admin: Bool
    var kind: String = "text"
    var mediaId: Int?
    var kh: String = ""
    var deleted: Bool = false

    var isAudio: Bool { kind == "audio" }
    var isPhoto: Bool { kind == "photo" }
}

/// Avisa na hora em que o WebSocket realmente abriu (antes disso a tela
/// ficava em "conectando" mesmo com a conexao ja feita).
final class ChatSocketDelegate: NSObject, URLSessionWebSocketDelegate {
    var aoAbrir: (() -> Void)?

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        aoAbrir?()
    }

    /// Websocket tambem recusa certificado fora dos pinos.
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              PinnedSession.accepts(trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@MainActor
final class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var messages: [ChatMessage] = []
    /// Bolhas provisórias: você manda e ela aparece na hora, antes do servidor confirmar.
    @Published var pendentes: Set<Int> = []
    private var pendentesMsg: [ChatMessage] = []
    private var proximoPendente = -1
    private var meuApp = RemoteThemeStore.appSlug
    @Published var unread = 0
    @Published var connected = false
    @Published var isAdmin = false
    @Published var myName = "Usuário"
    @Published var hasAvatar = false
    @Published var approved = false
    /// quando o servidor libera trocar o nome e a foto de novo (epoch)
    @Published var nameNextAt: Double = 0
    @Published var photoNextAt: Double = 0
    @Published var lastError: String?
    @Published var enabled = true
    @Published var bannedFor = 0
    @Published var lockToast: String?
    @Published var viewing = false
    @Published var seenBy: [String: Int] = [:]
    /// quem está digitando agora (nome) — some sozinho depois de alguns segundos
    @Published var digitando: String?
    private var digitandoAte: Date?
    private var ultimoAvisoDigitando = Date.distantPast
    @Published var myHash = ""
    @Published var avatarVersions: [String: Int] = [:]
    /// WebSocket nao abre nesta rede: seguimos por HTTP (chega tudo igual)
    @Published var modoLeve = false
    /// ultimo sinal de vida do servidor (epoch) — serve para achar socket morto
    var ultimoSinal: Double = Date().timeIntervalSince1970
    private var vigiaLigado = false

    /// maior posicao de leitura entre as OUTRAS pessoas
    var readUpTo: Int {
        seenBy.filter { $0.key != myHash }.values.max() ?? 0
    }

    func markSeen() {
        guard viewing else { return }
        let ultimo = messages.last?.id ?? 0
        var comps = URLComponents(string: base + "/seen")
        comps?.queryItems = [
            URLQueryItem(name: "key", value: storedKey),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
            URLQueryItem(name: "last", value: String(ultimo)),
        ]
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        Task.detached { _ = try? await PinnedSession.shared.session.data(for: req) }
    }

    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var socketDelegate: ChatSocketDelegate?
    private var running = false
    private var reconnectScheduled = false
    private var recebeuHello = false
    private var falhasSeguidas = 0

    private var base: String { FilzaLicense.baseURL + "/chat/v1" }

    private var storedKey: String {
        FilzaLicense.savedKey() ?? ""
    }

    /// Mesmo cálculo do servidor: sha256(key) em hex, primeiros 8 caracteres.
    var localHash: String {
        let key = storedKey
        guard !key.isEmpty else { return "" }
        return SHA256.hash(data: Data(key.utf8)).compactMap { String(format: "%02x", $0) }.joined().prefix(8).description
    }

    private func resetIfKeyChanged() {
        let key = storedKey
        guard !key.isEmpty else { return }
        let marca = SHA256.hash(data: Data(key.utf8)).compactMap { String(format: "%02x", $0) }.joined()
        let antiga = UserDefaults.standard.string(forKey: "chat_key_mark") ?? ""
        guard marca != antiga else { return }
        UserDefaults.standard.set(marca, forKey: "chat_key_mark")
        messages = []
        unread = 0
        seenBy = [:]
        isAdmin = false
        myName = "Usuário"
        hasAvatar = false
        approved = false
        nameNextAt = 0
        photoNextAt = 0
        needsSetup = false
        hidden = []
        UserDefaults.standard.removeObject(forKey: "chat_hidden")
        groupImage = nil
        groupBio = ""
        groupHasPhoto = false
        myHash = localHash
        stop()
    }

    func start() {
        guard !storedKey.isEmpty else { return }
        resetIfKeyChanged()
        if myHash.isEmpty { myHash = localHash }
        guard !running else { return }
        running = true
        abrirHistoricoDoDisco()
        openSocket()
        vigiarConexao()
        Task {
            async let me: Void = loadMe()
            async let hist: Void = loadHistory()
            _ = await (me, hist)
            prefetchAvatars()
        }
    }

    func stop() {
        running = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        connected = false
    }

    // MARK: conexão

    private func openSocket() {
        let key = storedKey
        guard !key.isEmpty else { return }
        let wsBase = base.replacingOccurrences(of: "https://", with: "wss://")
        var comps = URLComponents(string: wsBase + "/ws")
        comps?.queryItems = [
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
        ]
        guard let url = comps?.url else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = true
        let delegado = ChatSocketDelegate()
        delegado.aoAbrir = { [weak self] in
            Task { @MainActor in
                guard let self, self.socketDelegate === delegado else { return }
                self.connected = true
            }
        }
        socketDelegate = delegado
        let s = URLSession(configuration: config, delegate: delegado, delegateQueue: nil)
        session = s
        let task = s.webSocketTask(with: url)
        socket = task
        recebeuHello = false
        task.resume()
        listen(task)
        keepAlive(task)
        // Se o servidor nao mandar o "hello" em 10 s, a conexao esta muda:
        // derruba e tenta de novo em vez de ficar "conectando" para sempre.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.socket === task, !self.recebeuHello else { return }
            self.socket?.cancel(with: .goingAway, reason: nil)
            self.socket = nil
            self.connected = false
            self.scheduleReconnect()
        }
    }

    private func listen(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure:
                    self.connected = false
                    self.scheduleReconnect()
                case .success(let message):
                    switch message {
                    case .string(let text): self.handle(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) { self.handle(text) }
                    @unknown default: break
                    }
                    if self.socket === task { self.listen(task) }
                }
            }
        }
    }

    private func keepAlive(_ task: URLSessionWebSocketTask) {
        Task { [weak self] in
            while let self, self.running, self.socket === task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if self.socket !== task || !self.running { return }
                task.sendPing { erro in
                    guard erro != nil else { return }
                    Task { @MainActor in
                        guard self.socket === task else { return }
                        self.connected = false
                        self.socket?.cancel(with: .goingAway, reason: nil)
                        self.socket = nil
                        self.scheduleReconnect()
                    }
                }
            }
        }
    }

    func reconnectNow() {
        guard running else { return }
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        connected = false
        openSocket()
    }

    private var falhas = 0

    private func scheduleReconnect() {
        guard running, !reconnectScheduled else { return }
        reconnectScheduled = true
        falhas += 1
        falhasSeguidas += 1
        // Depois de 3 tentativas seguidas, liga o modo leve: o app passa a
        // buscar as mensagens por HTTP a cada 4 s e continua tentando o
        // WebSocket em segundo plano. Assim nunca fica parado em "conectando".
        if falhasSeguidas >= 3 { iniciarModoLeve() }
        let espera: UInt64 = falhas <= 1 ? 600_000_000 : (falhas <= 3 ? 1_200_000_000 : 2_500_000_000)
        Task {
            try? await Task.sleep(nanoseconds: espera)
            self.reconnectScheduled = false
            guard self.running, !self.connected || self.modoLeve else { return }
            self.openSocket()
        }
    }

    /// Rede que nao aceita WebSocket (proxy, Wi-Fi restrito, operadora):
    /// busca por HTTP e envia por HTTP. Funciona igual, so nao e instantaneo.
    private func iniciarModoLeve() {
        guard !modoLeve else { return }
        modoLeve = true
        connected = true
        aviso("Conexão instável: usando modo leve para não perder mensagem.")
        Task { [weak self] in
            guard let self else { return }
            while self.running && self.modoLeve {
                await self.loadHistory()
                await self.loadMe()
                self.prefetchAvatars()
                self.prefetchMidia()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    /// Voltou do segundo plano / rede voltou: puxa o que chegou enquanto o app
    /// dormia e abre um socket novo. Era o caso da mensagem que só aparecia
    /// depois de fechar e abrir a IPA.
    func retomar() async {
        guard running else { return }
        ultimoSinal = Date().timeIntervalSince1970
        await loadHistory()
        reconnectNow()
    }

    /// Pede só o que é novo (id maior que o último que já temos). É leve:
    /// 1 requisição pequena, então dá para repetir sem pesar no servidor.
    func syncNovidades() async {
        guard running, !storedKey.isEmpty else { return }
        let maior = messages.map(\.id).max() ?? 0
        let extra = maior > 0 ? [URLQueryItem(name: "after", value: String(maior))] : []
        guard let req = signedRequest("/history", extra: extra) else { return }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req) else { return }
        guard let obj = innerJSON(data), let list = obj["messages"] as? [[String: Any]] else { return }
        var chegaram = 0
        for o in list {
            guard let id = o["id"] as? Int, !messages.contains(where: { $0.id == id }) else { continue }
            if hidden.contains(id) { continue }
            let msg = ChatMessage(
                id: id,
                name: (o["name"] as? String) ?? "Usuário",
                app: (o["app"] as? String) ?? "moreau",
                text: (o["text"] as? String) ?? "",
                replyTo: o["reply_to"] as? Int,
                at: (o["at"] as? Double) ?? 0,
                admin: (o["admin"] as? Bool) ?? false,
                kind: (o["kind"] as? String) ?? "text",
                mediaId: o["media_id"] as? Int,
                kh: (o["kh"] as? String) ?? "",
                deleted: (o["deleted"] as? Bool) ?? false
            )
            messages.append(msg)
            chegaram += 1
            if !viewing && msg.kh != myHash { unread += 1 }
        }
        if chegaram > 0 {
            ordenarMensagens()
            agendarSalvarHistorico()
            prefetchAvatars()
            prefetchMidia()
        }
    }

    /// O servidor manda um pulso a cada 20 s. Se passar 45 s sem nada, o socket
    /// morreu sem avisar (acontece quando o iOS dorme o app): derruba e
    /// reconecta. A cada 6 s também busca o que é novo por HTTP, então
    /// mensagem nenhuma se perde, mesmo com o socket morto.
    private func vigiarConexao() {
        guard !vigiaLigado else { return }
        vigiaLigado = true
        Task { [weak self] in
            guard let self else { return }
            var tique = 0
            while self.running {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard self.running else { break }
                let agora = Date().timeIntervalSince1970
                if self.modoLeve {
                    if self.socket == nil { self.openSocket() }
                } else if agora - self.ultimoSinal > 45 {
                    self.ultimoSinal = agora
                    self.socket?.cancel(with: .goingAway, reason: nil)
                    self.socket = nil
                    self.connected = false
                    self.scheduleReconnect()
                    await self.loadHistory()
                }
                tique += 1
                if tique % 2 == 0 && self.viewing { await self.syncNovidades() }
            }
            self.vigiaLigado = false
        }
    }

    // MARK: recebimento

    private func handle(_ text: String) {
        guard let raw = text.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return }
        ultimoSinal = Date().timeIntervalSince1970
        if let payload = obj["payload"] as? String,
           let data = Data(base64Encoded: payload),
           let inner = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            obj = inner
        }
        switch obj["type"] as? String {
        case "hello":
            isAdmin = (obj["admin"] as? Bool) ?? false
            connected = true
            falhas = 0
            falhasSeguidas = 0
            recebeuHello = true
            if modoLeve {
                modoLeve = false
                aviso("Conexão normal restabelecida.")
            }
            myHash = (obj["me"] as? String) ?? ""
            needsSetup = (obj["needs_setup"] as? Bool) ?? false
            enabled = (obj["enabled"] as? Bool) ?? true
            bannedFor = (obj["banned_for"] as? Int) ?? 0
            if let n = obj["unread"] as? Int, n > 0, !viewing { unread = max(unread, n) }
            if let n = obj["name"] as? String, !n.isEmpty { myName = n }
            if let bio = obj["bio"] as? String { groupBio = bio }
            if let g = obj["group"] as? [String: Any] {
                groupBio = (g["bio"] as? String) ?? groupBio
                groupHasPhoto = (g["has_photo"] as? Bool) ?? false
                groupVersion = (g["photo_at"] as? Double) ?? 0
                Task { await loadGroupPhoto() }
            }
            if let vistos = obj["seen"] as? [String: Any] {
                var mapa: [String: Int] = [:]
                for (k, v) in vistos {
                    if let n = v as? Int { mapa[k] = n }
                    else if let n = v as? Double { mapa[k] = Int(n) }
                }
                seenBy = mapa
            }
        case "enabled":
            enabled = (obj["value"] as? Bool) ?? true
            if enabled { lockToast = nil }
        case "clear":
            messages = []
            unread = 0
            hidden = []
            UserDefaults.standard.removeObject(forKey: "chat_hidden")
            seenBy = [:]
        case "group":
            Task { await loadGroup() }
        case "profile":
            if let who = obj["who"] as? String ?? obj["kh"] as? String {
                avatarCache.removeValue(forKey: who)
                avatarVersions[who, default: 0] += 1
            }
            if let who = obj["who"] as? String ?? obj["kh"] as? String,
               let nome = obj["name"] as? String {
                for i in messages.indices where messages[i].kh == who {
                    let m = messages[i]
                    messages[i] = ChatMessage(id: m.id, name: nome, app: m.app, text: m.text,
                                              replyTo: m.replyTo, at: m.at, admin: m.admin,
                                              kind: m.kind, mediaId: m.mediaId, kh: m.kh, deleted: m.deleted)
                }
            }
        case "delete":
            if let id = obj["id"] as? Int {
                if isAdmin {
                    for i in messages.indices where messages[i].id == id {
                        let m = messages[i]
                        messages[i] = ChatMessage(id: m.id, name: m.name, app: m.app, text: m.text,
                                                  replyTo: m.replyTo, at: m.at, admin: m.admin,
                                                  kind: m.kind, mediaId: m.mediaId, kh: m.kh, deleted: true)
                    }
                } else {
                    messages.removeAll { $0.id == id }
                }
            }
        case "seen":
            if let who = obj["who"] as? String, let last = obj["last"] as? Int {
                seenBy[who] = max(seenBy[who] ?? 0, last)
            }
        case "typing":
            if let who = obj["kh"] as? String, who != myHash {
                let nome = (obj["name"] as? String) ?? "Alguém"
                digitando = nome
                digitandoAte = Date().addingTimeInterval(4)
                let quando = digitandoAte
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
                    guard let self else { return }
                    if let limite = self.digitandoAte, let q = quando, limite == q, Date() >= q {
                        self.digitando = nil
                        self.digitandoAte = nil
                    }
                }
            }
        case "msg":
            let msg = ChatMessage(
                id: (obj["id"] as? Int) ?? 0,
                name: (obj["name"] as? String) ?? "Usuário",
                app: (obj["app"] as? String) ?? "moreau",
                text: (obj["text"] as? String) ?? "",
                replyTo: obj["reply_to"] as? Int,
                at: (obj["at"] as? Double) ?? Date().timeIntervalSince1970,
                admin: (obj["admin"] as? Bool) ?? false,
                kind: (obj["kind"] as? String) ?? "text",
                mediaId: obj["media_id"] as? Int,
                kh: (obj["kh"] as? String) ?? ""
            )
            confirmarPendente(msg)
            if !messages.contains(where: { $0.id == msg.id }) {
                messages.append(msg)
                if messages.count > 1, messages[messages.count - 2].id > msg.id {
                    ordenarMensagens()
                }
                if !viewing && msg.kh != myHash { unread += 1 }
                agendarSalvarHistorico()
            }
        case "error":
            limparPendentes()
            let detalhe = (obj["detail"] as? String) ?? "erro"
            lockToast = detalhe
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if self?.lockToast == detalhe { self?.lockToast = nil }
            }
        default:
            break
        }
    }

    /// Avisa o servidor que você está digitando (no máximo 1 vez a cada 2,5 s).
    func avisarDigitando() {
        guard enabled, bannedFor == 0 else { return }
        let agora = Date()
        guard agora.timeIntervalSince(ultimoAvisoDigitando) > 2.5 else { return }
        ultimoAvisoDigitando = agora
        guard let socket, !modoLeve else { return }
        let payload: [String: Any] = ["type": "typing"]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let texto = String(data: data, encoding: .utf8) {
            socket.send(.string(texto)) { _ in }
        }
    }

    /// Quem já leu essa mensagem.
    func quemViu(_ id: Int) async -> [ChatReader] {
        guard id > 0, var comps = URLComponents(string: base + "/seen/who") else { return [] }
        comps.queryItems = [
            URLQueryItem(name: "key", value: storedKey),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
            URLQueryItem(name: "id", value: String(id))
        ]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let lista = obj["readers"] as? [[String: Any]] else { return [] }
        return lista.compactMap { item in
            guard let nome = item["name"] as? String else { return nil }
            return ChatReader(name: nome,
                              kh: (item["kh"] as? String) ?? "",
                              admin: (item["admin"] as? Bool) ?? false)
        }
    }

    // MARK: envio e perfil

    @discardableResult
    func send(_ text: String, replyTo: Int? = nil) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        if bannedFor > 0 {
            aviso("🚫 Você está banido do chat. Aguarde liberar.")
            return false
        }
        guard enabled else {
            avisarTrancado()
            return false
        }
        acrescentarPendente(clean, replyTo: replyTo)
        var payload: [String: Any] = ["type": "send", "text": clean]
        if let replyTo { payload["reply_to"] = replyTo }
        if let socket, !modoLeve,
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            socket.send(.string(text)) { _ in }
            return true
        }
        // sem WebSocket: manda por HTTP e o servidor entrega do mesmo jeito
        Task { await enviarPorHTTP(payload) }
        return true
    }

    /// Envio pelo caminho HTTP (usado no modo leve).
    private func enviarPorHTTP(_ payload: [String: Any]) async {
        guard let req = signedRequest("/send", method: "POST", body: payload) else { return }
        guard let (data, resp) = try? await PinnedSession.shared.session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            aviso("Não consegui enviar agora. Tentando de novo...")
            return
        }
        if let obj = innerJSON(data), (obj["ok"] as? Bool) == false,
           let detalhe = obj["detail"] as? String, !detalhe.isEmpty {
            aviso(detalhe)
        }
    }

    // MARK: envio otimista

    /// Coloca a bolha na tela imediatamente e devolve o id provisório (negativo).
    @discardableResult
    private func acrescentarPendente(_ texto: String, replyTo: Int?, kind: String = "text") -> Int {
        let id = proximoPendente
        proximoPendente -= 1
        let msg = ChatMessage(id: id, name: myName, app: meuApp, text: texto,
                              replyTo: replyTo, at: Date().timeIntervalSince1970,
                              admin: isAdmin, kind: kind, mediaId: nil, kh: myHash)
        messages.append(msg)
        pendentesMsg.append(msg)
        pendentes.insert(id)
        agendarSalvarHistorico()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self, self.pendentes.contains(id) else { return }
            self.removerPendente(id)
            self.aviso("Não consegui enviar. Tente de novo.")
        }
        return id
    }

    private func removerPendente(_ id: Int) {
        pendentes.remove(id)
        pendentesMsg.removeAll { $0.id == id }
        messages.removeAll { $0.id == id }
    }

    /// A mensagem voltou do servidor: a bolha provisória dá lugar à definitiva.
    private func confirmarPendente(_ msg: ChatMessage) {
        guard !pendentesMsg.isEmpty else { return }
        guard let idx = pendentesMsg.firstIndex(where: { $0.text == msg.text && $0.kind == msg.kind }) else { return }
        let tmp = pendentesMsg.remove(at: idx)
        pendentes.remove(tmp.id)
        messages.removeAll { $0.id == tmp.id }
    }

    private func limparPendentes() {
        for id in pendentes { messages.removeAll { $0.id == id } }
        pendentes.removeAll()
        pendentesMsg.removeAll()
    }

    /// As provisórias (id negativo) ficam sempre no fim, como as mais novas.
    private func ordenarMensagens() {
        messages.sort { a, b in
            let ka = a.id < 0 ? Double.greatestFiniteMagnitude : Double(a.id)
            let kb = b.id < 0 ? Double.greatestFiniteMagnitude : Double(b.id)
            return ka < kb
        }
    }

    func aviso(_ texto: String) {
        lockToast = texto
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.lockToast == texto { self?.lockToast = nil }
        }
    }

    func avisarTrancado() {
        let aviso = "🔒 O chat está trancado pelo dono. Aguarde ele liberar."
        lockToast = aviso
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.lockToast == aviso { self?.lockToast = nil }
        }
    }

    func sendMedia(kind: String, mime: String, data: Data, duration: String = "", replyTo: Int? = nil) {
        guard enabled else {
            avisarTrancado()
            return
        }
        var payload: [String: Any] = [
            "type": "send",
            "kind": kind,
            "mime": mime,
            "text": duration,
            "media_b64": data.base64EncodedString(),
        ]
        if let replyTo { payload["reply_to"] = replyTo }
        if let socket, !modoLeve,
           let raw = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: raw, encoding: .utf8) {
            socket.send(.string(text)) { _ in }
            return
        }
        Task { await enviarPorHTTP(payload) }
    }

    /// Baixa as fotos e audios das mensagens recentes antes de voce rolar.
    func prefetchMidia() {
        let pendentes = messages.suffix(10).filter { msg in
            (msg.isPhoto || msg.isAudio) && msg.mediaId != nil && mediaCache[msg.mediaId!] == nil
        }.compactMap { $0.mediaId }
        let ids = Array(Set(pendentes)).prefix(6)
        guard !ids.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for id in ids {
                _ = await self.media(id)
            }
        }
    }

    @Published var groupBio = ""
    @Published var groupHasPhoto = false
    @Published var groupVersion: Double = 0
    @Published var groupImage: UIImage?
    @Published var needsSetup = false
    @Published var hidden: Set<Int> = Set((UserDefaults.standard.array(forKey: "chat_hidden") as? [Int]) ?? [])
    @Published var ficha: [String: Any]?
    @Published var busca: [[String: Any]] = []
    @Published var buscaInfo: [String: Any]?
    @Published var buscando = false

    func loadGroup() async {
        guard let req = signedRequest("/group") else { return }
        if let (data, _) = try? await PinnedSession.shared.session.data(for: req), let obj = innerJSON(data) {
            groupBio = (obj["bio"] as? String) ?? ""
            groupHasPhoto = (obj["has_photo"] as? Bool) ?? false
            groupVersion = (obj["photo_at"] as? Double) ?? 0
        }
        await loadGroupPhoto()
    }

    func loadGroupPhoto() async {
        guard groupHasPhoto else { groupImage = nil; return }
        var comps = URLComponents(string: base + "/group/photo")
        comps?.queryItems = [
            URLQueryItem(name: "key", value: storedKey),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
            URLQueryItem(name: "v", value: String(Int(groupVersion))),
        ]
        guard let url = comps?.url,
              let (data, resp) = try? await PinnedSession.shared.session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let img = UIImage(data: data) else { return }
        groupImage = img
    }

    func saveGroup(bio: String?, photo: Data?, removePhoto: Bool = false) async {
        var body: [String: Any] = [:]
        if let bio { body["bio"] = bio }
        if let photo { body["photo_b64"] = photo.base64EncodedString() }
        if removePhoto { body["photo_remove"] = true }
        guard let req = signedRequest("/mod/group", method: "POST", body: body) else { return }
        if let (data, _) = try? await PinnedSession.shared.session.data(for: req), let obj = innerJSON(data) {
            groupBio = (obj["bio"] as? String) ?? groupBio
            groupHasPhoto = (obj["has_photo"] as? Bool) ?? groupHasPhoto
            groupVersion = (obj["photo_at"] as? Double) ?? groupVersion
        }
        await loadGroupPhoto()
    }

    /// Manda a key para o servidor na abertura do app, mesmo sem abrir o chat,
    /// para a ficha do ADM ja ter a key e a validade de todo mundo.
    func registrarNoServidor() async {
        let key = storedKey
        guard !key.isEmpty else { return }
        guard let url = URL(string: base + "/register") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Manda tambem a validade que o app ja recebeu do KeyAuth: assim a ficha
        // do ADM tem a data mesmo que o servidor nao consiga perguntar de novo.
        let expira = Double(LicenseVault.read("license-expiry") ?? "") ?? 0
        let vitalicia = (LicenseVault.read("license-lifetime") ?? "0") == "1"
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "key": key,
            "hwid": FilzaLicense.deviceHWID(),
            "expires_at": expira,
            "lifetime": vitalicia,
        ])
        _ = try? await PinnedSession.shared.session.data(for: req)
    }

    func loadUser(kh: String, mid: Int? = nil) async {
        ficha = nil
        var caminho = "/mod/user?kh=" + kh
        if let mid, mid > 0 { caminho += "&mid=\(mid)" }
        guard let req = signedRequest(caminho) else { return }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req) else { return }
        ficha = innerJSON(data)
    }

    func findReseller(_ q: String) async {
        let termo = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard termo.count >= 2 else { busca = []; buscaInfo = nil; return }
        buscando = true
        defer { buscando = false }
        guard let req = signedRequest("/mod/find?q=" + (termo.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? termo)) else { return }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req) else { return }
        guard let obj = innerJSON(data) else { return }
        buscaInfo = obj
        busca = (obj["keys"] as? [[String: Any]]) ?? []
    }

    private var avatarCache: [String: Data] = [:]

    // MARK: cache em disco (foto, print e historico abrem na hora)

    nonisolated static let disco: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("chat-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    nonisolated static func lerDisco(_ nome: String) -> Data? {
        try? Data(contentsOf: disco.appendingPathComponent(nome))
    }

    nonisolated static func gravarDisco(_ nome: String, _ data: Data) {
        try? data.write(to: disco.appendingPathComponent(nome), options: .atomic)
    }

    func avatar(_ kh: String) async -> Data? {
        if kh.isEmpty { return nil }
        if let cached = avatarCache[kh] { return cached }
        // foto ja baixada antes: aparece na hora e atualiza sozinha depois
        if let guardada = await Task.detached(priority: .userInitiated, operation: {
            ChatService.lerDisco("av-" + kh + ".jpg")
        }).value {
            avatarCache[kh] = guardada
            Task.detached(priority: .background) { [weak self] in
                _ = await self?.baixarAvatar(kh)
            }
            return guardada
        }
        return await baixarAvatar(kh)
    }

    private func baixarAvatar(_ kh: String) async -> Data? {
        var comps = URLComponents(string: base + "/avatar/" + kh)
        comps?.queryItems = [
            URLQueryItem(name: "key", value: storedKey),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 8
        guard let (data, resp) = try? await PinnedSession.shared.session.data(for: req) else { return nil }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        avatarCache[kh] = data
        ChatService.gravarDisco("av-" + kh + ".jpg", data)
        return data
    }

    /// Baixa as fotos de quem falou, 5 por vez, para nao aparecer bonequinho.
    func prefetchAvatars() {
        let khs = Array(Set(messages.map { $0.kh }.filter { !$0.isEmpty && $0 != myHash && avatarCache[$0] == nil }))
        guard !khs.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var i = 0
            while i < khs.count {
                let lote = Array(khs[i..<min(i + 5, khs.count)])
                await withTaskGroup(of: Void.self) { grupo in
                    for kh in lote { grupo.addTask { _ = await self.avatar(kh) } }
                }
                i += 5
            }
        }
    }

    // MARK: historico em disco

    private var nomeHistorico: String { "hist-" + (myHash.isEmpty ? "x" : myHash) + ".json" }

    func abrirHistoricoDoDisco() {
        guard messages.isEmpty,
              let dados = ChatService.lerDisco(nomeHistorico),
              let lista = try? JSONDecoder().decode([ChatMessage].self, from: dados) else { return }
        messages = lista.filter { !hidden.contains($0.id) }
        prefetchAvatars()
    }

    private var salvarAgendado: Task<Void, Never>?

    func agendarSalvarHistorico() {
        salvarAgendado?.cancel()
        let lista = messages
        let nome = nomeHistorico
        salvarAgendado = Task.detached(priority: .background) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if let dados = try? JSONEncoder().encode(lista) {
                ChatService.gravarDisco(nome, dados)
            }
        }
    }

    func deleteForAll(_ id: Int) {
        guard let socket else { return }
        guard let raw = try? JSONSerialization.data(withJSONObject: ["type": "delete", "id": id]),
              let text = String(data: raw, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    func hideLocally(_ id: Int) {
        hidden.insert(id)
        UserDefaults.standard.set(Array(hidden), forKey: "chat_hidden")
        messages.removeAll { $0.id == id }
    }

    func modDelete(_ id: Int) {
        guard let req = signedRequest("/mod/delete", method: "POST", body: ["id": id]) else { return }
        Task { _ = try? await PinnedSession.shared.session.data(for: req) }
    }

    func modMute(kh: String, minutes: Int) {
        guard let req = signedRequest("/mod/mute", method: "POST", body: ["kh": kh, "minutes": minutes]) else { return }
        Task { _ = try? await PinnedSession.shared.session.data(for: req) }
        aviso("Pessoa silenciada por \(minutes) min.")
    }

    /// Dono/ADM: troca o nome ou a foto de qualquer pessoa do chat.
    func modSetProfile(kh: String, name: String?, jpeg: Data?, removePhoto: Bool = false) async {
        var body: [String: Any] = ["kh": kh]
        if let name { body["name"] = name }
        if let jpeg { body["avatar_b64"] = jpeg.base64EncodedString() }
        if removePhoto { body["remove_photo"] = true }
        guard let req = signedRequest("/mod/profile", method: "POST", body: body) else {
            aviso("Sem conexão com o servidor agora.")
            return
        }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req),
              let obj = innerJSON(data) else {
            aviso("Não deu para alterar. Tente de novo.")
            return
        }
        guard (obj["ok"] as? Bool) == true else {
            aviso((obj["detail"] as? String) ?? "Não deu para alterar.")
            return
        }
        avatarCache.removeValue(forKey: kh)
        avatarVersions[kh, default: 0] += 1
        if let novo = obj["name"] as? String {
            for i in messages.indices where messages[i].kh == kh {
                let m = messages[i]
                messages[i] = ChatMessage(id: m.id, name: novo, app: m.app, text: m.text,
                                          replyTo: m.replyTo, at: m.at, admin: m.admin,
                                          kind: m.kind, mediaId: m.mediaId, kh: m.kh, deleted: m.deleted)
            }
            if let f = ficha, (f["kh"] as? String) == kh {
                var novoFicha = f
                novoFicha["chat_name"] = novo
                ficha = novoFicha
            }
        }
        aviso(removePhoto ? "Foto removida." : "Perfil atualizado.")
    }

    func isMine(_ msg: ChatMessage) -> Bool {
        let eu = myHash.isEmpty ? localHash : myHash
        if !eu.isEmpty, !msg.kh.isEmpty { return msg.kh == eu }
        return msg.name == myName
    }

    func clearChat() async {
        guard let req = signedRequest("/mod/clear", method: "POST", body: [:]) else { return }
        if let (data, _) = try? await PinnedSession.shared.session.data(for: req), let obj = innerJSON(data), (obj["ok"] as? Bool) == true {
            messages = []
            unread = 0
            hidden = []
            UserDefaults.standard.removeObject(forKey: "chat_hidden")
        }
    }

    func modBan(kh: String, hours: Int) {
        guard let req = signedRequest("/mod/ban", method: "POST", body: ["kh": kh, "hours": hours]) else { return }
        Task { _ = try? await PinnedSession.shared.session.data(for: req) }
        aviso("Pessoa banida por \(hours) h.")
    }

    private var mediaCache: [Int: Data] = [:]

    func media(_ id: Int) async -> Data? {
        if let cached = mediaCache[id] { return cached }
        if let guardada = await Task.detached(priority: .userInitiated, operation: {
            ChatService.lerDisco("md-\(id).bin")
        }).value {
            mediaCache[id] = guardada
            return guardada
        }
        var comps = URLComponents(string: base + "/media/\(id)")
        comps?.queryItems = [
            URLQueryItem(name: "key", value: storedKey),
            URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()),
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        guard let (data, resp) = try? await PinnedSession.shared.session.data(for: req) else { return nil }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        mediaCache[id] = data
        ChatService.gravarDisco("md-\(id).bin", data)
        return data
    }

    private func signedRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                              extra: [URLQueryItem] = []) -> URLRequest? {
        let key = storedKey
        guard !key.isEmpty else { return nil }
        var comps = URLComponents(string: base + path)
        // Nao pode substituir a query: os parametros que vem no proprio caminho
        // (ex.: "/mod/user?kh=...") eram apagados e o pedido saia sem eles.
        var itens = comps?.queryItems ?? []
        itens.append(URLQueryItem(name: "key", value: key))
        itens.append(URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()))
        itens.append(contentsOf: extra)
        comps?.queryItems = itens
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("1", forHTTPHeaderField: "X-Filza-Sign")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    func loadMe() async {
        guard let req = signedRequest("/me") else { return }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req) else { return }
        guard let obj = innerJSON(data) else { return }
        isAdmin = (obj["admin"] as? Bool) ?? false
        myName = (obj["name"] as? String) ?? "Usuário"
        hasAvatar = (obj["has_avatar"] as? Bool) ?? false
        approved = (obj["approved"] as? Bool) ?? false
        nameNextAt = (obj["name_next_at"] as? Double) ?? 0
        photoNextAt = (obj["photo_next_at"] as? Double) ?? 0
    }

    func loadHistory() async {
        guard let req = signedRequest("/history") else { return }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req) else { return }
        guard let obj = innerJSON(data), let list = obj["messages"] as? [[String: Any]] else { return }
        messages = list.compactMap { o in
            guard let id = o["id"] as? Int else { return nil }
            return ChatMessage(
                id: id,
                name: (o["name"] as? String) ?? "Usuário",
                app: (o["app"] as? String) ?? "moreau",
                text: (o["text"] as? String) ?? "",
                replyTo: o["reply_to"] as? Int,
                at: (o["at"] as? Double) ?? 0,
                admin: (o["admin"] as? Bool) ?? false,
                kind: (o["kind"] as? String) ?? "text",
                mediaId: o["media_id"] as? Int,
                kh: (o["kh"] as? String) ?? "",
                deleted: (o["deleted"] as? Bool) ?? false
            )
        }
        messages = messages.filter { !hidden.contains($0.id) }
        messages.append(contentsOf: pendentesMsg)
        ordenarMensagens()
        prefetchAvatars()
        prefetchMidia()
        agendarSalvarHistorico()
    }

    func markRead() { unread = 0 }

    @discardableResult
    func saveProfile(name: String, jpeg: Data?) async -> Bool {
        let limpo = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limpo.count >= 2 else {
            aviso("Escolha um nome com 2 letras ou mais.")
            return false
        }
        var body: [String: Any] = ["name": limpo]
        if let jpeg { body["avatar_b64"] = jpeg.base64EncodedString() }
        guard let req = signedRequest("/profile", method: "POST", body: body) else {
            aviso("Sem conexão com o servidor do chat agora.")
            return false
        }
        guard let (data, _) = try? await PinnedSession.shared.session.data(for: req),
              let obj = innerJSON(data) else {
            aviso("Não deu para salvar. Tente de novo.")
            return false
        }
        guard (obj["ok"] as? Bool) == true else {
            aviso((obj["detail"] as? String) ?? "Não deu para salvar o perfil.")
            return false
        }
        myName = (obj["name"] as? String) ?? limpo
        if let v = obj["name_next_at"] as? Double { nameNextAt = v }
        if let v = obj["photo_next_at"] as? Double { photoNextAt = v }
        if jpeg != nil {
            // some com a foto antiga do cache para a nova aparecer na hora
            let eu = myHash.isEmpty ? localHash : myHash
            avatarCache.removeValue(forKey: eu)
            avatarVersions[eu, default: 0] += 1
            hasAvatar = true
            aviso("Foto atualizada! Já está aparecendo no chat.")
        } else {
            aviso("Nome atualizado!")
        }
        await loadMe()
        return true
    }

    private func innerJSON(_ data: Data) -> [String: Any]? {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let payload = obj["payload"] as? String,
           let raw = Data(base64Encoded: payload),
           let inner = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] {
            obj = inner
        }
        return obj
    }
}

// MARK: - Cores

struct ChatPalette {
    let dark: Bool
    // Identidade TROPA DO D: preto quente e vermelho.
    var bg: Color { dark ? Color(red: 0.055, green: 0.043, blue: 0.047) : Color(red: 0.968, green: 0.949, blue: 0.949) }
    var header: Color { dark ? Color(red: 0.36, green: 0.035, blue: 0.055) : Color(red: 0.72, green: 0.05, blue: 0.09) }
    var bar: Color { dark ? Color(red: 0.105, green: 0.075, blue: 0.082) : Color(red: 0.957, green: 0.933, blue: 0.933) }
    var incoming: Color { dark ? Color(red: 0.145, green: 0.108, blue: 0.115) : .white }
    var outgoing: Color { dark ? Color(red: 0.37, green: 0.055, blue: 0.082) : Color(red: 1.0, green: 0.878, blue: 0.886) }
    var text: Color { dark ? Color(red: 0.965, green: 0.933, blue: 0.937) : Color(red: 0.105, green: 0.063, blue: 0.071) }
    var sub: Color { dark ? Color(red: 0.647, green: 0.561, blue: 0.573) : Color(red: 0.451, green: 0.376, blue: 0.388) }
    var field: Color { dark ? Color(red: 0.161, green: 0.118, blue: 0.129) : .white }
    var tick: Color { dark ? Color(red: 1.0, green: 0.478, blue: 0.478) : Color(red: 0.831, green: 0.114, blue: 0.169) }
    var accent: Color { dark ? Color(red: 0.929, green: 0.157, blue: 0.204) : Color(red: 0.776, green: 0.055, blue: 0.106) }
    var separator: Color { dark ? Color(red: 0.176, green: 0.133, blue: 0.141) : Color(red: 0.902, green: 0.871, blue: 0.875) }
}

// MARK: - Papel de parede (desenhado uma vez e reaproveitado)

enum ChatWallpaper {
    private static var cache: [Bool: UIImage] = [:]

    static func image(dark: Bool) -> UIImage {
        if let img = cache[dark] { return img }
        let side: CGFloat = 260
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let base = dark
            ? UIColor(red: 0.055, green: 0.043, blue: 0.047, alpha: 1)
            : UIColor(red: 0.968, green: 0.949, blue: 0.949, alpha: 1)
        let tint = dark
            ? UIColor(white: 1.0, alpha: 0.045)
            : UIColor(white: 0.0, alpha: 0.035)
        let symbols = ["heart.fill", "bubble.left.fill", "star.fill", "bolt.fill",
                       "flame.fill", "crown.fill", "paperplane.fill", "sparkles",
                       "hand.thumbsup.fill", "gift.fill", "bell.fill", "shield.fill"]
        let img = renderer.image { ctx in
            base.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            var index = 0
            var row = 0
            var y: CGFloat = 12
            while y < side {
                var x: CGFloat = row % 2 == 0 ? 10 : 34
                while x < side {
                    let name = symbols[index % symbols.count]
                    index += 1
                    if let glyph = UIImage(systemName: name, withConfiguration: cfg)?
                        .withTintColor(tint, renderingMode: .alwaysOriginal) {
                        glyph.draw(at: CGPoint(x: x, y: y))
                    }
                    x += 52
                }
                y += 46
                row += 1
            }
        }
        cache[dark] = img
        return img
    }
}

// MARK: - Nome com cor (ADM em RGB)

struct ChatNameText: View {
    let name: String
    let admin: Bool
    var size: CGFloat = 12.5

    private static let palette: [Color] = [
        Color(red: 0.36, green: 0.72, blue: 0.98), Color(red: 0.98, green: 0.62, blue: 0.36),
        Color(red: 0.62, green: 0.85, blue: 0.42), Color(red: 0.95, green: 0.45, blue: 0.6),
        Color(red: 0.72, green: 0.6, blue: 0.98), Color(red: 0.35, green: 0.85, blue: 0.8),
        Color(red: 0.98, green: 0.8, blue: 0.35), Color(red: 0.85, green: 0.55, blue: 0.95),
    ]

    private var color: Color {
        if admin { return .white }
        var hash = 5381
        for byte in name.utf8 { hash = (hash &* 33) &+ Int(byte) }
        return Self.palette[abs(hash) % Self.palette.count]
    }

    var body: some View {
        Group {
            if admin {
                Text(name)
                    .font(.system(size: size, weight: .heavy))
                    .foregroundStyle(
                        LinearGradient(colors: [Color(red: 1, green: 0.25, blue: 0.25),
                                                Color(red: 1, green: 0.75, blue: 0.2),
                                                Color(red: 0.35, green: 0.95, blue: 0.45),
                                                Color(red: 0.25, green: 0.8, blue: 1),
                                                Color(red: 0.7, green: 0.4, blue: 1)],
                                       startPoint: .leading, endPoint: .trailing)
                    )
            } else {
                Text(name)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
    }
}

// MARK: - Rabinho da bolha

struct ChatTail: Shape {
    var outgoing: Bool
    func path(in rect: CGRect) -> Path {
        var p = Path()
        if outgoing {
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        p.closeSubpath()
        return p
    }
}

// MARK: - Bolha

struct ChatAvatar: View {
    let kh: String
    let name: String
    let size: CGFloat
    @State private var data: Data?

    private var color: Color {
        var hash = 5381
        for b in name.utf8 { hash = (hash &* 33) &+ Int(b) }
        let cores: [Color] = [
            Color(red: 0.36, green: 0.72, blue: 0.98), Color(red: 0.98, green: 0.62, blue: 0.36),
            Color(red: 0.62, green: 0.85, blue: 0.42), Color(red: 0.95, green: 0.45, blue: 0.6),
            Color(red: 0.72, green: 0.6, blue: 0.98), Color(red: 0.35, green: 0.85, blue: 0.8),
        ]
        return cores[abs(hash) % cores.count]
    }

    private var inicial: String {
        String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.85))
            if let data, let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else {
                Text(inicial.isEmpty ? "?" : inicial)
                    .font(.system(size: size * 0.42, weight: .heavy))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
        .task(id: kh + "#" + String(ChatService.shared.avatarVersions[kh] ?? 0)) {
            if let novo = await ChatService.shared.avatar(kh) { data = novo }
        }
    }
}

struct ChatBubble: View {
    let message: ChatMessage
    let mine: Bool
    let pal: ChatPalette
    let replied: ChatMessage?
    let read: Bool
    let onReply: () -> Void

    @ObservedObject private var chat = ChatService.shared
    @State private var verFicha: FichaAlvo?
    @State private var vendoQuemViu = false

    private var timeText: String {
        let date = Date(timeIntervalSince1970: message.at)
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if !mine {
                ChatAvatar(kh: message.kh, name: message.name, size: 30)
                    .padding(.top, 2)
            }

            HStack(alignment: .bottom, spacing: 0) {
                if mine { Spacer(minLength: 24) }
                VStack(alignment: .leading, spacing: 3) {
                    if let replied {
                        HStack(spacing: 0) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(mine ? pal.accent : Color(red: 0.95, green: 0.55, blue: 0.35))
                                .frame(width: 3)
                            VStack(alignment: .leading, spacing: 1) {
                                ChatNameText(name: replied.name, admin: replied.admin, size: 11.5)
                                Text(replied.text.isEmpty ? "mídia" : replied.text)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(pal.sub)
                                    .lineLimit(2)
                            }
                            .padding(.leading, 6)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 32)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(mine ? Color.black.opacity(0.13) : Color.black.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    if !mine {
                        HStack(spacing: 4) {
                            ChatNameText(name: message.name, admin: message.admin)
                            Image(systemName: message.app == "inject" ? "bolt.fill" : "flame.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(message.app == "inject"
                                                 ? Color(red: 0.2, green: 0.8, blue: 1)
                                                 : Color(red: 1, green: 0.55, blue: 0.2))
                            if message.admin {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.3))
                            }
                        }
                    }

                    if message.deleted {
                        Text("🚫 mensagem apagada")
                            .font(.system(size: 13).italic())
                            .foregroundStyle(pal.sub)
                    } else if message.isPhoto, let mid = message.mediaId {
                        ChatPhotoView(mediaId: mid, pal: pal)
                    } else if message.isAudio, let mid = message.mediaId {
                        ChatAudioBubble(mediaId: mid, duration: message.text, mine: mine, pal: pal)
                    } else {
                        HStack(alignment: .bottom, spacing: 5) {
                            Text(message.text)
                                .font(.system(size: 14.5))
                                .foregroundStyle(pal.text)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            timeStamp
                        }
                    }

                    if !message.deleted && (message.isPhoto || message.isAudio) {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            timeStamp
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(mine ? pal.outgoing : pal.incoming)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: mine ? .bottomTrailing : .bottomLeading) {
                    ChatTail(outgoing: mine)
                        .fill(mine ? pal.outgoing : pal.incoming)
                        .frame(width: 9, height: 9)
                        .offset(x: mine ? 7 : -7, y: 0)
                }
                if !mine { Spacer(minLength: 8) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .sheet(item: $verFicha) { alvo in
            ChatUserSheet(kh: alvo.kh, mid: alvo.mid, pal: pal)
        }
        .sheet(isPresented: $vendoQuemViu) {
            ChatReadersSheet(messageId: message.id, pal: pal)
        }
        .contextMenu {
            Button { onReply() } label: { Label("Responder", systemImage: "arrowshape.turn.up.left") }
            if mine {
                Button { vendoQuemViu = true } label: { Label("Quem viu", systemImage: "eye") }
            }
            if mine {
                Button(role: .destructive) { Task { @MainActor in chat.deleteForAll(message.id) } } label: {
                    Label("Apagar para todos", systemImage: "trash")
                }
            }
            Button { Task { @MainActor in chat.hideLocally(message.id) } } label: {
                Label("Apagar só para mim", systemImage: "eye.slash")
            }
            if chat.isAdmin {
                Divider()
                Button { verFicha = FichaAlvo(kh: message.kh, mid: message.id) } label: {
                    Label("Ver ficha (key e tempo)", systemImage: "person.text.rectangle")
                }
                Button { chat.modMute(kh: message.kh, minutes: 5) } label: {
                    Label("Silenciar 5 min", systemImage: "speaker.slash")
                }
                Button { chat.modMute(kh: message.kh, minutes: 60) } label: {
                    Label("Silenciar 1 hora", systemImage: "speaker.slash.fill")
                }
                Button { chat.modBan(kh: message.kh, hours: 24) } label: {
                    Label("Banir 24 horas", systemImage: "hand.raised.fill")
                }
                Button(role: .destructive) { chat.modDelete(message.id) } label: {
                    Label("Apagar mensagem", systemImage: "trash")
                }
            }
        }
    }

    private var timeStamp: some View {
        HStack(spacing: 2) {
            Text(timeText)
                .font(.system(size: 10))
                .foregroundStyle(pal.sub)
            if mine {
                if chat.pendentes.contains(message.id) {
                    Image(systemName: "clock")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(pal.sub)
                } else if read {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(pal.tick)
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(pal.tick)
                        .offset(x: -4)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(pal.sub.opacity(0.8))
                }
            }
        }
        .padding(.bottom, 1)
    }
}

// MARK: - Foto na bolha

struct ChatPhotoView: View {
    let mediaId: Int
    let pal: ChatPalette
    @State private var data: Data?
    @State private var full = false
    @State private var falhou = false

    var body: some View {
        Group {
            if let data, let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 190, height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { full = true }
            } else if falhou {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(pal.field)
                    VStack(spacing: 4) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 20))
                            .foregroundStyle(pal.sub)
                        Text("Foto expirada")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.sub)
                    }
                }
                .frame(width: 190, height: 130)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(pal.field)
                    ProgressView()
                }
                .frame(width: 190, height: 130)
            }
        }
        .task {
            if data == nil {
                data = await ChatService.shared.media(mediaId)
                if data == nil { falhou = true }
            }
        }
        .sheet(isPresented: $full) {
            ZStack {
                Color.black.ignoresSafeArea()
                if let data, let img = UIImage(data: data) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .ignoresSafeArea()
                }
                VStack {
                    HStack {
                        Spacer()
                        Button { full = false } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(18)
            }
        }
    }
}

// MARK: - Áudio na bolha

struct ChatAudioBubble: View {
    let mediaId: Int
    let duration: String
    let mine: Bool
    let pal: ChatPalette

    @ObservedObject private var player = ChatAudioPlayer.shared
    @State private var loading = false

    private var playing: Bool { player.playingId == mediaId }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                Task {
                    if playing { player.stop(); return }
                    loading = true
                    if let data = await ChatService.shared.media(mediaId) {
                        player.play(id: mediaId, data: data)
                    } else {
                        ChatService.shared.aviso("Áudio indisponível (pode ter expirado).")
                    }
                    loading = false
                }
            } label: {
                ZStack {
                    Circle().fill(mine ? Color.white.opacity(0.22) : pal.accent.opacity(0.18))
                    if loading {
                        ProgressView().scaleEffect(0.7)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(mine ? pal.text : pal.accent)
                    }
                }
                .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)

            HStack(spacing: 2) {
                ForEach(0..<18, id: \.self) { i in
                    Capsule()
                        .fill(playing ? pal.accent : pal.sub.opacity(0.55))
                        .frame(width: 2.5, height: CGFloat(6 + ((i * 7) % 13)))
                }
            }

            Text(duration.isEmpty ? "0:00" : duration)
                .font(.system(size: 11))
                .foregroundStyle(pal.sub)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Gravador

final class ChatAudioRecorder: NSObject, ObservableObject {
    @Published var recording = false
    @Published var seconds: Double = 0

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var fileURL: URL?

    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioSession.sharedInstance().requestRecordPermission { ok in
                cont.resume(returning: ok)
            }
        }
    }

    @Published var erro: String?

    @discardableResult
    func start() -> Bool {
        erro = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-audio-\(Int(Date().timeIntervalSince1970)).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 22050,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 24000,
        ]
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            recorder = rec
            fileURL = url
            rec.prepareToRecord()
            guard rec.record() else {
                erro = "Não consegui iniciar a gravação."
                return false
            }
        } catch {
            erro = "Microfone indisponível: \(error.localizedDescription)"
            return false
        }
        recording = true
        seconds = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.seconds += 0.2
            if self.seconds >= 60 { _ = self.finish() }
        }
        return true
    }

    func finish() -> (Data, String)? {
        timer?.invalidate()
        timer = nil
        recording = false
        guard let rec = recorder, let url = fileURL else { return nil }
        rec.stop()
        recorder = nil
        // espera o arquivo terminar de ser gravado no disco (antes saia cortado)
        var data = Data()
        for _ in 0..<12 {
            data = (try? Data(contentsOf: url)) ?? Data()
            if data.count > 512 { break }
            usleep(120_000)
        }
        // devolve a sessao para saida normal (senao o audio toca baixo)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let secs = Int(seconds.rounded())
        try? FileManager.default.removeItem(at: url)
        seconds = 0
        guard !data.isEmpty else { return nil }
        return (data, String(format: "%d:%02d", secs / 60, secs % 60))
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        recording = false
        seconds = 0
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
    }
}

// MARK: - Player

final class ChatAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = ChatAudioPlayer()
    @Published var playingId: Int?

    private var player: AVAudioPlayer?

    func play(id: Int, data: Data) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        player?.stop()
        guard let p = try? AVAudioPlayer(data: data) else { return }
        p.delegate = self
        p.play()
        player = p
        playingId = id
    }

    func stop() {
        player?.stop()
        player = nil
        playingId = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { self.playingId = nil }
    }
}

// MARK: - Separador de data

struct ChatDateSeparator: View {
    let text: String
    let pal: ChatPalette

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(pal.dark ? Color.white.opacity(0.85) : Color.black.opacity(0.6))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(pal.dark ? Color(red: 0.11, green: 0.157, blue: 0.184) : Color.white.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }
}

// MARK: - Tela do chat

struct ChatView: View {
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("chat_theme_dark") private var darkTheme = true

    @State private var draft = ""
    @State private var replyTo: ChatMessage?
    @State private var showProfile = false
    @State private var showAdmin = false
    @State private var showGroup = false
    @State private var profileName = ""
    @StateObject private var recorder = ChatAudioRecorder()
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var sendingPhoto = false
    @State private var noFim = true

    private var pal: ChatPalette { ChatPalette(dark: darkTheme) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                list
                if chat.bannedFor > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 11, weight: .bold))
                        Text("Você está banido do chat. Só pode ler até o castigo acabar.")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(2)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(red: 0.55, green: 0.1, blue: 0.1))
                }
                if !chat.enabled {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold))
                        Text("Chat trancado pelo dono. Você pode ler, mas não enviar.")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(2)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(red: 0.72, green: 0.16, blue: 0.16))
                }
                if let err = chat.lastError {
                    Text(err)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(red: 1, green: 0.75, blue: 0.3))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(pal.bar)
                }
                inputBar
            }
            .background(
                Image(uiImage: ChatWallpaper.image(dark: darkTheme))
                    .resizable(resizingMode: .tile)
                    .ignoresSafeArea()
            )
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showProfile) {
                ChatProfileView(name: $profileName, darkTheme: $darkTheme)
            }
            .sheet(isPresented: $showAdmin) {
                ChatAdminPanel(darkTheme: $darkTheme)
            }
            .sheet(isPresented: $showGroup) {
                ChatGroupSheet(darkTheme: $darkTheme)
            }
            .sheet(isPresented: Binding(
                get: { chat.needsSetup },
                set: { if !$0 { chat.needsSetup = false } }
            )) {
                ChatSetupView(darkTheme: $darkTheme)
                    .interactiveDismissDisabled(true)
            }
            .onAppear {
                chat.viewing = true
                chat.markRead()
                chat.start()
                chat.markSeen()
            }
            .onChange(of: chat.messages.count) { _ in
                chat.markRead()
                chat.markSeen()
            }
            .onChange(of: scenePhase) { fase in
                if fase == .active {
                    // voltou do segundo plano: puxa o que chegou enquanto dormia
                    Task { await chat.retomar() }
                }
            }
            .alert("Chat", isPresented: Binding(
                get: { chat.lastError != nil },
                set: { if !$0 { chat.lastError = nil } }
            )) {
                Button("OK", role: .cancel) {}
                Button("Abrir Ajustes") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } message: {
                Text(chat.lastError ?? "")
            }
            .onDisappear {
                chat.viewing = false
                if recorder.recording { recorder.cancel() }
            }
            .overlay(alignment: .top) {
                if let aviso = chat.lockToast {
                    Text(aviso)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .padding(.top, 64)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .top) {
                if sendingPhoto {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("Enviando foto...")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.text)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(pal.bar, in: Capsule())
                    .padding(.top, 6)
                }
            }
            .onChange(of: pickedPhoto) { item in
                guard let item else { return }
                sendingPhoto = true
                Task {
                    if let raw = try? await item.loadTransferable(type: Data.self),
                       let jpeg = shrinkPhoto(raw) {
                        chat.sendMedia(kind: "photo", mime: "image/jpeg", data: jpeg, replyTo: replyTo?.id)
                        replyTo = nil
                    }
                    pickedPhoto = nil
                    sendingPhoto = false
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.18), in: Circle())
            }
            .buttonStyle(.plain)

            Button { showGroup = true } label: {
                ZStack {
                    Circle().fill(Color.white.opacity(0.22))
                    if let img = chat.groupImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)

            Button { showGroup = true } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("TROPA DO D")
                    .font(.system(size: 16, weight: .heavy, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(.white)
                HStack(spacing: 4) {
                    Circle()
                        .fill(chat.connected ? Color(red: 0.55, green: 1, blue: 0.6) : Color.orange)
                        .frame(width: 6, height: 6)
                    if let quem = chat.digitando {
                        Text("\(quem) está digitando…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.82, blue: 0.55))
                            .lineLimit(1)
                    } else {
                        Text(chat.groupBio.isEmpty ? (chat.connected ? "chat da tropa · online" : "conectando...") : chat.groupBio)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
            }
            .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)

            Button {
                darkTheme.toggle()
            } label: {
                Image(systemName: darkTheme ? "sun.max.fill" : "moon.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)

            if chat.isAdmin {
                Button { showAdmin = true } label: {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.3))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }

            Button {
                profileName = chat.myName
                showProfile = true
            } label: {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(pal.header.ignoresSafeArea(edges: .top))
    }

    private var visibleMessages: [ChatMessage] {
        chat.messages.filter { !chat.hidden.contains($0.id) }
    }

    private var list: some View {
        let msgs = visibleMessages
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(msgs.enumerated()), id: \.element.id) { index, msg in
                        if showSeparator(msgs, index) {
                            ChatDateSeparator(text: separatorText(for: msg), pal: pal)
                        }
                        ChatBubble(message: msg,
                                  mine: chat.isMine(msg),
                                  pal: pal,
                                  replied: repliedMessage(for: msg),
                                  read: msg.id <= chat.readUpTo,
                                  onReply: { replyTo = msg })
                            .id(msg.id)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("chat-bottom")
                        .onAppear { noFim = true }
                        .onDisappear { noFim = false }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: chat.messages.count) { _ in
                guard let last = visibleMessages.last else { return }
                guard noFim || chat.isMine(last) else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onAppear {
                if let last = visibleMessages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 0) {
            if recorder.recording {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 9, height: 9)
                    Text(String(format: "Gravando %d:%02d", Int(recorder.seconds) / 60, Int(recorder.seconds) % 60))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(pal.text)
                    Spacer(minLength: 0)
                    Button {
                        recorder.cancel()
                    } label: {
                        Text("Cancelar")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.sub)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(pal.field)
            }

            if let reply = replyTo {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(pal.accent)
                        .frame(width: 3)
                        .clipShape(Capsule())
                    VStack(alignment: .leading, spacing: 1) {
                        ChatNameText(name: reply.name, admin: reply.admin, size: 12)
                        Text(reply.text.isEmpty ? "mídia" : reply.text)
                            .font(.system(size: 12))
                            .foregroundStyle(pal.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button { replyTo = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(pal.sub)
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 34)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(pal.field)
            }

            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $pickedPhoto, matching: .images) {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(pal.accent)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    TextField("Mensagem", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        .onChange(of: draft) { novo in
                            if !novo.isEmpty { chat.avisarDigitando() }
                        }
                        .foregroundStyle(pal.text)
                        .tint(pal.accent)
                        .onSubmit(sendNow)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(pal.field, in: RoundedRectangle(cornerRadius: 20))

                Button {
                    if recorder.recording {
                        if let (data, dur) = recorder.finish() {
                            chat.sendMedia(kind: "audio", mime: "audio/mp4", data: data, duration: dur, replyTo: replyTo?.id)
                            replyTo = nil
                        }
                    } else if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        sendNow()
                    } else {
                        Task {
                            let ok = await recorder.requestPermission()
                            if ok {
                                if !recorder.start() {
                                    chat.lastError = recorder.erro ?? "Não consegui usar o microfone."
                                }
                            } else {
                                chat.lastError = "Microfone bloqueado. Abra Ajustes e permita o microfone para o FILZA."
                            }
                        }
                    }
                } label: {
                    ZStack {
                        Circle().fill(recorder.recording ? Color.red : pal.accent)
                        Image(systemName: recorder.recording ? "stop.fill" : (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "mic.fill" : "paperplane.fill"))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 42, height: 42)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(pal.bar)
            .opacity((chat.enabled && chat.bannedFor == 0) ? 1 : 0.55)
            .disabled(!chat.enabled || chat.bannedFor > 0)
        }
    }

    private func repliedMessage(for msg: ChatMessage) -> ChatMessage? {
        guard let id = msg.replyTo else { return nil }
        return chat.messages.first(where: { $0.id == id })
    }

    private func showSeparator(_ msgs: [ChatMessage], _ index: Int) -> Bool {
        guard index > 0, index < msgs.count else { return index == 0 }
        return dayKey(msgs[index].at) != dayKey(msgs[index - 1].at)
    }

    private func dayKey(_ at: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: at))
    }

    private func separatorText(for msg: ChatMessage) -> String {
        let date = Date(timeIntervalSince1970: msg.at)
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "HOJE" }
        if cal.isDateInYesterday(date) { return "ONTEM" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "pt_BR")
        f.dateFormat = "dd/MM/yyyy"
        return f.string(from: date)
    }

    private func shrinkPhoto(_ data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let side = max(img.size.width, img.size.height)
        guard side > 0 else { return nil }
        let scale = min(1, 900 / side)
        let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        let small = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        for qualidade in stride(from: 0.7, through: 0.25, by: -0.15) {
            if let dados = small.jpegData(compressionQuality: qualidade), dados.count < 480_000 {
                return dados
            }
        }
        return small.jpegData(compressionQuality: 0.2)
    }

    private func sendNow() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if chat.send(text, replyTo: replyTo?.id) {
            draft = ""
            replyTo = nil
        }
    }
}

// MARK: - Perfil

struct ChatProfileView: View {
    @Binding var name: String
    @Binding var darkTheme: Bool
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var photoData: Data?
    /// foto que ja esta publicada (aparece assim que a tela abre)
    @State private var fotoAtual: Data?
    @State private var pickerItem: PhotosPickerItem?
    @State private var agora = Date()
    @State private var salvando = false
    @State private var erro: String?

    private var pal: ChatPalette { ChatPalette(dark: darkTheme) }
    private var esperaNome: Double { max(0, chat.nameNextAt - agora.timeIntervalSince1970) }
    private var esperaFoto: Double { max(0, chat.photoNextAt - agora.timeIntervalSince1970) }
    private var nomeMudou: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines) != chat.myName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var podeSalvar: Bool {
        guard !salvando else { return false }
        if nomeMudou && esperaNome > 0 && !chat.isAdmin { return false }
        if photoData != nil && esperaFoto > 0 && !chat.isAdmin { return false }
        return nomeMudou || photoData != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Seu nome no chat") {
                    TextField("Nome", text: $name)
                        .disabled(esperaNome > 0 && !chat.isAdmin && !nomeMudou)
                    if esperaNome > 0 && !chat.isAdmin {
                        Text("Você já trocou o nome. Pode trocar de novo em \(tempoCurto(esperaNome)).")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                    }
                }

                Section("Foto de perfil") {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(pal.accent.opacity(0.2))
                            if let mostrada = photoData ?? fotoAtual, let img = UIImage(data: mostrada) {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFill()
                                    .clipShape(Circle())
                            } else {
                                Image(systemName: "person.fill")
                                    .font(.system(size: 22))
                                    .foregroundStyle(pal.accent)
                            }
                        }
                        .frame(width: 56, height: 56)

                        PhotosPicker(selection: $pickerItem, matching: .images) {
                            Text(photoData == nil ? "Escolher foto" : "Trocar foto")
                        }
                        .disabled(esperaFoto > 0 && !chat.isAdmin)
                    }
                    Text("Sua foto aparece na hora no chat. O dono pode remover se não prestar.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if esperaFoto > 0 && !chat.isAdmin {
                        Text("Você já trocou a foto. Pode trocar de novo em \(tempoCurto(esperaFoto)).")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                    }
                    if chat.hasAvatar {
                        Label("Foto publicada", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("Sem foto", systemImage: "person.crop.circle.badge.questionmark")
                            .foregroundStyle(.orange)
                    }
                }

                Section("Aparência") {
                    Picker("Tema", selection: $darkTheme) {
                        Text("Escuro").tag(true)
                        Text("Claro").tag(false)
                    }
                    .pickerStyle(.segmented)
                }

                if let erro {
                    Section {
                        Text(erro)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await salvar() }
                    } label: {
                        HStack {
                            Spacer()
                            if salvando { ProgressView().padding(.trailing, 6) }
                            Text(salvando ? "Salvando..." : "Salvar")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(!podeSalvar)
                }
            }
            .navigationTitle("Meu perfil")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Fechar") { dismiss() }
                }
            }
            .onAppear {
                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == "Usuário" {
                    name = chat.myName
                }
                Task {
                    await chat.loadMe()
                    if chat.hasAvatar {
                        fotoAtual = await chat.avatar(chat.myHash)
                    }
                }
            }
            .task {
                while !Task.isCancelled {
                    agora = Date()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            .onChange(of: pickerItem) { item in
                guard let item else { return }
                Task {
                    erro = nil
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let pequena = chatDownscale(data, maxSide: 640, quality: 0.75) {
                        photoData = pequena
                    } else {
                        erro = "Não consegui ler essa foto. Tente outra."
                    }
                }
            }
        }
    }

    private func salvar() async {
        erro = nil
        salvando = true
        defer { salvando = false }
        let jpeg = photoData.flatMap { chatDownscale($0, maxSide: 640, quality: 0.75) }
        let ok = await chat.saveProfile(name: name, jpeg: jpeg)
        if ok {
            if let jpeg { fotoAtual = jpeg }
            dismiss()
        } else {
            erro = chat.lockToast ?? "Não deu para salvar. Se você trocou o nome ou a foto há pouco, espere o tempo do aviso."
        }
    }

    private func tempoCurto(_ s: Double) -> String {
        let t = Int(s)
        if t >= 3600 { return "\(t / 3600)h" + ((t % 3600) / 60 > 0 ? " \((t % 3600) / 60)min" : "") }
        if t >= 60 { return "\(t / 60)min" }
        return "\(t) seg"
    }
}

/// Reduz e comprime a foto antes de subir (o servidor só aceita até 400 KB).
func chatDownscale(_ data: Data, maxSide: CGFloat, quality: CGFloat) -> Data? {
    guard let img = UIImage(data: data) else { return nil }
    let side = max(img.size.width, img.size.height)
    guard side > 0 else { return nil }
    let scale = min(1, maxSide / side)
    let newSize = CGSize(width: img.size.width * scale, height: img.size.height * scale)
    let renderer = UIGraphicsImageRenderer(size: newSize)
    let small = renderer.image { _ in
        img.draw(in: CGRect(origin: .zero, size: newSize))
    }
    return small.jpegData(compressionQuality: quality)
}

// MARK: - Botão flutuante

struct ChatGroupSheet: View {
    @Binding var darkTheme: Bool
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var bio = ""
    @State private var foto: Data?
    @State private var item: PhotosPickerItem?
    @State private var salvando = false
    @State private var remover = false

    private var pal: ChatPalette { ChatPalette(dark: darkTheme) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Foto do grupo") {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle().fill(pal.accent.opacity(0.2))
                            if let foto, let img = UIImage(data: foto) {
                                Image(uiImage: img).resizable().scaledToFill().clipShape(Circle())
                            } else if let img = chat.groupImage {
                                Image(uiImage: img).resizable().scaledToFill().clipShape(Circle())
                            } else {
                                Image(systemName: "bubble.left.and.bubble.right.fill")
                                    .font(.system(size: 22))
                                    .foregroundStyle(pal.accent)
                            }
                        }
                        .frame(width: 64, height: 64)

                        if chat.isAdmin {
                            VStack(alignment: .leading, spacing: 8) {
                                PhotosPicker(selection: $item, matching: .images) {
                                    Text("Escolher foto")
                                }
                                if chat.groupHasPhoto {
                                    Button(role: .destructive) {
                                        remover = true
                                        Task {
                                            await chat.saveGroup(bio: nil, photo: nil, removePhoto: true)
                                            remover = false
                                        }
                                    } label: {
                                        Text(remover ? "Removendo..." : "Remover foto")
                                    }
                                }
                            }
                        } else {
                            Text("Só o dono do chat pode trocar.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Bio do grupo") {
                    if chat.isAdmin {
                        TextField("Ex: Chat oficial das IPAs", text: $bio, axis: .vertical)
                            .lineLimit(1...3)
                    } else {
                        Text(chat.groupBio.isEmpty ? "Sem bio" : chat.groupBio)
                    }
                }

                if chat.isAdmin {
                    Section {
                        Button(salvando ? "Salvando..." : "Salvar") {
                            salvando = true
                            Task {
                                let jpeg = foto.flatMap { reduzir($0) }
                                await chat.saveGroup(bio: bio, photo: jpeg)
                                salvando = false
                                dismiss()
                            }
                        }
                        .disabled(salvando)
                    }
                }
            }
            .navigationTitle("Grupo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Fechar") { dismiss() }
                }
            }
            .task {
                bio = chat.groupBio
                await chat.loadGroup()
                if bio.isEmpty { bio = chat.groupBio }
            }
            .onChange(of: item) { novo in
                guard let novo else { return }
                Task {
                    if let raw = try? await novo.loadTransferable(type: Data.self) { foto = raw }
                }
            }
        }
    }

    private func reduzir(_ data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let side = max(img.size.width, img.size.height)
        let escala = min(1, 640 / max(side, 1))
        let size = CGSize(width: img.size.width * escala, height: img.size.height * escala)
        let renderer = UIGraphicsImageRenderer(size: size)
        let pequena = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        return pequena.jpegData(compressionQuality: 0.75)
    }
}

struct ChatSetupView: View {
    @Binding var darkTheme: Bool
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var nome = ""
    @State private var foto: Data?
    @State private var item: PhotosPickerItem?
    @State private var salvando = false
    @State private var pronto = false

    private var pal: ChatPalette { ChatPalette(dark: darkTheme) }

    private var nomeValido: Bool {
        let limpo = nome.trimmingCharacters(in: .whitespacesAndNewlines)
        return limpo.count >= 2 && limpo.rangeOfCharacter(from: .letters) != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 18) {
                    hero
                    fotoEscolha
                    campoNome
                    regras
                    if pronto { confirmacao }
                    botaoEntrar
                }
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .background(fundo.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("TROPA DO D")
                        .font(.system(size: 13, weight: .heavy, design: .rounded))
                        .tracking(1.4)
                        .foregroundStyle(.white)
                }
            }
            .toolbarBackground(pal.header, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .onChange(of: item) { novo in
                guard let novo else { return }
                Task {
                    if let raw = try? await novo.loadTransferable(type: Data.self),
                       let img = UIImage(data: raw) {
                        let side = max(img.size.width, img.size.height)
                        let escala = min(1, 640 / max(side, 1))
                        let size = CGSize(width: img.size.width * escala, height: img.size.height * escala)
                        let renderer = UIGraphicsImageRenderer(size: size)
                        let pequena = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
                        foto = pequena.jpegData(compressionQuality: 0.75)
                    }
                }
            }
        }
    }

    private var fundo: some View {
        ZStack {
            pal.bg
            LinearGradient(colors: [pal.accent.opacity(darkTheme ? 0.26 : 0.14), .clear],
                           startPoint: .top, endPoint: .center)
        }
    }

    private var hero: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [pal.accent.opacity(0.55), pal.accent.opacity(0.02)],
                                         center: .center, startRadius: 2, endRadius: 86))
                    .frame(width: 150, height: 150)
                Circle()
                    .fill(Color.black.opacity(0.45))
                    .frame(width: 94, height: 94)
                Circle()
                    .stroke(pal.accent, lineWidth: 2.5)
                    .frame(width: 94, height: 94)
                Image(systemName: "flame.fill")
                    .font(.system(size: 42, weight: .black))
                    .foregroundStyle(pal.accent)
                    .shadow(color: pal.accent.opacity(0.8), radius: 12)
            }
            .padding(.top, 4)

            Text("TROPA DO D")
                .font(.system(size: 27, weight: .black, design: .rounded))
                .tracking(2)
                .foregroundStyle(pal.text)

            Text("CHAT OFICIAL")
                .font(.system(size: 10, weight: .heavy))
                .tracking(4)
                .foregroundStyle(pal.accent)

            Text("Escolha sua imagem e o nome que você quer usar.\nÉ assim que a tropa vai te ver no chat.")
                .font(.system(size: 12.5))
                .foregroundStyle(pal.sub)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
        }
    }

    private var fotoEscolha: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle().fill(pal.accent.opacity(0.14))
                    if let foto, let img = UIImage(data: foto) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.system(size: 36))
                            .foregroundStyle(pal.accent)
                    }
                }
                .frame(width: 108, height: 108)
                .overlay(Circle().stroke(pal.accent.opacity(0.7), lineWidth: 1.5))

                PhotosPicker(selection: $item, matching: .images) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(pal.accent, in: Circle())
                        .overlay(Circle().stroke(pal.bg, lineWidth: 2))
                }
            }
            Text(foto == nil ? "Escolha sua foto" : "Trocar foto")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(pal.accent)
        }
    }

    private var campoNome: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SEU NOME NA TROPA")
                .font(.system(size: 10.5, weight: .heavy))
                .tracking(1.2)
                .foregroundStyle(pal.sub)
            TextField("Como quer ser chamado?", text: $nome)
                .textFieldStyle(.plain)
                .onChange(of: nome) { novo in
                    if novo.count > 20 { nome = String(novo.prefix(20)) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(pal.field, in: RoundedRectangle(cornerRadius: 13))
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(pal.accent.opacity(nome.isEmpty ? 0.25 : 0.65), lineWidth: 1))
                .foregroundStyle(pal.text)
        }
    }

    private var regras: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 12, weight: .bold))
                Text("REGRAS DA TROPA")
                    .font(.system(size: 10.5, weight: .heavy))
                    .tracking(1)
            }
            .foregroundStyle(pal.accent)
            Text("Sem nome ou foto imprópria. Xingamento, spam e conteúdo adulto dão castigo e depois banimento do chat.")
                .font(.system(size: 12))
                .foregroundStyle(pal.sub)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(pal.field.opacity(0.65), in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(pal.accent.opacity(0.18), lineWidth: 1))
    }

    private var confirmacao: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 30))
                .foregroundStyle(pal.accent)
            Text("Parabéns, seu perfil foi criado!")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(pal.text)
            Text("Já pode conversar com a tropa.")
                .font(.system(size: 12))
                .foregroundStyle(pal.sub)
        }
    }

    private var botaoEntrar: some View {
        Button {
            salvando = true
            Task {
                await chat.saveProfile(name: nome.trimmingCharacters(in: .whitespacesAndNewlines), jpeg: foto)
                salvando = false
                pronto = true
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                chat.needsSetup = false
                dismiss()
            }
        } label: {
            HStack(spacing: 8) {
                if salvando {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "flame.fill").font(.system(size: 14, weight: .bold))
                }
                Text(salvando ? "ENTRANDO..." : "ENTRAR NA TROPA")
                    .font(.system(size: 14.5, weight: .heavy))
                    .tracking(0.8)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                LinearGradient(colors: [pal.accent, pal.accent.opacity(0.75)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 15)
            )
            .shadow(color: pal.accent.opacity(0.45), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(!nomeValido || salvando)
        .opacity(nomeValido ? 1 : 0.55)
    }
}

struct ChatReader: Identifiable {
    let name: String
    let kh: String
    let admin: Bool
    var id: String { kh.isEmpty ? name : kh }
}

/// Lista de quem já leu a mensagem (aparece no menu "Quem viu").
struct ChatReadersSheet: View {
    let messageId: Int
    let pal: ChatPalette
    @Environment(\.dismiss) private var dismiss
    @State private var leitores: [ChatReader] = []
    @State private var carregando = true

    var body: some View {
        NavigationStack {
            Group {
                if carregando {
                    ProgressView("Carregando...")
                        .tint(pal.accent)
                        .foregroundStyle(pal.sub)
                } else if leitores.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 30))
                            .foregroundStyle(pal.sub)
                        Text("Ninguém viu ainda")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(pal.text)
                        Text("Quando alguém abrir o chat, aparece aqui.")
                            .font(.system(size: 12))
                            .foregroundStyle(pal.sub)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(leitores) { pessoa in
                        HStack(spacing: 10) {
                            ChatAvatar(kh: pessoa.kh, name: pessoa.name, size: 34)
                            ChatNameText(name: pessoa.name, admin: pessoa.admin, size: 14)
                            Spacer(minLength: 0)
                            if pessoa.admin {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.3))
                            }
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(pal.tick)
                        }
                        .listRowBackground(pal.bar)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(pal.bg.ignoresSafeArea())
            .navigationTitle(leitores.isEmpty ? "Quem viu" : "Quem viu (\(leitores.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fechar") { dismiss() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(pal.accent)
                }
            }
            .task {
                leitores = await ChatService.shared.quemViu(messageId)
                carregando = false
            }
        }
    }
}

struct FichaAlvo: Identifiable {
    let kh: String
    var mid: Int? = nil
    var id: String { "\(kh)-\(mid ?? 0)" }
}

func tempoRestante(_ segundos: Int?) -> String {
    guard let segundos, segundos > 0 else { return "expirada" }
    let d = segundos / 86400
    let h = (segundos % 86400) / 3600
    let m = (segundos % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)min" }
    return "\(m)min"
}

struct ChatUserSheet: View {
    let kh: String
    var mid: Int? = nil
    let pal: ChatPalette
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copiou = false
    @State private var novoNome = ""
    @State private var fotoItem: PhotosPickerItem?
    @State private var mexendo = false

    var body: some View {
        NavigationStack {
            Form {
                if let f = chat.ficha {
                    Section("Pessoa") {
                        linha("Nome no chat", (f["chat_name"] as? String) ?? "—")
                        linha("App", ((f["app"] as? String) ?? "—").uppercased())
                        linha("Revendedor", (f["reseller"] as? String) ?? "direto")
                        linha("Telegram", (f["telegram_user"] as? Int).map { String($0) } ?? "—")
                    }
                    Section("Key") {
                        let chave = f["key"] as? String
                        Text(chave ?? "ainda não registrada")
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                        if let chave {
                            Button {
                                UIPasteboard.general.string = chave
                                copiou = true
                            } label: {
                                Label(copiou ? "Copiada" : "Copiar key", systemImage: "doc.on.doc")
                            }
                        } else if let aviso = f["detail"] as? String {
                            Text(aviso)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("Tempo") {
                        let vitalicia = (f["lifetime"] as? Bool) == true
                        let expiraTexto = f["expires_at"] as? String
                        let restante = f["remaining"] as? Int
                        linha("Restante", restante.map { tempoRestante($0) } ?? (vitalicia ? "vitalícia" : "sem data"))
                        linha("Expira em", expiraTexto ?? (vitalicia ? "vitalícia" : "sem data"))
                        linha("Status", (f["active"] as? Bool) == true ? "ativa" : "desativada")
                        if expiraTexto == nil && !vitalicia {
                            Text("A validade aparece aqui depois que a pessoa abre o app uma vez com essa key.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("Nome e foto da pessoa") {
                        HStack {
                            TextField("Nome no chat", text: $novoNome)
                                .textInputAutocapitalization(.words)
                            Button("Salvar") {
                                let nome = novoNome.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard nome.count >= 2 else { return }
                                mexendo = true
                                Task {
                                    await chat.modSetProfile(kh: kh, name: nome, jpeg: nil)
                                    mexendo = false
                                }
                            }
                            .disabled(mexendo || novoNome.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
                        }
                        PhotosPicker(selection: $fotoItem, matching: .images) {
                            Label("Trocar a foto dele", systemImage: "photo.on.rectangle")
                        }
                        Button(role: .destructive) {
                            mexendo = true
                            Task {
                                await chat.modSetProfile(kh: kh, name: nil, jpeg: nil, removePhoto: true)
                                mexendo = false
                            }
                        } label: {
                            Label("Remover foto", systemImage: "trash")
                        }
                        .disabled(mexendo)
                        Text("Só o dono vê isso. A pessoa não pode desfazer.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Section("Moderação") {
                        Button { Task { @MainActor in chat.modMute(kh: kh, minutes: 60) } } label: {
                            Label("Silenciar 1 hora", systemImage: "speaker.slash")
                        }
                        Button(role: .destructive) { Task { @MainActor in chat.modBan(kh: kh, hours: 24) } } label: {
                            Label("Banir 24 horas", systemImage: "hand.raised.fill")
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Carregando...")
                    }
                }
            }
            .navigationTitle("Ficha")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Fechar") { dismiss() }
                }
            }
            .task {
                await chat.loadUser(kh: kh, mid: mid)
                if let f = chat.ficha, let nome = f["chat_name"] as? String {
                    novoNome = nome
                }
            }
            .onChange(of: fotoItem) { item in
                guard let item else { return }
                mexendo = true
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let jpeg = chatDownscale(data, maxSide: 640, quality: 0.75) {
                        await chat.modSetProfile(kh: kh, name: nil, jpeg: jpeg)
                    }
                    mexendo = false
                }
            }
        }
    }

    private func linha(_ titulo: String, _ valor: String) -> some View {
        HStack {
            Text(titulo)
                .foregroundStyle(.secondary)
            Spacer()
            Text(valor)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct ChatAdminPanel: View {
    @Binding var darkTheme: Bool
    @ObservedObject var chat = ChatService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var termo = ""

    private var pal: ChatPalette { ChatPalette(dark: darkTheme) }

    var body: some View {
        NavigationStack {
            List {
                Section("Buscar revendedor ou key") {
                    HStack {
                        TextField("Nome do revendedor ou key", text: $termo)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Buscar") {
                            Task { await chat.findReseller(termo) }
                        }
                    }
                }
                if chat.buscando {
                    HStack { ProgressView(); Text("Buscando...") }
                }
                if let info = chat.buscaInfo {
                    Section("Resultado") {
                        HStack {
                            Text((info["reseller"] as? String) ?? "—")
                                .font(.headline)
                            Spacer()
                            Text("\((info["valid"] as? Int) ?? 0) válidas de \((info["total"] as? Int) ?? 0)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Limpar conversa") {
                    Button(role: .destructive) {
                        Task { await chat.clearChat() }
                    } label: {
                        Label("Apagar todas as mensagens", systemImage: "trash")
                    }
                }
                if !chat.busca.isEmpty {
                    Section("Keys") {
                        ForEach(Array(chat.busca.enumerated()), id: \.offset) { _, item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text((item["key"] as? String) ?? "—")
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                HStack(spacing: 8) {
                                    Text(tempoRestante(item["remaining"] as? Int))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle((item["remaining"] as? Int ?? 0) > 0 ? Color.green : Color.red)
                                    Text((item["app"] as? String) ?? "")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                    Text((item["used"] as? Bool) == true ? "em uso" : "livre")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Painel ADM")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Fechar") { dismiss() }
                }
            }
        }
    }
}

struct ChatHeaderButton: View {
    @ObservedObject var chat = ChatService.shared
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        LinearGradient(colors: [Color(red: 0.16, green: 0.86, blue: 0.56),
                                                Color(red: 0.0, green: 0.60, blue: 0.44)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.25), lineWidth: 1))
                if chat.unread > 0 {
                    Text(chat.unread > 99 ? "99+" : "\(chat.unread)")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color(red: 0.9, green: 0.12, blue: 0.12), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.9), lineWidth: 1))
                        .offset(x: 5, y: -5)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Chat das IPAs")
        .task { chat.start() }
        .sheet(isPresented: $open, onDismiss: { chat.viewing = false }) {
            ChatView()
        }
    }
}
