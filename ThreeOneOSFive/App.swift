import SwiftUI
import UIKit
import CryptoKit

@main
struct ThreeOneOSFiveApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var patchDraftCoordinator = PatchDraftCoordinator()
    @StateObject private var fileOperationCoordinator = FileOperationCoordinator()
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.english.rawValue
    // Validated license opens the catalog directly.
    @State private var showOnboarding = false
    @State private var showAttribution = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        setupLogCapture()
        // AntiCrack: verifica integridade logo no boot — resultado final é fixado em
        // LicenseAccessGateView.securityBlocked; aqui apenas loga para diagnóstico.
        let securityOk = AntiCrack.verifyAtLaunch()
        log("app: anticrack boot check — \(securityOk ? "ok" : "BLOCKED")")
        try? PatchProjectLibrary.replaceBundledLibraryIfNeeded()
        // Catálogo vem embutido na IPA (selado): entra pronto, sem esperar rede.
        DispatchQueue.global(qos: .userInitiated).async {
            OnlinePatchSync.installBundledCatalogIfNeeded()
        }
        log("app: 3105 launching — iOS \(AppInfo.osVersion) (\(AppInfo.osBuild)) \(AppInfo.machineName)")
    }

    private var language: AppLanguage {
        AppLanguage(rawValue: languageCode) ?? .english
    }

    var body: some Scene {
        WindowGroup {
            LicenseAccessGateView {
                ContentView()
            }
                .displayIdentityAttribution(isPresented: $showAttribution, enabled: !showOnboarding)
                .sheet(isPresented: $showAttribution) {
                    DisplayAttributionSheet()
                }
                .onAppear {
                    if !showOnboarding {
                        appState.detectSupport()
                    }
                }
                .onChange(of: scenePhase) { phase in
                    guard phase == .active, !showOnboarding else { return }
                    appState.detectSupport()
                }
                .onOpenURL { url in
                    patchDraftCoordinator.presentImport(url)
                }
            .environmentObject(appState)
            .environmentObject(patchDraftCoordinator)
            .environmentObject(fileOperationCoordinator)
            .environment(\.appLanguage, language)
            .environment(\.locale, language.locale)

        }
    }
}

class AppState: ObservableObject {
    @Published var exploitStatus: ExploitStatus = .notStarted
    @Published var unsupportedMessage: String?
    @Published var kernelExploitRunning = false

    private var autoRunAttempted = false

    var kernelExploitApplicable: Bool {
        KernelExploit.isApplicable(
            major: AppInfo.versionTuple.major,
            minor: AppInfo.versionTuple.minor,
            patch: AppInfo.versionTuple.patch,
            build: AppInfo.osBuild
        )
    }

    var isSupported: Bool { unsupportedMessage == nil }

    func detectSupport() {
        let v = AppInfo.versionTuple
        let supported = ExploitSupportPolicy.isSupported(
            major: v.major,
            minor: v.minor,
            patch: v.patch,
            build: AppInfo.osBuild
        )
#if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--simulate-access") {
            exploitStatus = .success(method: "Simulator preview")
        }
#endif

        unsupportedMessage = supported ? nil : "iOS \(AppInfo.osVersion) (\(AppInfo.osBuild))"
        if let unsupportedMessage {
            exploitStatus = .unsupported(unsupportedMessage)
            return
        }

        let applicable = KernelExploit.isApplicable(
            major: v.major,
            minor: v.minor,
            patch: v.patch,
            build: AppInfo.osBuild
        )
        guard applicable else { return }

        refreshKernelExploitStatus()
        maybeAutoRunKernelExploit()
    }

    private func maybeAutoRunKernelExploit() {
        guard !kernelExploitRunning,
              !exploitStatus.isSuccess,
              !exploitStatus.isFailed,
              !autoRunAttempted else { return }
        autoRunAttempted = true
        log("app: preparing \(KernelExploit.methodName) automatically")
        runKernelExploitIfNeeded()
    }

    private func refreshKernelExploitStatus() {
        guard !kernelExploitRunning else { return }

        // iOS < 26: kernel R/W success persists (no sandbox probe)
        // iOS >= 26: check the active backend. A prepared worse_query backend
        // still verifies the selected game's Documents on each transaction.
        if KernelExploit.requiresSandboxEscape {
            if KernelExploit.hasSandboxAccess() {
                if !exploitStatus.isSuccess {
                    exploitStatus = .success(method: KernelExploit.methodName)
                    log("app: \(KernelExploit.methodName) is already ready")
                }
            } else if exploitStatus.isSuccess {
                exploitStatus = .notStarted
                log("app: sandbox access is no longer active")
            }
        }
    }

    func runKernelExploitIfNeeded() {
        refreshKernelExploitStatus()
        guard !kernelExploitRunning,
              !exploitStatus.isSuccess,
              !exploitStatus.isFailed else { return }
        kernelExploitRunning = true
        exploitStatus = .notStarted
        log("app: preparing \(KernelExploit.methodName) in background...")
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = KernelExploit.run()
            DispatchQueue.main.async {
                self.kernelExploitRunning = false
                if ok {
                    self.exploitStatus = .success(method: KernelExploit.methodName)
                    if WorseQueryAccess.isRequired {
                        log("app: worse_query ready; game access will be verified before paste/restore")
                    } else if KernelExploit.requiresSandboxEscape {
                        log("app: \(KernelExploit.methodName) prepared — sandbox access verified")
                    } else {
                        log("app: \(KernelExploit.methodName) prepared — kernel access active")
                    }
                } else {
                    self.exploitStatus = .failed(method: KernelExploit.methodName, code: -1)
                    log("app: \(KernelExploit.methodName) preparation failed — relaunch the app before retrying")
                }
            }
        }
    }
}
extension Notification.Name {
    static let onlinePatchesDidSync = Notification.Name("onlinePatchesDidSync")
}

/// Downloads the catalog published in the private maintenance panel.
/// A complete, verified download is required before replacing local patchers.
enum OnlinePatchSync {
    private static let worker = CatalogWorker()
    private static let metadataKey = "dgzada.bot.catalog"
    struct Entry: Codable, Sendable {
        let name: String
        let url: String
        let sha256: String
        let category: String?
        let game: String?
        let displayName: String?
        let image: String?
        let imageSha256: String?
        let rank: Int?
        let enc: String?
        let plainSha256: String?
    }
    private struct Manifest: Decodable { let patchers: [Entry] }
    private enum SyncError: LocalizedError {
        case invalidCatalog, server(Int)
        var errorDescription: String? {
            switch self {
            case .invalidCatalog: return "Catálogo ou arquivo inválido."
            case .server(let code): return "Servidor respondeu HTTP \(code)."
            }
        }
    }
    private static var entries: [Entry] {
        guard let data = UserDefaults.standard.data(forKey: metadataKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
    static func localName(_ entry: Entry) -> String {
        entry.enc?.uppercased() == "A256GCM" ? entry.name + ".3105" : entry.name
    }
    static func category(for filename: String) -> String? {
        guard let entry = entries.first(where: { localName($0) == filename }) else { return nil }
        switch entry.category?.uppercased() ?? "OUTROS" {
        case "SKIN", "SKINS", "TEXTURA", "TEXTURAS": return "TEXTURAS"
        case "HOLOGRAMA", "HOLOGRAMAS": return "HOLOGRAMAS"
        case "AP", "BYPASS AP": return "AP"
        case "HS", "AIMBOT": return entry.game?.uppercased().contains("MAX") == true ? "FF MAX" : "FF NORMAL"
        case "FF NORMAL": return "FF NORMAL"
        case "FF MAX": return "FF MAX"
        default: return "OUTROS"
        }
    }
    static func title(for filename: String) -> String? { entries.first { localName($0) == filename }?.displayName }
    static func rank(for filename: String) -> Int { entries.first { localName($0) == filename }?.rank ?? Int.max }
    private static func imageFilename(_ entry: Entry) -> String {
        digest(Data(entry.name.utf8)) + "-" + (entry.imageSha256 ?? "preview") + ".image"
    }
    static func previewURL(for filename: String) -> URL? {
        guard let entry = entries.first(where: { localName($0) == filename }), entry.image != nil,
              let root = try? previewRoot() else { return nil }
        let url = root.appendingPathComponent(imageFilename(entry))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    private static func previewRoot() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("BotPreviews", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    static func synchronizeIfConfigured(force: Bool = false) async { await worker.synchronize(force: force) }
    private actor CatalogWorker {
        private var inFlight: Task<Void, Never>?
        private var lastFinished: ContinuousClock.Instant?
        func synchronize(force: Bool) async {
            if let inFlight { await inFlight.value; return }
            if !force, let lastFinished, lastFinished.duration(to: .now) < .seconds(5) { return }
            let task = Task { await OnlinePatchSync.fetchCatalog() }
            inFlight = task
            await task.value
            inFlight = nil
            lastFinished = .now
        }
    }
    private static func resolve(_ value: String, base: URL) throws -> URL {
        let result: URL?
        if let absolute = URL(string: value), absolute.scheme != nil { result = absolute }
        else {
            // /files and /images are relative to the API, including its /api prefix.
            let prefix = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let suffix = value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            result = URL(string: prefix + "/" + suffix)
        }
        guard let url = result, url.scheme == "https", url.host == base.host,
              url.port == base.port, url.user == nil, url.password == nil else { throw SyncError.invalidCatalog }
        return url
    }
    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        if let token = Bundle.main.object(forInfoDictionaryKey: "CatalogReadToken") as? String, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Catalog-Token")
        }
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await PinnedSession.shared.session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw SyncError.invalidCatalog }
        guard (200..<300).contains(response.statusCode) else { throw SyncError.server(response.statusCode) }
        return data
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func validHash(_ value: String) -> Bool { value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func validName(_ name: String, sealed: Bool = false) -> Bool {
        let shape = sealed
            ? (name.count == 32 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
            : name.lowercased().hasSuffix(".3105")
        return shape && !name.contains("/") && !name.contains("\\") && !name.contains("..") && name.utf8.count <= 255
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    private struct PackageDownload: Sendable {
        let name: String
        let data: Data
        let changed: Bool
    }

    /// Instala o catálogo que viaja dentro da IPA. Os pacotes vêm selados
    /// (AES-GCM) e são regravados com a chave local do aparelho, então nada
    /// fica legível no bundle nem no container.
    static func installBundledCatalogIfNeeded() {
        let revision = 1
        let revisionKey = "tpd.bundled.catalog.revision"
        guard UserDefaults.standard.integer(forKey: revisionKey) < revision else { return }
        guard let seedRoot = Bundle.main.resourceURL?.appendingPathComponent("SeedPatches", isDirectory: true),
              let manifestData = try? Data(contentsOf: seedRoot.appendingPathComponent("manifest.json")),
              let patchers = try? JSONDecoder().decode([Entry].self, from: manifestData),
              !patchers.isEmpty,
              let root = try? PatchProjectLibrary.packageRootURL() else { return }

        var packages: [(String, Data)] = []
        for entry in patchers {
            let name = localName(entry)
            let expected = entry.plainSha256 ?? entry.sha256
            if let existing = try? PatchProjectLibrary.readPackage(at: root.appendingPathComponent(name)),
               digest(existing) == expected { continue }
            guard let blob = try? Data(contentsOf: seedRoot.appendingPathComponent(entry.name + ".blob")),
                  digest(blob) == entry.sha256,
                  let plain = try? SealedTransport.open(blob, enc: entry.enc),
                  digest(plain) == expected,
                  (try? PatchPackageCodec.inspect(plain)) != nil else { continue }
            packages.append((name, plain))
        }
        if !packages.isEmpty { try? commit(packages, root: root) }
        if let metadata = try? JSONEncoder().encode(patchers) {
            UserDefaults.standard.set(metadata, forKey: metadataKey)
        }
        UserDefaults.standard.set(patchers.count, forKey: "dgzada.catalog.count")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "realexternal.catalog.updated")
        UserDefaults.standard.set(revision, forKey: revisionKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .onlinePatchesDidSync, object: nil)
        }
    }

    private static func fetchCatalog() async {
        guard let rawBase = Bundle.main.object(forInfoDictionaryKey: "PatchAPIBaseURL") as? String,
              let base = URL(string: rawBase), base.scheme == "https" else { return }
        UserDefaults.standard.set("Atualizando catálogo…", forKey: "online.patch.status")
        do {
            let manifestURL = try resolve("v1/manifest?catalog=bot", base: base)
            let raw = try await download(manifestURL)
            let manifest = try JSONDecoder().decode(Manifest.self, from: raw)
            guard Set(manifest.patchers.map(\.name)).count == manifest.patchers.count,
                  manifest.patchers.allSatisfy({ validName($0.name, sealed: $0.enc?.uppercased() == "A256GCM") && validHash($0.sha256) && ($0.imageSha256 == nil || validHash($0.imageSha256!)) }) else { throw SyncError.invalidCatalog }
            let packageRoot = try PatchProjectLibrary.packageRootURL()
            let previews = try previewRoot()
            let results = try await boundedDownloads(manifest.patchers) { entry in
                let local = packageRoot.appendingPathComponent(localName(entry))
                let data: Data
                let changed: Bool
                let expected = entry.plainSha256 ?? entry.sha256
                if let existing = try? PatchProjectLibrary.readPackage(at: local), digest(existing) == expected {
                    data = existing
                    changed = false
                } else {
                    let blob = try await download(resolve(entry.url, base: base))
                    guard digest(blob) == entry.sha256 else { throw SyncError.invalidCatalog }
                    data = try SealedTransport.open(blob, enc: entry.enc)
                    guard digest(data) == expected else { throw SyncError.invalidCatalog }
                    changed = true
                }
                _ = try PatchPackageCodec.inspect(data)
                return PackageDownload(name: localName(entry), data: data, changed: changed)
            }
            let packages = results.map { ($0.name, $0.data) }
            let changed = results.contains { $0.changed }
            let metadata = try JSONEncoder().encode(manifest.patchers)
            let oldFiles = try FileManager.default.contentsOfDirectory(at: packageRoot, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "3105" }.map(\.lastPathComponent)
            if changed || Set(oldFiles) != Set(manifest.patchers.map(localName)) { try commit(packages, root: packageRoot) }
            UserDefaults.standard.set(metadata, forKey: metadataKey)
            UserDefaults.standard.set(manifest.patchers.count, forKey: "dgzada.catalog.count")
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "realexternal.catalog.updated")
            UserDefaults.standard.set("Catálogo atualizado", forKey: "online.patch.status")
            // Publish patches immediately; photos must not delay the list.
            await MainActor.run { NotificationCenter.default.post(name: .onlinePatchesDidSync, object: nil) }
            _ = try await boundedDownloads(manifest.patchers.filter { $0.image != nil }) { entry in
                do {
                    let cached = previews.appendingPathComponent(imageFilename(entry))
                    if let hash = entry.imageSha256, let data = try? Data(contentsOf: cached), digest(data) == hash { return true }
                    guard let imageURL = entry.image else { return true }
                    let image = try await download(resolve(imageURL, base: base))
                    guard image.count <= 8 * 1024 * 1024, UIImage(data: image) != nil,
                          entry.imageSha256 == nil || digest(image) == entry.imageSha256 else { return false }
                    try image.write(to: cached, options: .atomic)
                    return true
                } catch { return false }
            }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "realexternal.catalog.updated")
            await MainActor.run { NotificationCenter.default.post(name: .onlinePatchesDidSync, object: nil) }
        } catch {
            UserDefaults.standard.set("Falha ao atualizar: \(error.localizedDescription)", forKey: "online.patch.status")
        }
    }

    private static func commit(_ packages: [(String, Data)], root: URL) throws {
        let fm = FileManager.default
        let staging = root.appendingPathComponent(".bot-staging-\(UUID().uuidString)", isDirectory: true)
        let backup = root.appendingPathComponent(".bot-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        for (name, data) in packages { try LocalPatchProtection.seal(data).write(to: staging.appendingPathComponent(name), options: [.atomic, .completeFileProtection]) }
        let old = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]).filter { $0.pathExtension.lowercased() == "3105" }
        var moved: [URL] = []
        var installed: [URL] = []
        do {
            for url in old { try fm.moveItem(at: url, to: backup.appendingPathComponent(url.lastPathComponent)); moved.append(url) }
            for (name, _) in packages {
                let destination = root.appendingPathComponent(name)
                try fm.moveItem(at: staging.appendingPathComponent(name), to: destination)
                installed.append(destination)
            }
        } catch {
            for url in installed { try? fm.removeItem(at: url) }
            for url in moved { try? fm.moveItem(at: backup.appendingPathComponent(url.lastPathComponent), to: url) }
            // Keep the backup on disk if restoring a file failed.
            throw error
        }
        try? fm.removeItem(at: backup)
    }
}

// BEGIN BOUNDED DOWNLOADS
func boundedDownloads<Input: Sendable, Output: Sendable>(
    _ values: [Input],
    operation: @escaping @Sendable (Input) async throws -> Output
) async throws -> [Output] {
    try await withThrowingTaskGroup(of: Output.self) { group in
        var iterator = values.makeIterator()
        for _ in 0..<6 {
            guard let value = iterator.next() else { break }
            group.addTask { try await operation(value) }
        }
        var results: [Output] = []
        while let result = try await group.next() {
            results.append(result)
            if let value = iterator.next() { group.addTask { try await operation(value) } }
        }
        return results
    }
}
// END BOUNDED DOWNLOADS
