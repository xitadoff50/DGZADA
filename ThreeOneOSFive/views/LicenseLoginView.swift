import SwiftUI

struct LicenseGateView<Content: View>: View {
    @StateObject private var license = LicenseSession()
    @ViewBuilder let content: () -> Content
    var body: some View {
        Group {
            if license.isAuthorized { content().environmentObject(license) }
            else { LicenseLoginView(license: license) }
        }.task { await license.restoreAccess() }
    }
}

struct LicenseLoginView: View {
    @ObservedObject var license: LicenseSession
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                RemoteThemeBackground(slot: .activation) {
                Image("LoginArtwork")
                    .resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped().ignoresSafeArea()
                    .accessibilityHidden(true)
                }
                LinearGradient(colors: [.black.opacity(0.03), .black.opacity(0.08), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 18) {
                        Color.clear.frame(height: geometry.size.height * 0.36).accessibilityHidden(true)
                        LicenseKeyForm(license: license)
                        Spacer(minLength: 18)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 24)
                    .frame(maxWidth: 460)
                    .frame(minHeight: geometry.size.height)
                    .frame(maxWidth: .infinity)
                }.scrollDismissesKeyboard(.interactively)
            }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme.accent)
        .task { TPDAppStatus.shared.iniciar() }
    }

}

private struct LicenseKeyForm: View {
    @ObservedObject var license: LicenseSession
    @State private var key = ""
    @FocusState private var keyFocused: Bool
    private var emptyKey: Bool { key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(AppTheme.accent.opacity(0.16)).frame(width: 46, height: 46)
                        Circle().stroke(AppTheme.accent.opacity(0.45), lineWidth: 1).frame(width: 46, height: 46)
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(AppTheme.accent)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("TROPA DO D")
                            .font(.system(size: 18, weight: .heavy, design: .rounded))
                            .tracking(2.6)
                            .foregroundStyle(.white)
                        Text("ACESSO EXCLUSIVO")
                            .font(.system(size: 9, weight: .bold)).tracking(2)
                            .foregroundStyle(AppTheme.accent)
                    }
                    Spacer(minLength: 0)
                    TPDOnlinePill()
                }
                Rectangle()
                    .fill(LinearGradient(colors: [AppTheme.accent.opacity(0.7), .clear], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 1.2)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("CHAVE DE ACESSO").font(.system(size: 10, weight: .bold)).tracking(1.8).foregroundStyle(.white.opacity(0.7))
                HStack(spacing: 12) {
                    Image(systemName: "key.fill").foregroundStyle(AppTheme.accent)
                    SecureField("Digite sua chave", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($keyFocused)
                        .submitLabel(.go)
                        .onSubmit(activate)
                }
                .padding(17)
                .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(keyFocused ? AppTheme.accent : .white.opacity(0.16)))
            }
            Button(action: activate) {
                HStack(spacing: 12) {
                    if license.isChecking { ProgressView().tint(.white) }
                    Text(license.isChecking ? "Validando acesso…" : "Entrar no painel")
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.right")
                }
                .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                .padding(18).frame(maxWidth: .infinity)
                .background(LinearGradient(colors: [AppTheme.accent, Color(red: 0.56, green: 0.015, blue: 0.055)], startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 14))
                .opacity(emptyKey || license.isChecking ? 0.5 : 1)
            }.buttonStyle(.plain).disabled(emptyKey || license.isChecking)
            if !license.message.isEmpty {
                Text(license.message)
                    .font(.footnote).foregroundStyle(license.isError ? AppTheme.accent : .white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(AppTheme.accent.opacity(0.38)))
        // Keep the form inexpensive to redraw during keyboard input.
    }

    private func activate() {
        guard !emptyKey, !license.isChecking else { return }
        keyFocused = false
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await license.activate(key: trimmed) }
    }
}
