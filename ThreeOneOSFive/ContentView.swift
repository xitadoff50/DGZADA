import SwiftUI
import UIKit

struct LicenseAccessGateView<Content: View>: View {
    @StateObject private var license = LicenseSession()
    @Environment(\.scenePhase) private var scenePhase
    private let content: () -> Content

    // AntiCrack: verificado uma única vez no boot — resultado imutável durante a sessão.
    private let securityBlocked: Bool = !AntiCrack.verifyAtLaunch()

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        // Se a verificação de integridade falhou, mostra tela de bloqueio e para.
        if securityBlocked {
            SecurityBlockedView()
        } else {
            Group {
                if license.isAuthorized {
                    content()
                        .environmentObject(license)
                        .task {
                            await OnlinePatchSync.synchronizeIfConfigured()
                            await ChatService.shared.registrarNoServidor()
                        }
                        .transition(.opacity)
                } else if license.isChecking {
                    TPDLoadingView()
                        .transition(.opacity)
                } else {
                    LicenseLoginView(license: license)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.24), value: license.isAuthorized)
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await license.restoreAccess()
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                    catch { return }
                    license.expireIfNeeded()
                    await license.refreshIfNeeded()
                }
            }
        }
    }
}

struct ContentView: View {
    @State private var showChat = false
    @ObservedObject private var status = TPDAppStatus.shared

    var body: some View {
        ZStack {
            MainPatchHubView()
                .overlay(alignment: .bottomTrailing) {
                    VStack(spacing: 12) {
                        TPDUpdateButton()
                        Button { showChat = true } label: {
                            Image(systemName: "bubble.left.and.bubble.right.fill")
                                .font(.system(size: 23, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .background(Color.red, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.25)))
                                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        }
                        .accessibilityLabel("Abrir chat geral")
                    }
                    .padding(16)
                }
                .sheet(isPresented: $showChat) { ChatView() }
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        TPDOnlinePill()
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                    .background(AppTheme.pageBackground)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    HStack(spacing: 10) {
                        BrandDestinationLink(title: "Tutorial", icon: "play.rectangle.fill", destination: BrandLinks.tutorial)
                    }
                    .padding(16).background(AppTheme.pageBackground)
                }
                .tint(AppTheme.accent)
                .preferredColorScheme(.dark)

            if status.locked {
                TPDLockScreen(titulo: status.lockTitle, mensagem: status.lockMessage, online: status.online)
                    .transition(.opacity)
                    .zIndex(5)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: status.locked)
        .task { status.iniciar() }
    }
}

private struct MainPatchHubView: View {
    @State private var selectedCatalog: PatchCatalog = .hsVips

    var body: some View {
        PatchProjectsView(catalog: selectedCatalog) { catalog in
            selectedCatalog = catalog
        }
    }
}

private struct CompactTabLabel: View {
    let title: String
    let systemImage: String
    let assetName: String?

    @ViewBuilder
    var body: some View {
        if let assetName {
            Image(assetName)
        } else if let image = UIImage(
            systemName: systemImage,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        )?.withRenderingMode(.alwaysTemplate) {
            Image(uiImage: image)
        } else {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
        }
        Text(title)
    }
}

private extension AppSection {
    var tabAssetName: String? {
        switch self {
        case .patches: return "FFNormal"
        case .ffMax: return "FFMax"
        case .external: return nil
        default: return nil
        }
    }

    var titleKey: String {
        switch self {
        case .home: return "HS VIPS"
        case .files: return "tab.files"
        case .patches: return "tab.patches"
        case .ffMax: return "FREE FIRE MAX"
        case .external: return "EXTERNAL"
        case .cleaner: return "tab.cleaner"
        case .wallpapers: return "tab.wallpapers"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "shield.fill"
        case .files: return "folder.fill"
        case .patches: return "shippingbox.fill"
        case .ffMax: return "flame.fill"
        case .external: return "gamecontroller.fill"
        case .cleaner: return "sparkles"
        case .wallpapers: return "photo.on.rectangle.angled"
        }
    }
}

private struct DashboardView: View {
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @State private var showSettings = false
    @State private var showLogs = false
    @Binding var cleanerEnabled: Bool
    @Binding var wallpapersEnabled: Bool
    let wallpapersSupported: Bool

    var body: some View {
        NavigationStack {
            List {
                deviceSection
                featuresSection
            }
            .navigationBarTitleDisplayMode(.inline)
            .tint(AppTheme.accent)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showLogs = true } label: {
                        Image(systemName: "apple.terminal")
                    }
                    .accessibilityLabel(language.text("accessibility.open_logs"))
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel(language.text("accessibility.open_settings"))
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showLogs) { LogView() }
        }
    }

    private var featuresSection: some View {
        Section {
            Toggle(isOn: $cleanerEnabled) {
                Label(language.text("tab.cleaner"), systemImage: "sparkles")
            }
            if wallpapersSupported {
                Toggle(isOn: $wallpapersEnabled) {
                    Label(language.text("tab.wallpapers"), systemImage: "photo.on.rectangle.angled")
                }
            }
        } header: {
            Text(language.text("dashboard.features"))
        } footer: {
            Text(language.text("dashboard.features_footer"))
        }
    }

    private var deviceSection: some View {
        Section {
            LabeledContent(language.text("dashboard.hardware_model")) {
                Text(AppInfo.displayMachineName)
                    .font(.body.monospaced())
            }
            LabeledContent(language.text("settings.ios_version")) {
                Text("\(AppInfo.osVersion) (\(AppInfo.osBuild))")
                    .font(.body.monospaced())
            }
            HStack {
                Text(language.text("settings.compatibility"))
                Spacer()
                Text(language.text(appState.isSupported ? "settings.supported" : "settings.unsupported"))
                .foregroundStyle(appState.isSupported ? Color.green : Color.red)
            }

            if appState.kernelExploitApplicable && AppInfo.versionTuple.major < 26 {
                HStack {
                    Text(language.text("dashboard.kernel_status"))
                    Spacer()
                    if appState.kernelExploitRunning {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(language.text("dashboard.kernel_running"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(language.text(appState.exploitStatus.isSuccess ? "dashboard.kernel_active" : "dashboard.kernel_inactive"))
                        .foregroundStyle(appState.exploitStatus.isSuccess ? Color.green : Color.secondary)
                    }
                }
            }
        } header: {
            Text(language.text("common.device"))
        } footer: {
            Text(language.text("settings.supported_range_summary"))
        }
    }
}
