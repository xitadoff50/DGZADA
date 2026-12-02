import Foundation
import CryptoKit
import Security

/// Abre os pacotes selados que vem do servidor e fixa o certificado da API.
enum SealedTransport {
    private static let aad = Data("tpd.seal.v1".utf8)

    enum Failure: LocalizedError {
        case noKey, malformed, rejected
        var errorDescription: String? {
            switch self {
            case .noKey: return "Chave de pacote ausente."
            case .malformed: return "Pacote selado inválido."
            case .rejected: return "Conexão não confiável."
            }
        }
    }

    private static var key: SymmetricKey? {
        // Chave montada em pedaços na memória (não fica legível no Info.plist).
        let mascara: [UInt8] = [123, 78, 42, 114, 220, 160, 13, 241, 246, 22, 170, 190, 244, 210, 60, 190, 152, 90, 95, 154, 194, 251, 116, 203, 206, 149, 213, 148, 227, 209, 150, 230]
        let pedacos: [[UInt8]] = [[55, 234, 115, 154, 239, 54, 182, 211, 200, 87, 210, 215, 6, 53, 87, 9], [158, 211, 123, 142, 120, 31, 16, 6, 165, 239, 121, 13, 159, 16, 176, 95]]
        var bytes: [UInt8] = []
        var i = 0
        for pedaco in pedacos {
            for b in pedaco {
                bytes.append(b ^ mascara[i % mascara.count])
                i += 1
            }
        }
        guard bytes.count == 32 else { return nil }
        return SymmetricKey(data: Data(bytes))
    }

    /// blob = nonce(12) || ciphertext || tag(16), AES-256-GCM com AAD fixo.
    static func open(_ blob: Data, enc: String?) throws -> Data {
        guard let enc, enc.uppercased() == "A256GCM" else { return blob }
        guard blob.count > 28, let key else { throw Failure.malformed }
        let nonce = try AES.GCM.Nonce(data: blob.prefix(12))
        let body = blob.dropFirst(12)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: body.dropLast(16), tag: body.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }
}

/// Sessão que recusa qualquer certificado fora dos pins conhecidos.
final class PinnedSession: NSObject, URLSessionDelegate {
    static let shared = PinnedSession()

    private static var pins: Set<String> {
        (Bundle.main.object(forInfoDictionaryKey: "TlsPins") as? [String]).map(Set.init) ?? []
    }

    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard PinnedSession.accepts(trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// Mesma checagem usada pelo delegate, para o chat e o tema reaproveitarem.
    static func accepts(_ trust: SecTrust) -> Bool {
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else { return false }
        let known = pins
        guard !known.isEmpty else { return true }
        let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        return chain.contains { certificate in
            guard let hash = spkiHash(certificate) else { return false }
            return known.contains(hash)
        }
    }

    /// SHA-256 (base64) do SubjectPublicKeyInfo do certificado.
    static func spkiHash(_ certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        let header: Data
        switch SecKeyCopyAttributes(key) as? [String: Any] {
        case let attributes? where (attributes[kSecAttrKeyType as String] as? String) == (kSecAttrKeyTypeECSECPrimeRandom as String):
            // P-256: 26 bytes fixos de cabeçalho DER.
            header = Data([0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
                           0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00])
        default:
            // RSA: cabeçalho PKCS#1 -> SPKI.
            header = Data([0x30, 0x82, 0x01, 0x22, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86,
                           0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0F, 0x00])
        }
        let spki = header + raw
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }
}
