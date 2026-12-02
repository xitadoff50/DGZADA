import Foundation

/// Protege a identidade canônica do canal de distribuição do app.
/// O canal oficial está codificado em três partes para dificultar
/// buscas e substituição em texto plano num app crackeado.
enum BrandProtection {

    // MARK: - Canal canônico (Tropa do D — WhatsApp)
    // URL dividida em 3 partes: https://whatsapp.com/channel/0029Vb7aJm8FnSzIUyHLvb0h
    private static let p1 = "https://whatsapp"
    private static let p2 = ".com/channel/"
    private static let p3 = "0029Vb7aJm8FnSzIUyHLvb0h"

    /// URL canônica reconstituída em tempo de execução.
    static var canonicalChannelURL: String { p1 + p2 + p3 }

    /// True se o canal canônico ainda está intacto no binário.
    /// Um cracker que reembalar o app e alterar BrandLinks.community
    /// sem remontar este enum fará este check falhar.
    static var canonicalChannelIsIntact: Bool {
        // Verifica que a URL canônica pode ser reconstituída e bate com
        // o valor hardcoded em BrandLinks.community
        let rebuilt = canonicalChannelURL
        guard !rebuilt.isEmpty, rebuilt.hasPrefix("https://"), rebuilt.count > 30 else {
            log("brandprotection: canal canônico não pôde ser reconstituído")
            return false
        }
        // BrandLinks.community deve ser idêntico à URL canônica
        let live = BrandLinks.community.absoluteString
        guard live == rebuilt else {
            log("brandprotection: BrandLinks.community diverge do canal canônico — bloqueando")
            return false
        }
        return true
    }
}
