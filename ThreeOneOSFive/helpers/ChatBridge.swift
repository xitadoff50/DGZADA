import Foundation
import Security

/// Ponte entre a tela de chat (vinda do projeto Moreau) e a licença deste app.
/// A key é a mesma que o app já guarda depois do login no KeyAuth.
enum FilzaLicense {
    static var baseURL: String {
        let bruto = (Bundle.main.object(forInfoDictionaryKey: "PatchAPIBaseURL") as? String) ?? ""
        return bruto.hasSuffix("/") ? String(bruto.dropLast()) : bruto
    }

    static func savedKey() -> String? {
        if let salva = LicenseVault.read("license-key"), !salva.isEmpty { return salva }
        guard let chave = UserDefaults.standard.string(forKey: "tpd.keyauth.license.v1"),
              !chave.isEmpty else { return nil }
        return chave
    }

    /// Mesmo identificador de aparelho usado no login (Keychain sobrevive à reinstalação).
    static func deviceHWID() -> String {
        let servico = "com.apple.mobile.MobileHouseArrest.license-device"
        let conta = "installation-id"
        let consulta: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: servico,
            kSecAttrAccount as String: conta,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var resultado: CFTypeRef?
        if SecItemCopyMatching(consulta as CFDictionary, &resultado) == errSecSuccess,
           let dados = resultado as? Data,
           let valor = String(data: dados, encoding: .utf8),
           UUID(uuidString: valor) != nil {
            return valor
        }
        let nomePadrao = "rickmods.license.device"
        if let salvo = UserDefaults.standard.string(forKey: nomePadrao), !salvo.isEmpty {
            return salvo
        }
        let novo = UUID().uuidString
        let inserir: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: servico,
            kSecAttrAccount as String: conta,
            kSecValueData as String: Data(novo.utf8)
        ]
        SecItemDelete(inserir as CFDictionary)
        SecItemAdd(inserir as CFDictionary, nil)
        UserDefaults.standard.set(novo, forKey: nomePadrao)
        return novo
    }
}

extension RemoteThemeStore {
    /// A tela de chat assina as mensagens com a logo deste app.
    static var appSlug: String { RemoteThemeConfig.appSlug }
}

/// Nada de pacote, sobra de versao antiga ou pasta visivel em "Arquivos".
/// Roda a cada abertura do app.
enum PrivacidadeArquivos {
    static func limparDocuments(fileManager: FileManager = .default) {
        guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let conhecidos = ["FilzaFiles", ".workspaces", ".fp-session", "SeedPatches", "Patches"]
        for nome in conhecidos {
            try? fileManager.removeItem(at: docs.appendingPathComponent(nome, isDirectory: true))
        }
        guard let soltos = try? fileManager.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else { return }
        for url in soltos where ["3105", "r7v", "dat", "ipa", "zip"].contains(url.pathExtension.lowercased()) {
            try? fileManager.removeItem(at: url)
        }
        // Se a pasta ficou vazia, apaga ela mesma: sem pasta nao ha o que
        // aparecer em "Arquivos". O sistema recria na proxima gravacao.
        if let restante = try? fileManager.contentsOfDirectory(atPath: docs.path), restante.isEmpty {
            try? fileManager.removeItem(at: docs)
        }
        // Restos de outro app da familia no mesmo container (mesmo bundle id):
        // eles guardam os pacotes em Application Support/.fp-session. Nao e
        // nosso, entao sai daqui. A nossa biblioteca fica em PatchProjects.
        if let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            for nome in [".fp-session", ".workspaces"] {
                try? fileManager.removeItem(at: support.appendingPathComponent(nome, isDirectory: true))
            }
        }
    }
}
