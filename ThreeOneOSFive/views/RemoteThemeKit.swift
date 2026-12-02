//
//  RemoteThemeKit.swift
//
//  Fundo de tela trocado pelo Telegram, sem atualizar o app.
//
//  Como funciona: o app pergunta ao seu servidor qual é a imagem/vídeo de cada
//  tela. O servidor responde um JSON pequeno com a URL e o SHA-256 do arquivo.
//  O app baixa, confere o hash e só então troca o fundo — com fade. Enquanto o
//  download não termina, o fundo padrão continua na tela, então nunca aparece
//  tela preta.
//
//  Instalação:
//  1. Arraste este arquivo para o seu projeto (Xcode: Add Files to...).
//  2. Preencha RemoteThemeConfig.manifestURL com o endereço do seu servidor.
//  3. No seu App / SceneDelegate, chame RemoteThemeStore.shared.bootstrap().
//  4. Onde hoje você usa o fundo, use:
//         RemoteThemeBackground(slot: .dashboard) { SeuFundoPadrao() }
//  5. Quando o app voltar do segundo plano, chame refreshIfNeeded().
//

import SwiftUI
import UIKit
import AVFoundation
import CryptoKit

// MARK: - Configuração

public enum RemoteThemeConfig {
    /// Endereço do manifesto servido pelo SEU servidor.
    /// Exemplo: https://seudominio.com/v2/theme/ios?app=meuapp
    public static var manifestURL: URL? {
        if let custom = Bundle.main.object(forInfoDictionaryKey: "RemoteThemeManifestURL") as? String,
           !custom.isEmpty { return URL(string: custom) }
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "PatchAPIBaseURL") as? String,
              let base = URL(string: raw), base.scheme == "https" else { return nil }
        var parts = URLComponents(url: base.appendingPathComponent("v2/theme/ios"), resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "app", value: appSlug)]
        return parts?.url
    }

    /// Nome curto do app no manifesto (o mesmo do arquivo de configuração
    /// do servidor). Serve para o mesmo servidor atender mais de um app.
    public static var appSlug = "tropa-do-d"

    /// Nome da pasta de cache dentro do Application Support.
    public static var cacheFolder = ".remote-theme"

    /// Quanto escurecer por cima do fundo, para o texto continuar legível.
    public static var overlayOpacity = 0.30
}

/// Telas que aceitam fundo remoto.
public enum RemoteThemeSlot: String, CaseIterable {
    /// Tela de key / ativação.
    case activation
    /// Tela principal, depois da key.
    case dashboard
}

enum RemoteThemeKind: String {
    case image
    case video
}

// MARK: - Store

/// Busca, guarda em disco e publica os fundos enviados pelo bot.
///
/// Regras que evitam tela preta e "piscada":
/// 1. o fundo padrão do app fica SEMPRE desenhado por baixo;
/// 2. imagem/vídeo em cache são lidos do disco antes de qualquer rede;
/// 3. a troca só acontece quando o arquivo novo já foi baixado e conferido
///    (SHA-256), e entra com fade por cima — nunca há quadro vazio;
/// 4. fundo animado mostra primeiro o "poster" (quadro parado) e só depois
///    revela o vídeo em loop.
public final class RemoteThemeStore: ObservableObject {
    public static let shared = RemoteThemeStore()

    /// Imagem parada de cada tela (fundo estático ou poster do vídeo).
    @Published public private(set) var images: [RemoteThemeSlot: UIImage] = [:]
    /// Vídeo em loop de cada tela, quando o fundo é animado.
    @Published public private(set) var videos: [RemoteThemeSlot: URL] = [:]
    /// Muda a cada troca de fundo; a view usa para animar o fade.
    @Published public private(set) var revision = 0

    private let queue = DispatchQueue(label: "remote-theme", qos: .utility)
    private var isRefreshing = false
    private var didBootstrap = false

    private init() {}

    public func image(for slot: RemoteThemeSlot) -> UIImage? { images[slot] }
    public func video(for slot: RemoteThemeSlot) -> URL? { videos[slot] }

    /// Chamar uma vez, no início do app: lê o cache e depois busca novidades.
    public func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        queue.async { [weak self] in
            self?.loadCached()
            self?.refresh()
        }
    }

    /// Chamar quando o app volta ao primeiro plano: um JSON pequeno, barato.
    public func refreshIfNeeded() {
        guard didBootstrap else { bootstrap(); return }
        queue.async { [weak self] in self?.refresh() }
    }

    // MARK: Cache em disco

    private static var cacheDirectory: URL? {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let directory = support
            .appendingPathComponent(RemoteThemeConfig.cacheFolder, isDirectory: true)
            .appendingPathComponent(RemoteThemeConfig.appSlug, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private struct CachedManifest: Codable {
        var version: Int
        var digests: [String: String]
        var videoDigests: [String: String]?
        var kinds: [String: String]?
    }

    private func imageFile(_ slot: RemoteThemeSlot) -> URL? {
        Self.cacheDirectory?.appendingPathComponent(slot.rawValue).appendingPathExtension("img")
    }

    private func videoFile(_ slot: RemoteThemeSlot) -> URL? {
        Self.cacheDirectory?.appendingPathComponent(slot.rawValue).appendingPathExtension("mp4")
    }

    private func manifestFile() -> URL? {
        Self.cacheDirectory?.appendingPathComponent("manifest.json")
    }

    private func loadCached() {
        guard Self.cacheDirectory != nil else { return }
        let cached = readCachedManifest()
        var loadedImages: [RemoteThemeSlot: UIImage] = [:]
        var loadedVideos: [RemoteThemeSlot: URL] = [:]
        for slot in RemoteThemeSlot.allCases {
            if let url = imageFile(slot),
               let data = try? Data(contentsOf: url),
               let image = UIImage(data: data) {
                loadedImages[slot] = image
            }
            let kind = RemoteThemeKind(rawValue: cached?.kinds?[slot.rawValue] ?? "image") ?? .image
            if kind == .video, let url = videoFile(slot), FileManager.default.fileExists(atPath: url.path) {
                loadedVideos[slot] = url
            }
        }
        guard !loadedImages.isEmpty || !loadedVideos.isEmpty else { return }
        DispatchQueue.main.async {
            self.images.merge(loadedImages) { _, new in new }
            self.videos.merge(loadedVideos) { _, new in new }
            self.revision &+= 1
        }
    }

    private func readCachedManifest() -> CachedManifest? {
        guard let url = manifestFile(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedManifest.self, from: data)
    }

    private func writeCachedManifest(_ manifest: CachedManifest) {
        guard let url = manifestFile(), let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Manifesto e download

    private struct Manifest: Decodable {
        struct Poster: Decodable {
            let url: URL
            let sha256: String?
        }
        struct Asset: Decodable {
            let url: URL
            let sha256: String?
            let kind: String?
            let poster: Poster?
        }
        let version: Int
        let images: [String: Asset]
    }

    private func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        guard let url = RemoteThemeConfig.manifestURL, url.scheme == "https",
              let payload = get(url, timeout: 8),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: payload) else { return }
        var cached = readCachedManifest() ?? CachedManifest(version: 0, digests: [:], videoDigests: [:], kinds: [:])
        var videoDigests = cached.videoDigests ?? [:]
        var kinds = cached.kinds ?? [:]
        var changed = false

        for slot in RemoteThemeSlot.allCases {
            guard let asset = manifest.images[slot.rawValue] else {
                for file in [imageFile(slot), videoFile(slot)].compactMap({ $0 }) {
                    try? FileManager.default.removeItem(at: file)
                }
                cached.digests[slot.rawValue] = nil
                videoDigests[slot.rawValue] = nil
                kinds[slot.rawValue] = nil
                DispatchQueue.main.async {
                    self.images[slot] = nil
                    self.videos[slot] = nil
                    self.revision &+= 1
                }
                continue
            }
            let kind = RemoteThemeKind(rawValue: (asset.kind ?? "image").lowercased()) ?? .image
            kinds[slot.rawValue] = kind.rawValue

            // 1) imagem parada (fundo estático) ou poster do vídeo
            let stillURL = kind == .video ? (asset.poster?.url ?? asset.url) : asset.url
            let stillDigest = ((kind == .video ? asset.poster?.sha256 : asset.sha256) ?? "").lowercased()
            guard stillDigest.count == 64 else { continue }
            let stillCached = cached.digests[slot.rawValue] == stillDigest
                && (imageFile(slot).map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
            if !stillCached || stillDigest.isEmpty, let data = get(stillURL, timeout: 20) {
                if stillDigest.isEmpty || sha256Hex(data) == stillDigest,
                   let image = UIImage(data: data),
                   let destination = imageFile(slot),
                   (try? data.write(to: destination, options: .atomic)) != nil {
                    cached.digests[slot.rawValue] = stillDigest
                    changed = true
                    DispatchQueue.main.async {
                        self.images[slot] = image
                        self.revision &+= 1
                    }
                }
            }

            // 2) vídeo em loop, quando o fundo é animado
            if kind == .video {
                let digest = (asset.sha256 ?? "").lowercased()
                guard digest.count == 64 else { continue }
                let videoCached = videoDigests[slot.rawValue] == digest
                    && (videoFile(slot).map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
                if !videoCached || digest.isEmpty, let data = get(asset.url, timeout: 45) {
                    if digest.isEmpty || sha256Hex(data) == digest,
                       let destination = videoFile(slot),
                       (try? data.write(to: destination, options: .atomic)) != nil {
                        videoDigests[slot.rawValue] = digest
                        changed = true
                        DispatchQueue.main.async {
                            self.videos[slot] = destination
                            self.revision &+= 1
                        }
                    }
                }
            } else {
                if let old = videoFile(slot) { try? FileManager.default.removeItem(at: old) }
                videoDigests[slot.rawValue] = nil
                DispatchQueue.main.async { self.videos[slot] = nil }
            }
        }

        cached.version = manifest.version
        cached.videoDigests = videoDigests
        cached.kinds = kinds
        writeCachedManifest(cached)
    }

    private func get(_ url: URL, timeout: TimeInterval) -> Data? {
        guard url.scheme == "https", url.host == RemoteThemeConfig.manifestURL?.host else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let semaphore = DispatchSemaphore(value: 0)
        var payload: Data?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                payload = nil
            } else {
                payload = data
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 5)
        return payload
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Player do fundo animado

/// Toca o vídeo em loop, mudo, preenchendo a tela.
///
/// O layer começa invisível e só aparece quando o primeiro quadro está pronto;
/// até lá o poster (imagem parada) continua na tela.
final class RemoteThemeVideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    private var player: AVPlayer?
    private var loadedURL: URL?
    private var statusObservation: NSKeyValueObservation?
    private var loopObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        alpha = 0
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = UIColor.clear.cgColor
        playerLayer.isOpaque = false
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.player?.pause() }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.player?.play() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        statusObservation?.invalidate()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    func load(_ url: URL) {
        if loadedURL == url {
            player?.play()
            return
        }
        loadedURL = url
        statusObservation?.invalidate()
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
            self.loopObserver = nil
        }
        alpha = 0
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        playerLayer.player = player
        self.player = player
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.player?.seek(to: .zero)
            self?.player?.play()
        }
        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.player?.play()
                UIView.animate(withDuration: 0.35) { self.alpha = 1 }
            }
        }
    }
}

/// Ponte SwiftUI do player.
public struct RemoteThemeVideoBackground: UIViewRepresentable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func makeUIView(context: Context) -> UIView {
        RemoteThemeVideoView()
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? RemoteThemeVideoView)?.load(url)
    }
}

// MARK: - Fundo de tela

/// Fundo que usa a imagem/vídeo do bot quando existe.
///
/// O `fallback` (seu fundo de sempre) continua desenhado por baixo. Se o
/// aparelho estiver sem internet, com o manifesto vazio ou antes do download
/// terminar, o que aparece é exatamente o fundo de sempre.
public struct RemoteThemeBackground<Fallback: View>: View {
    public let slot: RemoteThemeSlot
    public let fallback: Fallback
    @ObservedObject private var store = RemoteThemeStore.shared

    public init(slot: RemoteThemeSlot, @ViewBuilder fallback: () -> Fallback) {
        self.slot = slot
        self.fallback = fallback()
    }

    private var hasCustom: Bool {
        store.image(for: slot) != nil || store.video(for: slot) != nil
    }

    public var body: some View {
        ZStack {
            fallback
            if let image = store.image(for: slot) {
                GeometryReader { proxy in
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
            if let video = store.video(for: slot) {
                RemoteThemeVideoBackground(url: video)
                    .id(store.revision)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .overlay {
            if hasCustom {
                Color.black.opacity(slot == .dashboard ? 0.12 : RemoteThemeConfig.overlayOpacity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: store.revision)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .onAppear { store.bootstrap() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            store.refreshIfNeeded()
        }
    }
}

public extension RemoteThemeBackground where Fallback == Color {
    /// Atalho quando não existe fundo próprio: usa preto por baixo.
    init(slot: RemoteThemeSlot) {
        self.init(slot: slot) { Color.black }
    }
}
