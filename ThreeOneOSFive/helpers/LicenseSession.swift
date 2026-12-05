import Foundation
import Security
import CryptoKit

// MARK: - Cofre da licenca
// A key fica no Keychain (sobrevive a desinstalar e a atualizar o app). O
// UserDefaults continua sendo lido apenas para migrar quem ja tinha a key la.
enum LicenseVault {
    private static let service = "com.apple.mobile.MobileHouseArrest.license-vault"

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    static func write(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func erase(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class LicenseSession: ObservableObject {
    enum State: Equatable {
        case locked
        case checking
        case authorized
    }

    @Published private(set) var state: State = .locked
    @Published var message = "Digite a sua key para entrar"
    @Published var isError = false

    @Published private var countdown: LicenseCountdown?
    private var requestInFlight = false
    private var lastAttempt = ContinuousClock.now

    var remainingTimeText: String {
        countdown?.text() ?? "Verificando…"
    }

    func expireIfNeeded() {
        guard isAuthorized, let countdown, !countdown.lifetime,
              countdown.remaining() == 0 else { return }
        state = .locked
        message = "Key expirada"
        isError = true
    }

    func refreshIfNeeded() async {
        guard isAuthorized, !requestInFlight,
              lastAttempt.duration(to: .now) >= .seconds(300) else { return }
        await restoreAccess()
    }

    private var sessionID: String?

    /// Key salva: cofre do Keychain primeiro; se so existir no UserDefaults
    /// (versao antiga), migra na hora para o cofre.
    var storedKey: String? {
        if let salva = LicenseVault.read("license-key"), !salva.isEmpty { return salva }
        if let antiga = UserDefaults.standard.string(forKey: savedKeyName), !antiga.isEmpty {
            LicenseVault.write(antiga, account: "license-key")
            return antiga
        }
        return nil
    }

    var storedExpiry: Double {
        if let texto = LicenseVault.read("license-expiry"), let valor = Double(texto) { return valor }
        let antiga = UserDefaults.standard.double(forKey: savedExpiryName)
        if antiga > 0 { LicenseVault.write(String(antiga), account: "license-expiry") }
        return antiga
    }

    var storedLifetime: Bool {
        if let texto = LicenseVault.read("license-lifetime") { return texto == "1" }
        let antiga = UserDefaults.standard.bool(forKey: savedLifetimeName)
        if antiga { LicenseVault.write("1", account: "license-lifetime") }
        return antiga
    }

    private func remember(key: String?, expiry: Double, lifetime: Bool) {
        if let key, !key.isEmpty { LicenseVault.write(key, account: "license-key") }
        LicenseVault.write(String(expiry), account: "license-expiry")
        LicenseVault.write(lifetime ? "1" : "0", account: "license-lifetime")
        UserDefaults.standard.set(expiry, forKey: savedExpiryName)
        UserDefaults.standard.set(lifetime, forKey: savedLifetimeName)
        if let key, !key.isEmpty { UserDefaults.standard.set(key, forKey: savedKeyName) }
    }

    // Namespaced for the TPD KeyAuth app so a key from an older IPA is never reused.
    private let savedKeyName = "tpd.keyauth.license.v1"
    private let savedExpiryName = "tpd.keyauth.expiry.v1"
    private let savedLifetimeName = "tpd.keyauth.lifetime.v1"
    private let deviceIDName = "rickmods.license.device"
    private let deviceKeychainService = "com.apple.mobile.MobileHouseArrest.license-device"
    private let deviceKeychainAccount = "installation-id"

    init() {
        // Reabre direto no app com a key guardada no aparelho (cofre do Keychain).
        guard let key = storedKey, !key.isEmpty else { return }
        let lifetime = storedLifetime
        let expiry = storedExpiry
        if lifetime || expiry > Date().timeIntervalSince1970 + 30 {
            let remaining = lifetime ? nil : expiry - Date().timeIntervalSince1970
            if let timer = LicenseCountdown(remainingSeconds: remaining, lifetime: lifetime) {
                countdown = timer
                state = .authorized
                message = "Acesso liberado!"
                return
            }
        }
        // Tem a key mas nao tem validade confiavel: valida sozinho, sem pedir de novo.
        state = .checking
        message = "Revalidando sua licença…"
        Task { await self.restoreAccess() }
    }

    var isAuthorized: Bool { state == .authorized }
    var isChecking: Bool { state == .checking }

    func restoreAccess() async {
        guard let key = storedKey, !key.isEmpty else { return }
        await submit(key: key, endpoint: "check", saveOnSuccess: false)
    }

    func chatAccessKey() -> String? {
        guard isAuthorized else { return nil }
        return storedKey
    }

    func activate(key: String) async {
        await submit(key: key, endpoint: "activate", saveOnSuccess: true)
    }

    private var deviceID: String {
        if let stored = loadPersistentDeviceID() {
            return stored
        }
        if let existing = UserDefaults.standard.string(forKey: deviceIDName), !existing.isEmpty {
            savePersistentDeviceID(existing)
            return existing
        }
        let created = UUID().uuidString
        savePersistentDeviceID(created)
        UserDefaults.standard.set(created, forKey: deviceIDName)
        return created
    }

    /// The Keychain survives an app reinstall on the same signed device.
    /// The license API must enforce the device ID it receives on activate/check.
    private func loadPersistentDeviceID() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deviceKeychainService,
            kSecAttrAccount as String: deviceKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              UUID(uuidString: value) != nil else { return nil }
        return value
    }

    private func savePersistentDeviceID(_ value: String) {
        guard UUID(uuidString: value) != nil else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deviceKeychainService,
            kSecAttrAccount as String: deviceKeychainAccount
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }

    private enum AuthError: LocalizedError {
        case rejected(String)
        var errorDescription: String? {
            switch self { case .rejected(let text): return text }
        }
    }

    private func setting(_ name: String) throws -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: name) as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuthError.rejected("Configuração KeyAuth ausente: \(name)")
        }
        return value
    }

    private func request(_ fields: [String: String]) async throws -> [String: Any] {
        guard let url = URL(string: try setting("KEYAUTH_URL")), url.scheme == "https" else {
            throw AuthError.rejected("Configure uma URL HTTPS do KeyAuth.")
        }
        var values = fields
        values["name"] = try setting("KEYAUTH_NAME")
        values["ownerid"] = try setting("KEYAUTH_OWNERID")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = values.sorted { $0.key < $1.key }.map {
            $0.key.addingPercentEncoding(withAllowedCharacters: allowed)! + "=" +
            $0.value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AuthError.rejected("KeyAuth indisponível. Tente novamente.")
        }
        // This unsigned sentinel is only accepted as a rejection, never as authorization.
        if String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "KeyAuth_Invalid" {
            throw AuthError.rejected("Aplicação não encontrada no KeyAuth. Confira KEYAUTH_NAME e KEYAUTH_OWNERID no painel e gere um novo build.")
        }
        // KeyAuth API 1.3 signs timestamp + raw response bytes with Ed25519.
        guard let timestamp = http.value(forHTTPHeaderField: "x-signature-timestamp"),
              let signatureHex = http.value(forHTTPHeaderField: "x-signature-ed25519") else {
            throw AuthError.rejected("O servidor não enviou a assinatura do KeyAuth. Confira a URL da API e a configuração da aplicação.")
        }
        guard let seconds = Double(timestamp), seconds.isFinite,
              abs(Date().timeIntervalSince1970 - seconds) <= 25 else {
            throw AuthError.rejected("O horário da resposta KeyAuth está fora do prazo. Confira data e hora automáticas e tente novamente.")
        }
        guard
              let signature = Self.hex(signatureHex),
              let publicBytes = Self.hex("5586b4bc69c7a4b487e4563a4cd96afd39140f919bd31cea7d1c6a1e8439422b"),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicBytes),
              publicKey.isValidSignature(signature, for: Data(timestamp.utf8) + data) else {
            throw AuthError.rejected("A assinatura da resposta KeyAuth não confere. Acesso bloqueado; tente novamente ou contate o suporte.")
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let success = payload["success"] as? Bool else {
            throw AuthError.rejected("Resposta inválida do KeyAuth.")
        }
        guard success else {
            throw AuthError.rejected(payload["message"] as? String ?? "Key recusada pelo KeyAuth.")
        }
        return payload
    }

    private static func hex(_ value: String) -> Data? {
        let chars = Array(value)
        guard chars.count % 2 == 0 else { return nil }
        var result = Data()
        for index in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[index...index + 1]), radix: 16) else { return nil }
            result.append(byte)
        }
        return result
    }

    private func submit(key rawKey: String, endpoint: String, saveOnSuccess: Bool) async {
        guard !requestInFlight else { return }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            message = "Digite a sua key"
            isError = true
            return
        }
        requestInFlight = true
        defer { requestInFlight = false }
        lastAttempt = .now
        let wasAuthorized = isAuthorized
        if !wasAuthorized { state = .checking }
        isError = false
        message = "Validando sua key…"
        do {
            let resposta = try await validarNoServidor(key: key, acao: saveOnSuccess ? "activate" : "check")
            if let valido = resposta["valid"] as? Bool, valido == false {
                let motivo = (resposta["message"] as? String) ?? ""
                // Key antiga (do KeyAuth) ainda entra: tenta lá antes de trancar.
                if motivo.contains("encontrada") {
                    if let antiga = try? await validarKeyAntiga(key: key), let antiga {
                        countdown = antiga.timer
                        remember(key: key, expiry: antiga.expiry, lifetime: false)
                        message = "Acesso liberado!"
                        state = .authorized
                        return
                    }
                }
                // Só tranca quando o servidor diz, com todas as letras, que a key não vale.
                countdown = nil
                state = .locked
                isError = true
                message = (resposta["message"] as? String) ?? "Key inválida ou expirada."
                return
            }
            guard resposta["valid"] as? Bool == true else {
                throw AuthError.rejected("Resposta inválida do servidor.")
            }
            let vitalicia = (resposta["lifetime"] as? Bool) ?? false
            var validade = Date().timeIntervalSince1970 + 86400 * 3650
            if let numero = resposta["expires_at"] as? NSNumber, numero.doubleValue > 0 {
                validade = numero.doubleValue
            } else if let texto = resposta["expires_at"] as? String, let valor = Double(texto), valor > 0 {
                validade = valor
            }
            if let timer = LicenseCountdown(remainingSeconds: vitalicia ? nil : validade - Date().timeIntervalSince1970,
                                            lifetime: vitalicia) {
                countdown = timer
            }
            remember(key: key, expiry: validade, lifetime: vitalicia)
            message = "Acesso liberado!"
            state = .authorized
        } catch {
            if wasAuthorized {
                // Internet oscilou: mantém a key que já estava validada neste aparelho.
                state = .authorized
                isError = false
                message = "Sem conexão — sua key continua ativa neste aparelho"
                return
            }
            countdown = nil
            state = .locked
            isError = true
            message = "Não consegui falar com o servidor. Confira a internet e tente de novo."
        }
    }

    /// Reserva: valida a key antiga no KeyAuth para ninguém ficar de fora na migração.
    private func validarKeyAntiga(key: String) async throws -> (timer: LicenseCountdown, expiry: Double)? {
        if sessionID == nil {
            let inicial = try await request(["type": "init", "ver": try setting("KEYAUTH_VERSION")])
            guard let id = inicial["sessionid"] as? String, !id.isEmpty else { return nil }
            sessionID = id
        }
        guard let id = sessionID else { return nil }
        let resultado = try await request(["type": "license", "key": key, "hwid": deviceID, "sessionid": id])
        guard let info = resultado["info"] as? [String: Any],
              let assinaturas = info["subscriptions"] as? [[String: Any]] else { return nil }
        let validades = assinaturas.compactMap { assinatura -> Double? in
            if let texto = assinatura["expiry"] as? String { return Double(texto) }
            return (assinatura["expiry"] as? NSNumber)?.doubleValue
        }.filter { $0.isFinite }
        guard let expira = validades.max(),
              let timer = LicenseCountdown(remainingSeconds: expira - Date().timeIntervalSince1970, lifetime: false),
              timer.remaining() > 0 else { return nil }
        return (timer, expira)
    }

    /// Fala com o servidor da Tropa do D (o mesmo que o bot usa para gerar keys).
    private func validarNoServidor(key: String, acao: String) async throws -> [String: Any] {
        var base = FilzaLicense.baseURL
        if base.isEmpty { base = "https://187.127.23.11" }
        if base.hasSuffix("/") { base = String(base.dropLast()) }
        guard var comps = URLComponents(string: base + "/v1/license/" + acao) else {
            throw AuthError.rejected("Endereço do servidor inválido.")
        }
        comps.queryItems = [
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "hwid", value: deviceID)
        ]
        guard let url = comps.url else { throw AuthError.rejected("Endereço do servidor inválido.") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (dados, resposta) = try await URLSession.shared.data(for: req)
        guard let http = resposta as? HTTPURLResponse, http.statusCode == 200 else {
            throw AuthError.rejected("Servidor indisponível. Tente em instantes.")
        }
        guard let obj = try JSONSerialization.jsonObject(with: dados) as? [String: Any] else {
            throw AuthError.rejected("Resposta inválida do servidor.")
        }
        return obj
    }
}


// BEGIN LICENSE COUNTDOWN — pure model, also exercised by the build-time tests.
struct LicenseCountdown {
    let lifetime: Bool
    private let validatedSeconds: Double
    private let checkedAt: ContinuousClock.Instant

    init?(remainingSeconds: Double?, lifetime: Bool, checkedAt: ContinuousClock.Instant = .now) {
        guard lifetime || (remainingSeconds != nil && remainingSeconds!.isFinite && remainingSeconds! >= 0 && remainingSeconds! < Double(Int.max / 2)) else { return nil }
        self.lifetime = lifetime
        self.validatedSeconds = lifetime ? 0 : remainingSeconds!
        self.checkedAt = checkedAt
    }

    func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        let elapsed = checkedAt.duration(to: now).components
        let seconds = max(0, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        return Int(ceil(max(0, validatedSeconds - seconds)))
    }

    func text(at now: ContinuousClock.Instant = .now) -> String {
        if lifetime { return "Vitalícia" }
        let value = remaining(at: now)
        if value == 0 { return "Expirada" }
        let days = value / 86400
        let hours = (value % 86400) / 3600
        let minutes = (value % 3600) / 60
        let seconds = value % 60
        return "\(days)d \(hours)h \(minutes)m \(seconds)s"
    }
}
// END LICENSE COUNTDOWN
