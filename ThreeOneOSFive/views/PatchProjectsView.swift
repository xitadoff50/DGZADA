import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum PatchPackagePickerPolicy {
    static let packageType = UTType(filenameExtension: "3105") ?? .data
    static let allowedContentTypes: [UTType] = [packageType, .data]
    static let copiesSelectedDocument = true
}

enum PatchCatalog: Equatable {
    case hsVips
    case ffMax
    case external

    var title: String {
        switch self {
        case .hsVips: return "NORMAL"
        case .ffMax: return "MAX"
        case .external: return "EXTERNAL"
        }
    }
    var badge: String? { self == .ffMax ? "MAX" : nil }
    var assetName: String { self == .ffMax ? "FFMax" : "FFNormal" }
    var headerIcon: String { self == .ffMax ? "flame.fill" : "gamecontroller.fill" }

    func includes(_ item: PatchLibraryItem) -> Bool {
        let name = item.packageURL.deletingPathExtension().lastPathComponent.uppercased()
        if self == .external {
            return OnlinePatchSync.category(for: item.packageURL.lastPathComponent)?.hasPrefix("EXTERNAL:") == true || name.contains("EXTERNAL")
        }
        let isMax = name.contains("FFMAX") || name.contains("FF MAX") || name.hasPrefix("MAX-") || name.hasPrefix("MAX ")
        return self == .ffMax ? isMax : !isMax
    }
}

private struct ControlDeckStatusCard: View {
    let status: String

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 9) {
                Image(systemName: "slider.horizontal.3")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text("CONTROL DECK")
                        .font(.headline.weight(.heavy))
                        .foregroundStyle(.white)
                    Text("PAINEL DE PATCHERS")
                        .font(.caption2.weight(.bold))
                        .tracking(1)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Circle()
                    .fill(AppTheme.accent)
                    .frame(width: 9, height: 9)
                    .shadow(color: AppTheme.accent, radius: 6)
                Text("READY")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(AppTheme.accent)
            }

            Divider().overlay(Color.white.opacity(0.10))

            HStack {
                Label("SISTEMA", systemImage: "iphone.gen3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(status)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            }
        }
        .padding(16)
        .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(AppTheme.accent.opacity(0.45), lineWidth: 1)
        )
    }
}

private struct ControlDeckCatalogChip: View {
    let title: String
    let icon: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
            Text(title)
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(isSelected ? .black : .white.opacity(0.78))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isSelected ? AppTheme.accent : Color.white.opacity(0.10),
            in: Capsule()
        )
    }
}

private struct GameSelectionCard: View {
    let title: String
    let subtitle: String
    let assetName: String
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(assetName)
                .resizable()
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            Text(title)
                .font(.headline.weight(.heavy))
                .foregroundStyle(.black)
                .lineLimit(2)
            Text(subtitle)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .black : .secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 162, alignment: .topLeading)
        .padding(18)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 22))
        .overlay(
            RoundedRectangle(cornerRadius: 22)
                .stroke(isSelected ? Color.black : Color.black.opacity(0.14), lineWidth: isSelected ? 2 : 1)
        )
    }
}

struct PatchProjectsView: View {
    let catalog: PatchCatalog
    let onSelectCatalog: (PatchCatalog) -> Void
    @AppStorage("online.patch.status") private var onlineStatus = "Aguardando conexão…"
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var draftCoordinator: PatchDraftCoordinator
    @StateObject private var store = PatchProjectStore()
    @State private var showCreate = false
    @State private var showImporter = false
    @State private var workingProjectIDs = Set<UUID>()
    @State private var actionAlert: PatchStoreAlert?
    @State private var selectedCategory = "FF NORMAL"
    @State private var searchText = ""
    @State private var showSettings = false
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var license: LicenseSession
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("realexternal.catalog.updated") private var catalogUpdated = 0.0
    @State private var selectedExternalSection = "MIRA"
    @State private var externalMode = "NORMAL"
    @State private var collapsedTips = Set<String>()

    private var catalogItems: [PatchLibraryItem] {
        store.items.filter {
            patchCategory(for: $0) == selectedCategory &&
            (searchText.isEmpty || (OnlinePatchSync.title(for: $0.packageURL.lastPathComponent) ?? $0.displayName).localizedCaseInsensitiveContains(searchText))
        }.sorted {
            let left = OnlinePatchSync.rank(for: $0.packageURL.lastPathComponent)
            let right = OnlinePatchSync.rank(for: $1.packageURL.lastPathComponent)
            return left == right ? $0.packageURL.lastPathComponent.localizedStandardCompare($1.packageURL.lastPathComponent) == .orderedAscending : left < right
        }
    }

    init(catalog: PatchCatalog, onSelectCatalog: @escaping (PatchCatalog) -> Void = { _ in }) {
        _selectedCategory = State(initialValue: catalog == .ffMax ? "FF MAX" : "FF NORMAL")
        self.catalog = catalog
        self.onSelectCatalog = onSelectCatalog
#if targetEnvironment(simulator)
        _showCreate = State(
            initialValue: ProcessInfo.processInfo.arguments.contains("--simulate-patch-editor")
        )
#endif
    }

    var body: some View {
        NavigationStack {
            ZStack {
                RemoteThemeBackground(slot: .dashboard) { AppTheme.pageBackground.ignoresSafeArea() }
                ScrollView {
                    VStack(spacing: 24) {
                        controlHeader
                        deviceStatus
                        onlineBrowser
                    }.padding(.horizontal, 16).padding(.vertical, 16).padding(.bottom, 88)
                }.refreshable { await OnlinePatchSync.synchronizeIfConfigured(force: true) }
            }
            .toolbar(.hidden, for: .navigationBar)
            .environment(\.colorScheme, .dark)
            .sheet(isPresented: $showSettings) { SettingsView() }
            .task {
                await OnlinePatchSync.synchronizeIfConfigured()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active { Task { await OnlinePatchSync.synchronizeIfConfigured() } }
            }
            .sheet(isPresented: $showImporter) {
                FileDocumentPicker(
                    allowedContentTypes: PatchPackagePickerPolicy.allowedContentTypes,
                    copiesSelectedDocument: PatchPackagePickerPolicy.copiesSelectedDocument,
                    allowsMultipleSelection: false,
                    onSelection: { result in
                        showImporter = false
                        if case .success(let urls) = result, let url = urls.first {
                            store.importPackage(at: url)
                        }
                    },
                    onCancel: {
                        showImporter = false
                    }
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showCreate) {
                PatchProjectEditorView(
                    existingProject: nil,
                    passwordIsProtected: false
                ) { project, password in
                    store.create(project: project, password: password)
                }
            }
            .sheet(item: $draftCoordinator.request) { request in
                PatchProjectEditorView(
                    existingProject: nil,
                    passwordIsProtected: false,
                    initialDraft: request.draft
                ) { project, password in
                    store.create(project: project, password: password)
                    draftCoordinator.clear()
                }
            }
            .sheet(item: $store.passwordRequest, onDismiss: store.cancelUnlock) { _ in
                PatchUnlockView(store: store)
            }
            .alert(item: $store.alert) { alert in
                Alert(
                    title: Text(language.text(alert.titleKey)),
                    message: Text(alert.message(language: language)),
                    dismissButton: .default(Text(language.text("common.ok")))
                )
            }
            .alert(item: $actionAlert) { alert in
                Alert(
                    title: Text(language.text(alert.titleKey)),
                    message: Text(alert.message(language: language)),
                    dismissButton: .default(Text(language.text("common.ok")))
                )
            }
            .onAppear(perform: consumeExternalImport)
            .onReceive(NotificationCenter.default.publisher(for: .onlinePatchesDidSync)) { _ in
                store.reload()
            }
            .onChange(of: draftCoordinator.importRequest?.id) { _ in
                consumeExternalImport()
            }
        }
    }

    private var controlHeader: some View {
        HStack(spacing: 12) {
            Image("TropaHeader")
                .resizable().scaledToFill()
                .frame(width: 46, height: 46)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                FlowTitle(title: "EXTERNAL DO D").font(.system(size: 20, weight: .black, design: .rounded))
                Text("SEU PAINEL • SUA IDENTIDADE").font(.system(size: 8, weight: .bold)).tracking(1.5).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.title3).foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(AppTheme.consoleBackground, in: RoundedRectangle(cornerRadius: 14))
            }.accessibilityLabel("Configurações")
        }.padding(14)
            .background(Color.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(AppTheme.accent.opacity(0.24)))
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.red).font(.title3.weight(.bold))
                .frame(width: 42, height: 42)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.25)))
            FlowTitle(title: title).font(.system(size: 14, weight: .black, design: .rounded))
            Spacer(minLength: 0)
            Circle().fill(Color.red).frame(width: 6, height: 6).shadow(color: .red, radius: 6)
        }
    }

    private var deviceStatus: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("STATUS DO IPHONE", icon: "iphone")
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: "iphone")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 52)
                    .background(AppTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 8) {
                    Text("DISPOSITIVO")
                        .font(.system(size: 10, weight: .bold)).tracking(1.8)
                        .foregroundStyle(.white.opacity(0.5))
                    Text(AppInfo.displayMachineName)
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                    Text("iOS " + AppInfo.osVersion)
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.65))
                }
                Spacer(minLength: 0)
            }
            Divider().overlay(Color.white.opacity(0.08))
            statusLine("Suporte", value: appState.isSupported ? "Suportado" : "Não suportado",
                       icon: appState.isSupported ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                       color: appState.isSupported ? .green : .orange)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                statusLine("Licença", value: license.remainingTimeText, icon: "key.fill", color: AppTheme.accent)
            }
        }
        .padding(22)
        .background(Color.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.10)))
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 24).fill(Color.black.opacity(0.12))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(AppTheme.accent.opacity(0.16)))
    }

    private func statusLine(_ label: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(color).font(.system(size: 19, weight: .bold))
                .frame(width: 38, height: 38).background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(color.opacity(0.22)))
            Text(label).font(.subheadline).foregroundStyle(.white.opacity(0.55))
            Spacer()
            Text(value).font(.system(size: 15, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
    }

    private var onlineBrowser: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionTitle("EXPLORAR CATÁLOGO", icon: "square.grid.2x2.fill")
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Buscar nesta categoria", text: $searchText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Limpar busca")
                }
            }.padding(14)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.09)))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(["FF NORMAL", "FF MAX", "AP", "TEXTURAS", "HOLOGRAMAS", "OUTROS"], id: \.self) { category in
                        Button { selectedCategory = category; searchText = "" } label: {
                            Label(category, systemImage: categoryIcon(category))
                                .font(.system(size: 12, weight: .bold))
                                .padding(.horizontal, 16).frame(minHeight: 46)
                                .foregroundStyle(selectedCategory == category ? .white : .white.opacity(0.6))
                                .background(selectedCategory == category ? AppTheme.accent : Color.white.opacity(0.04), in: Capsule())
                        }.buttonStyle(.plain)
                        .accessibilityAddTraits(selectedCategory == category ? .isSelected : [])
                    }
                }
            }
            HStack {
                Text(selectedCategory).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(catalogItems.count) itens").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            categoryTipCard
            if catalogItems.isEmpty {
                Text(searchText.isEmpty ? "Nenhum patch nesta categoria. Puxe para atualizar." : "Nenhum resultado para essa busca.").font(.subheadline).foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 12) { ForEach(catalogItems) { item in deckProjectCard(item) } }
            }
        }.padding(18).background(panelBackground)
    }

    private func categoryIcon(_ category: String) -> String {
        switch category {
        case "FF NORMAL", "FF MAX": return "flame.fill"
        case "AP": return "shield.lefthalf.filled"
        case "TEXTURAS": return "square.grid.2x2.fill"
        case "HOLOGRAMAS": return "wand.and.stars"
        default: return "shippingbox.fill"
        }
    }

    private struct CategoryTip {
        let title: String
        let text: String
        let icon: String
    }

    private func tip(for category: String) -> CategoryTip? {
        switch category {
        case "FF NORMAL":
            return CategoryTip(
                title: "COMO USAR - FF NORMAL",
                text: "Feche o Free Fire antes de ativar. Toque no círculo ao lado do patch, espere virar o check vermelho e só depois abra o jogo. Ative um patch por vez: se quiser trocar, desative o atual primeiro. Para voltar ao normal, toque de novo no check e abra o jogo. Use sempre em conta secundária.",
                icon: "flame.fill"
            )
        case "FF MAX":
            return CategoryTip(
                title: "COMO USAR - FF MAX",
                text: "Estes patches são só para o Free Fire MAX: não funcionam no Free Fire normal. Feche o jogo, ative o patch, espere o check vermelho e abra o MAX. Para trocar de patch, desative o atual antes de ativar outro. Para voltar ao original, toque no check e reabra o jogo.",
                icon: "flame.fill"
            )
        case "AP":
            return CategoryTip(
                title: "COMO USAR - AP",
                text: "AP é o pacote de bypass. Ative com o jogo fechado, espere o check vermelho e abra o jogo normalmente. Se a partida não carregar, desative o AP, abra o jogo uma vez e ative de novo. Não combine dois APs ao mesmo tempo.",
                icon: "shield.lefthalf.filled"
            )
        case "TEXTURAS":
            return CategoryTip(
                title: "COMO USAR - TEXTURAS",
                text: "Texturas mudam a aparência do personagem. Feche o jogo, ative a textura, espere o check vermelho e abra o jogo para conferir. O app guarda o arquivo original: para voltar ao normal é só desativar. Se a textura não aparecer, desative, abra o jogo uma vez e ative de novo.",
                icon: "square.grid.2x2.fill"
            )
        case "HOLOGRAMAS":
            return CategoryTip(
                title: "COMO USAR - HOLOGRAMAS",
                text: "O holograma é uma camada de cor por cima da roupa original. Ative com o jogo fechado, espere o check vermelho e abra o jogo. Para remover, toque no check e o app devolve a roupa original. Se ficar sem cor, desative e ative outra vez.",
                icon: "wand.and.stars"
            )
        case "OUTROS":
            return CategoryTip(
                title: "COMO USAR - OUTROS",
                text: "Pacotes variados: mira, ESP, ajustes gerais. Feche o jogo, ative um item, espere o check vermelho e abra o jogo. Para voltar ao normal, desative. Se o jogo travar ou fechar sozinho, desative o último item ativado e abra o jogo de novo.",
                icon: "shippingbox.fill"
            )
        default:
            return nil
        }
    }

    @ViewBuilder
    private var categoryTipCard: some View {
        if let categoryTip = tip(for: selectedCategory) {
            let expanded = !collapsedTips.contains(selectedCategory)
            Button {
                if expanded { collapsedTips.insert(selectedCategory) }
                else { collapsedTips.remove(selectedCategory) }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: categoryTip.icon)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.red)
                        Text(categoryTip.title)
                            .font(.system(size: 10, weight: .black))
                            .tracking(1.1)
                            .foregroundStyle(.red)
                        Spacer(minLength: 0)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    if expanded {
                        Text(categoryTip.text)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.78))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red.opacity(0.28)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(categoryTip.title)
        }
    }

    private func consumeExternalImport() {
        guard let request = draftCoordinator.importRequest else { return }
        draftCoordinator.clearImport()
        store.importPackage(from: request.source)
    }

    private var externalBrowser: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("JOGO")
                .font(.caption.weight(.heavy))
                .foregroundStyle(.white.opacity(0.66))

            HStack(spacing: 10) {
                externalModeButton("NORMAL")
                externalModeButton("MAX")
            }

            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 10) {
                    externalSectionButton("MIRA", icon: "scope")
                    externalSectionButton("ESP", icon: "eye.fill")
                    externalSectionButton("GERAL", icon: "slider.horizontal.3")
                    externalSectionButton("RAIO-X", icon: "cube.transparent")
                    externalSectionButton("OUTROS", icon: "ellipsis")
                }
                .frame(width: 84)

                VStack(alignment: .leading, spacing: 13) {
                    HStack {
                        Text(selectedExternalSection)
                            .font(.title3.weight(.heavy))
                            .foregroundStyle(.red)
                        Spacer()
                    }

                    if catalogItems.isEmpty && !store.isBusy {
                        EmptyView()
                    } else {
                        LazyVStack(spacing: 11) {
                            ForEach(catalogItems) { item in
                                deckProjectCard(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func externalModeButton(_ title: String) -> some View {
        Button { externalMode = title } label: {
            Text(title)
                .font(.headline.weight(.heavy))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(externalMode == title ? Color.red : Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.44), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func externalSectionButton(_ title: String, icon: String) -> some View {
        Button { selectedExternalSection = title } label: {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.headline.weight(.bold))
                Text(title)
                    .font(.system(size: 9, weight: .heavy))
            }
            .foregroundStyle(selectedExternalSection == title ? .white : .white.opacity(0.65))
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(selectedExternalSection == title ? Color.red : Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.38), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func itemRow(_ item: PatchLibraryItem) -> some View {
        if item.isLocked {
            Button { store.requestUnlock(for: item) } label: {
                PatchProjectRow(item: item, language: language)
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 12) {
                PatchProjectRow(item: item, language: language)
                if workingProjectIDs.contains(item.id) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(AppTheme.accent)
                } else {
                    Toggle("", isOn: Binding(
                        get: { DevicePatchService.latestReceipt(projectID: item.id) != nil },
                        set: { setPatch(item, active: $0) }
                    ))
                    .labelsHidden()
                    .tint(AppTheme.accent)
                    .accessibilityLabel(item.displayName)
                    .accessibilityValue(
                        DevicePatchService.latestReceipt(projectID: item.id) == nil
                            ? "Desativado"
                            : "Ativado"
                    )
                }
            }
            .contentShape(Rectangle())
        }
    }

    private func deckProjectCard(_ item: PatchLibraryItem) -> some View {
        let category = patchCategory(for: item)
        let hasPreview = category == "TEXTURAS" || category == "HOLOGRAMAS"
        let active = DevicePatchService.latestReceipt(projectID: item.id) != nil
        return HStack(spacing: 14) {
            if hasPreview {
                BotPatchPreview(url: OnlinePatchSync.previewURL(for: item.packageURL.lastPathComponent), revision: catalogUpdated)
            } else {
                Image("ExternalLogo")
                    .resizable().scaledToFit()
                    .frame(width: 46, height: 46)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.3)))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(OnlinePatchSync.title(for: item.packageURL.lastPathComponent) ?? item.displayName)
                    .font(.system(size: 13, weight: .heavy, design: .rounded)).foregroundStyle(.white).lineLimit(2)
                Text(category == "TEXTURAS" ? "SKIN / TEXTURAS" : category)
                    .font(.system(size: 9, weight: .black)).tracking(1.4).foregroundStyle(.red)
                if item.isLocked { Text("Toque para desbloquear").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)) }
            }
            Spacer(minLength: 0)
            if workingProjectIDs.contains(item.id) {
                ProgressView().tint(.red).frame(width: 32)
            } else {
                Button {
                    if item.isLocked { store.requestUnlock(for: item) }
                    else { setPatch(item, active: !active) }
                } label: {
                    Image(systemName: item.isLocked ? "lock.circle" : (active ? "checkmark.circle.fill" : "circle"))
                        .font(.system(size: 26, weight: .medium)).foregroundStyle(active ? .red : .white.opacity(0.2))
                        .frame(width: 38, height: 44)
                }.buttonStyle(.plain)
                    .accessibilityLabel("\(active ? "Desativar" : "Ativar") \(OnlinePatchSync.title(for: item.packageURL.lastPathComponent) ?? item.displayName)")
            }
        }.padding(14)
            .frame(maxWidth: .infinity, minHeight: hasPreview ? 112 : 80, alignment: .leading)
            .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 16))
            .overlay(PatchLightningBorder(isActive: active))
    }

    private func setPatch(_ item: PatchLibraryItem, active: Bool) {
        license.expireIfNeeded()
        guard license.isAuthorized else { return }
        guard !workingProjectIDs.contains(item.id) else { return }
        workingProjectIDs.insert(item.id)

        Task.detached(priority: .userInitiated) {
            do {
                if active {
                    guard let baseProject = item.project else {
                        throw PatchPackageError.invalidProject
                    }
                    // O pacote em disco ja tem o conteudo atual (as edicoes sao
                    // gravadas no proprio pacote). Recifrar tudo aqui so atrasava
                    // o botao, que ficava em "processando".
                    let project = baseProject
                    _ = try DevicePatchService.apply(project: project)
                } else {
                    guard let receipt = DevicePatchService.latestReceipt(projectID: item.id) else {
                        await MainActor.run { _ = workingProjectIDs.remove(item.id) }
                        return
                    }
                    try DevicePatchService.restore(receipt: receipt)
                }

                await MainActor.run {
                    store.reload()
                    workingProjectIDs.remove(item.id)
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.done",
                        messageKey: active ? "hs_activated_success" : "hs_disabled_original_restored"
                    )
                }
            } catch let error as PatchPackageError {
                await MainActor.run {
                    workingProjectIDs.remove(item.id)
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: error.localizationKey,
                        messageArgument: error.localizationArgument
                    )
                }
            } catch {
                await MainActor.run {
                    workingProjectIDs.remove(item.id)
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: active ? "patch.error.apply" : "patch.error.restore"
                    )
                }
            }
        }
    }

    private func patchCategory(for item: PatchLibraryItem) -> String {
        guard let category = OnlinePatchSync.category(for: item.packageURL.lastPathComponent) else { return "OUTROS" }
        switch category {
        case "SKIN", "SKINS", "TEXTURA": return "TEXTURAS"
        case "HOLOGRAMA": return "HOLOGRAMAS"
        case "BYPASS AP": return "AP"
        default: return category
        }
    }

    private func externalSection(for item: PatchLibraryItem) -> String {
        guard let category = OnlinePatchSync.category(for: item.packageURL.lastPathComponent) else {
            return "OUTROS"
        }
        let parts = category.uppercased().split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 && parts[0] == "EXTERNAL" else { return "OUTROS" }
        let details = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
        return details.count == 2 ? details[1] : details[0]
    }

    private func externalGame(for item: PatchLibraryItem) -> String {
        if let category = OnlinePatchSync.category(for: item.packageURL.lastPathComponent) {
            let parts = category.uppercased().split(separator: ":").map(String.init)
            if parts.count >= 3 && parts[0] == "EXTERNAL" && (parts[1] == "NORMAL" || parts[1] == "MAX") {
                return parts[1]
            }
        }
        let name = item.packageURL.deletingPathExtension().lastPathComponent.uppercased()
        return name.hasPrefix("MAX-") || name.hasPrefix("MAX ") || name.contains("FFMAX") || name.contains("FF MAX") ? "MAX" : "NORMAL"
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.system(size: AppTheme.emptyIconSize, weight: .light))
                .foregroundStyle(AppTheme.accent)
            Text(language.text("patch.empty_title"))
                .font(.headline)
            Text(language.text("patch.empty_message"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if case .ffMax = catalog {
                Button(language.text("patch.new")) { showCreate = true }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    private var searchEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: AppTheme.emptyIconSize, weight: .light))
                .foregroundStyle(.secondary)
            Text(language.text("patch.search_empty"))
                .font(.headline)
            Text(language.text("patch.search_empty_message"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }
}

private struct PatchProjectRow: View {
    let item: PatchLibraryItem
    let language: AppLanguage

    var body: some View {
        HStack(spacing: 12) {
            if item.isLocked {
                AppRowIcon(systemName: "lock.doc.fill")
            } else {
                Text("💀")
                    .font(.system(size: 24))
                    .frame(width: AppTheme.rowIconFrame, height: AppTheme.rowIconFrame)
                    .background(AppTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                AnimatedPatchTitle(
                    title: item.displayName
                )
                Text(item.isLocked
                     ? language.text("patch.tap_to_unlock")
                     : language.text(
                        item.summary.schemaVersion >= 2 ? "patch.workspace_items_count" : "patch.rules_count",
                        Int64((item.project?.rules.count ?? 0) + (item.project?.directories.count ?? 0))
                     ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if item.summary.isPasswordProtected {
                Image(systemName: "key.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(language.text("patch.password_protected"))
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AnimatedPatchTitle: View {
    let title: String

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let progress = timeline.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 2.8) / 2.8

            Text(title)
                .font(.body.weight(.bold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.green, AppTheme.accent, .white, .green, AppTheme.accent, .green],
                        startPoint: UnitPoint(x: CGFloat(progress - 1.0), y: 0.5),
                        endPoint: UnitPoint(x: CGFloat(progress), y: 0.5)
                    )
                )
        }
    }
}

private struct PatchUnlockView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: PatchProjectStore
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(language.text("patch.password"), text: $password)
                        .textContentType(.password)
                        .submitLabel(.done)
                        .onSubmit(unlock)
                        .onChange(of: password) { _ in
                            store.clearUnlockError()
                        }
                    if let errorKey = store.unlockErrorKey {
                        Text(language.text(errorKey))
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text(language.text("patch.password_once_message"))
                }
            }
            .navigationTitle(language.text("patch.unlock"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(language.text("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(language.text("patch.unlock"), action: unlock)
                        .disabled(password.isEmpty || store.isBusy)
                }
            }
        }
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        store.unlock(password: password)
    }
}

private struct PatchProjectDetailView: View {
    @Environment(\.appLanguage) private var language
    @ObservedObject var store: PatchProjectStore
    let projectID: UUID
    @State private var showEditor = false
    @State private var editingRule: PatchRule?
    @State private var showApplyConfirmation = false
    @State private var showRestoreConfirmation = false
    @State private var isWorking = false
    @State private var actionAlert: PatchStoreAlert?

    private var item: PatchLibraryItem? {
        store.items.first(where: { $0.id == projectID })
    }

    private var receipt: PatchTransactionReceipt? {
        DevicePatchService.latestReceipt(projectID: projectID)
    }

    private var isWorkspaceProject: Bool {
        (item?.summary.schemaVersion ?? 1) >= 2
    }

    var body: some View {
        List {
            if let item, let project = item.project {
                if isWorkspaceProject {
                    Section {
                        ForEach(project.allBundleIdentifiers, id: \.self) { bundleID in
                            Label {
                                Text(bundleID)
                                    .font(.subheadline.monospaced())
                            } icon: {
                                Image(systemName: "app.dashed")
                                    .foregroundStyle(AppTheme.accent)
                            }
                        }
                        if let workspaceURL = item.workspaceURL {
                            NavigationLink {
                                FileBrowserView(
                                    containerPath: workspaceURL.path,
                                    title: project.name,
                                    bundleID: nil
                                )
                            } label: {
                                Label(
                                    language.text("patch.open_workspace"),
                                    systemImage: "folder"
                                )
                            }
                        }
                    } header: {
                        Text(language.text("patch.workspace"))
                    } footer: {
                        Text(language.text("patch.workspace_detail_footer"))
                    }
                    .listRowBackground(Color.black)
                }

                Section(language.text("patch.password")) {
                    HStack(spacing: 12) {
                        Image(systemName: item.summary.isPasswordProtected ? "lock.fill" : "lock.open")
                            .foregroundStyle(AppTheme.accent)
                            .frame(width: 24)
                        Text(language.text(item.summary.isPasswordProtected
                            ? "patch.password_locked"
                            : "patch.no_password"))
                            .font(.subheadline)
                    }
                }
                .listRowBackground(Color.black)

                Section {
                    Button {
                        showApplyConfirmation = true
                    } label: {
                        actionLabel("ATIVAR HS", systemImage: "checkmark.shield.fill")
                    }
                    .disabled(isWorking)

                    if receipt != nil {
                        Button(role: .destructive) {
                            showRestoreConfirmation = true
                        } label: {
                            actionLabel("RESTAURAR ORIGINAL", systemImage: "arrow.uturn.backward.circle")
                        }
                        .disabled(isWorking)
                    }

                }
                .listRowBackground(Color.black)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .foregroundStyle(AppTheme.accent)
        .tint(AppTheme.accent)
        .navigationTitle("HS VIP")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if isWorking { ProgressView().tint(AppTheme.accent) }
            }
        }
        .sheet(isPresented: $showEditor) {
            if let item, let project = item.project {
                PatchProjectEditorView(
                    existingProject: project,
                    passwordIsProtected: item.summary.isPasswordProtected
                ) { updatedProject, _ in
                    store.update(project: updatedProject)
                }
            }
        }
        .sheet(item: $editingRule) { rule in
            PatchRuleEditorView(rule: rule) { updatedRule in
                updateRule(updatedRule)
            }
        }
        .confirmationDialog(
            language.text("patch.apply_confirm_title"),
            isPresented: $showApplyConfirmation,
            titleVisibility: .visible
        ) {
            Button("ATIVAR HS") { apply() }
            Button(language.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(language.text("patch.apply_confirm_message"))
        }
        .confirmationDialog(
            language.text("patch.restore_confirm_title"),
            isPresented: $showRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button("RESTAURAR ORIGINAL", role: .destructive) { restore() }
            Button(language.text("common.cancel"), role: .cancel) {}
        }
        .alert(item: $actionAlert) { alert in
            Alert(
                title: Text(language.text(alert.titleKey)),
                message: Text(alert.message(language: language)),
                dismissButton: .default(Text(language.text("common.ok")))
            )
        }
    }

    private func actionLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .fontWeight(.bold)
            .foregroundStyle(AppTheme.accent)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(AppTheme.accent, lineWidth: 1)
            )
    }

    private func ruleSummary(_ rule: PatchRule) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(rule.bundleID)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(rule.relativePath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Label(rule.replacementFilename, systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(AppTheme.accent)
        }
        .padding(.vertical, 3)
    }

    private func updateRule(_ updatedRule: PatchRule) {
        guard var project = item?.project,
              let index = project.rules.firstIndex(where: { $0.id == updatedRule.id }) else {
            return
        }
        project.rules[index] = updatedRule
        project.updatedAt = Date()
        do {
            try PatchPackageCodec.validate(project)
            store.update(project: project)
        } catch let error as PatchPackageError {
            actionAlert = PatchStoreAlert(
                titleKey: "common.failed",
                messageKey: error.localizationKey,
                messageArgument: error.localizationArgument
            )
        } catch {
            actionAlert = PatchStoreAlert(
                titleKey: "common.failed",
                messageKey: "patch.error.invalid_project"
            )
        }
    }

    private func apply() {
        guard let item, let baseProject = item.project else { return }
        isWorking = true
        Task.detached(priority: .userInitiated) {
            do {
                let project = baseProject
                _ = try DevicePatchService.apply(project: project)
                await MainActor.run {
                    store.reload()
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.done", messageKey: "hs_activated_success")
                }
            } catch let error as PatchPackageError {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: error.localizationKey,
                        messageArgument: error.localizationArgument
                    )
                }
            } catch {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.failed", messageKey: "patch.error.apply")
                }
            }
        }
    }

    private func restore() {
        guard let receipt else { return }
        isWorking = true
        Task.detached(priority: .userInitiated) {
            do {
                try DevicePatchService.restore(receipt: receipt)
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.done", messageKey: "original_restored_success")
                }
            } catch let error as PatchPackageError {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(
                        titleKey: "common.failed",
                        messageKey: error.localizationKey,
                        messageArgument: error.localizationArgument
                    )
                }
            } catch {
                await MainActor.run {
                    isWorking = false
                    actionAlert = PatchStoreAlert(titleKey: "common.failed", messageKey: "patch.error.restore")
                }
            }
        }
    }
}

private struct NeonFunctionBorder: View {
    let cornerRadius: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 8.0)) { timeline in
            let pulse = (sin(timeline.date.timeIntervalSinceReferenceDate * 2.0) + 1.0) / 2.0
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.red.opacity(0.18 + pulse * 0.30), lineWidth: 1.2)
                .shadow(color: Color.red.opacity(0.12 + pulse * 0.22), radius: 5)
        }
        .allowsHitTesting(false)
    }
}

private struct NeonMoleculeBackground: View {
    private static let points: [CGPoint] = [
        CGPoint(x: 0.08, y: 0.10), CGPoint(x: 0.23, y: 0.17),
        CGPoint(x: 0.41, y: 0.08), CGPoint(x: 0.63, y: 0.16),
        CGPoint(x: 0.86, y: 0.09), CGPoint(x: 0.14, y: 0.37),
        CGPoint(x: 0.34, y: 0.31), CGPoint(x: 0.54, y: 0.42),
        CGPoint(x: 0.78, y: 0.34), CGPoint(x: 0.92, y: 0.50),
        CGPoint(x: 0.09, y: 0.62), CGPoint(x: 0.29, y: 0.55),
        CGPoint(x: 0.48, y: 0.69), CGPoint(x: 0.71, y: 0.60),
        CGPoint(x: 0.88, y: 0.76), CGPoint(x: 0.18, y: 0.86),
        CGPoint(x: 0.39, y: 0.91), CGPoint(x: 0.66, y: 0.84)
    ]

    private static let connections: [(Int, Int)] = [
        (0, 1), (1, 2), (2, 3), (3, 4), (0, 5), (1, 6),
        (5, 6), (6, 7), (3, 8), (7, 8), (8, 9), (5, 10),
        (6, 11), (10, 11), (11, 12), (7, 12), (7, 13), (9, 14),
        (12, 13), (13, 14), (10, 15), (11, 15), (12, 16), (13, 17),
        (15, 16), (16, 17), (14, 17)
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 8.0)) { timeline in
            Canvas(opaque: true, rendersAsynchronously: true) { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))

                let time = timeline.date.timeIntervalSinceReferenceDate
                let resolved = Self.points.enumerated().map { index, point in
                    let phase = time * 0.90 + Double(index) * 0.73
                    return CGPoint(
                        x: point.x * size.width + CGFloat(sin(phase)) * 9,
                        y: point.y * size.height + CGFloat(cos(phase * 0.83)) * 11
                    )
                }
                for (start, end) in Self.connections {
                    var path = Path()
                    path.move(to: resolved[start])
                    path.addLine(to: resolved[end])
                    context.stroke(path, with: .color(AppTheme.accent.opacity(0.30)), lineWidth: 0.8)
                }
                for point in resolved {
                    let glow = CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)
                    let core = CGRect(x: point.x - 1.3, y: point.y - 1.3, width: 2.6, height: 2.6)
                    context.fill(Path(ellipseIn: glow), with: .color(AppTheme.accent.opacity(0.18)))
                    context.fill(Path(ellipseIn: core), with: .color(AppTheme.accent.opacity(0.90)))
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct BotPatchPreview: View {
    let url: URL?
    let revision: Double
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else {
                ZStack {
                    Color.red.opacity(0.07)
                    Image(systemName: "photo").font(.title2).foregroundStyle(.white.opacity(0.3))
                }
            }
        }.frame(width: 78, height: 78).clipped()
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.red.opacity(0.2)))
            .accessibilityLabel("Prévia da skin")
            .task(id: "\(url?.path ?? "none"):\(revision)") {
                image = url.flatMap { UIImage(contentsOfFile: $0.path) }
            }
    }
}

private struct ExternalBrandHeader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: reduceMotion || scenePhase != .active)) { timeline in
            let phase = reduceMotion ? 0.5 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 6) / 6
            HStack(spacing: 14) {
                Image("ExternalLogo")
                    .resizable().scaledToFit()
                    .frame(width: 60, height: 60)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14).stroke(
                            AngularGradient(
                                colors: [.red.opacity(0.3), .red, .white.opacity(0.8), .red, .red.opacity(0.3)],
                                center: .center,
                                angle: .degrees(phase * 360)
                            ), lineWidth: 1.5
                        )
                    )
                    .shadow(color: .red.opacity(0.18), radius: 4)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("EXTERNAL")
                        .font(.system(size: 24, weight: .black, design: .rounded))
                        .tracking(2)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, .white, Color(red: 1, green: 0.3, blue: 0.3), .white, .white],
                                startPoint: UnitPoint(x: phase * 2 - 1, y: 0),
                                endPoint: UnitPoint(x: phase * 2, y: 1)
                            )
                        )
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text("EXTERNAL PREMIUM")
                        .font(.system(size: 9, weight: .heavy))
                        .tracking(2).foregroundStyle(.red)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
