import SwiftUI
import UIKit

// MARK: - Estado remoto da IPA (trava, versão nova, online)

/// Consulta o servidor da Tropa do D para saber se a IPA está trancada,
/// se existe versão nova e quantas pessoas estão com o app aberto agora.
final class TPDAppStatus: ObservableObject {
    static let shared = TPDAppStatus()

    @Published private(set) var locked = false
    @Published private(set) var lockTitle = "TROPA DO D"
    @Published private(set) var lockMessage = ""
    @Published private(set) var latestVersion = ""
    @Published private(set) var latestBuild = 0
    @Published private(set) var downloadURL = ""
    @Published private(set) var online = 0
    @Published private(set) var keys = 0
    @Published private(set) var carregando = false

    private var timer: Task<Void, Never>?
    private var jaRespondeu = false

    var buildAtual: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    var versaoAtual: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var temAtualizacao: Bool { latestBuild > buildAtual }

    private var base: String {
        var bruto = FilzaLicense.baseURL
        if bruto.isEmpty { bruto = "https://187.127.23.11" }
        return bruto.hasSuffix("/") ? String(bruto.dropLast()) : bruto
    }

    func iniciar() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.atualizar()
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            }
        }
    }

    func parar() {
        timer?.cancel()
        timer = nil
    }

    func atualizar() async {
        var comps = URLComponents(string: base + "/v1/app/status")
        var itens: [URLQueryItem] = []
        if let key = FilzaLicense.savedKey(), !key.isEmpty {
            itens.append(URLQueryItem(name: "key", value: key))
        }
        itens.append(URLQueryItem(name: "hwid", value: FilzaLicense.deviceHWID()))
        comps?.queryItems = itens
        guard let url = comps?.url else { return }
        await MainActor.run { self.carregando = true }
        defer { Task { @MainActor in self.carregando = false } }
        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (dados, resposta) = try await URLSession.shared.data(for: req)
            guard let http = resposta as? HTTPURLResponse, http.statusCode == 200 else { return }
            guard let obj = try JSONSerialization.jsonObject(with: dados) as? [String: Any] else { return }
            let novo = (
                locked: (obj["locked"] as? Bool) ?? false,
                titulo: (obj["lock_title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "TROPA DO D",
                mensagem: (obj["lock_message"] as? String) ?? "",
                versao: (obj["latest_version"] as? String) ?? "",
                build: (obj["latest_build"] as? Int) ?? Int((obj["latest_build"] as? String) ?? "") ?? 0,
                url: (obj["download_url"] as? String) ?? "",
                online: (obj["online"] as? Int) ?? 0,
                keys: (obj["keys"] as? Int) ?? 0
            )
            await MainActor.run {
                self.jaRespondeu = true
                self.locked = novo.locked
                self.lockTitle = novo.titulo
                self.lockMessage = novo.mensagem
                self.latestVersion = novo.versao
                self.latestBuild = novo.build
                self.downloadURL = novo.url
                self.online = novo.online
                self.keys = novo.keys
            }
        } catch {
            // Sem rede: mantém o último estado conhecido em vez de trancar à toa.
        }
    }
}

// MARK: - Tela de trava

struct TPDLockScreen: View {
    let titulo: String
    let mensagem: String
    let online: Int
    @State private var brilho = false

    private let vermelho = Color(red: 0.86, green: 0.08, blue: 0.12)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RadialGradient(colors: [vermelho.opacity(brilho ? 0.42 : 0.24), .black.opacity(0.98)],
                           center: .top, startRadius: 12, endRadius: 520)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 3).repeatForever(autoreverses: true), value: brilho)

            VStack(spacing: 26) {
                Spacer(minLength: 0)

                TPDEmblema(vermelho: vermelho, ativo: brilho)

                VStack(spacing: 10) {
                    Text(titulo.uppercased())
                        .font(.system(size: 26, weight: .heavy, design: .rounded))
                        .tracking(5)
                        .foregroundStyle(.white)
                    Rectangle()
                        .fill(LinearGradient(colors: [.clear, vermelho, .clear], startPoint: .leading, endPoint: .trailing))
                        .frame(height: 2)
                        .frame(maxWidth: 190)
                    Text("ACESSO ENCERRADO")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(3)
                        .foregroundStyle(vermelho.opacity(0.9))
                }

                Text(mensagem.isEmpty
                     ? "NOVAS IPAS LANÇADAS!\n\nVá para o canal oficial para adquirir a versão nova."
                     : mensagem)
                    .font(.system(size: 15, weight: .medium))
                    .multilineTextAlignment(.center)
                    .lineSpacing(5)
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 22)
                    .frame(maxWidth: 380)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(vermelho.opacity(0.35), lineWidth: 1)
                    )

                HStack(spacing: 8) {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                    Text("\(online) online agora")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }

                Spacer(minLength: 0)

                Text("TROPA DO D · \(TPDAppStatus.shared.versaoAtual) (\(TPDAppStatus.shared.buildAtual))")
                    .font(.system(size: 10, weight: .medium))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.28))
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 24)
        }
        .onAppear { brilho = true }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
    }
}

// MARK: - Selo de pessoas online

struct TPDOnlinePill: View {
    var escuro = true
    @ObservedObject private var status = TPDAppStatus.shared
    @State private var pulso = false

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.30))
                    .frame(width: 17, height: 17)
                    .scaleEffect(pulso ? 1.45 : 1)
                Circle().fill(Color.green).frame(width: 8, height: 8)
            }
            Text("\(status.online)")
                .font(.system(size: 18, weight: .black, design: .rounded))
                .foregroundStyle(.white)
            Text(status.online == 1 ? "PESSOA ONLINE AGORA" : "PESSOAS ONLINE AGORA")
                .font(.system(size: 10, weight: .heavy))
                .tracking(1.1)
                .foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
        .background(
            Capsule().fill(
                LinearGradient(
                    colors: [Color(red: 0.86, green: 0.08, blue: 0.12).opacity(0.96),
                             Color(red: 0.10, green: 0.02, blue: 0.03).opacity(0.94)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
        )
        .overlay(Capsule().stroke(.white.opacity(0.20), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.45), radius: 9, y: 3)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { pulso = true }
        }
        .accessibilityLabel("\(status.online) pessoas online")
    }
}

// MARK: - Botão flutuante de IPA nova

struct TPDUpdateButton: View {
    @ObservedObject private var status = TPDAppStatus.shared
    @State private var abrir = false
    @State private var pulso = false

    private let vermelho = Color(red: 0.86, green: 0.08, blue: 0.12)

    var body: some View {
        Group {
            if status.temAtualizacao {
                Button { abrir = true } label: {
                    ZStack {
                        Circle()
                            .stroke(vermelho.opacity(pulso ? 0 : 0.55), lineWidth: 2)
                            .frame(width: 56, height: 56)
                            .scaleEffect(pulso ? 1.5 : 1)
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(
                                LinearGradient(colors: [vermelho, Color(red: 0.45, green: 0.02, blue: 0.05)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: Circle()
                            )
                            .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.8))
                            .shadow(color: vermelho.opacity(0.55), radius: 10, y: 3)
                            .overlay(alignment: .topTrailing) {
                                Text("NOVA")
                                    .font(.system(size: 8, weight: .black))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 2.5)
                                    .background(Color.green, in: Capsule())
                                    .offset(x: 10, y: -4)
                            }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("IPA nova disponível")
                .onAppear { pulso = false; withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulso = true } }
                .sheet(isPresented: $abrir) { TPDUpdateCard() }
            }
        }
    }
}

struct TPDUpdateCard: View {
    @ObservedObject private var status = TPDAppStatus.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copiado = false

    private let vermelho = Color(red: 0.86, green: 0.08, blue: 0.12)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RadialGradient(colors: [vermelho.opacity(0.22), .black], center: .top, startRadius: 10, endRadius: 420)
                .ignoresSafeArea()
            VStack(spacing: 20) {
                Capsule().fill(.white.opacity(0.2)).frame(width: 40, height: 4).padding(.top, 10)

                Image(systemName: "sparkles")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(vermelho)
                    .padding(.top, 6)

                VStack(spacing: 8) {
                    Text("IPA NOVA DISPONÍVEL")
                        .font(.system(size: 19, weight: .heavy))
                        .tracking(1.2)
                        .foregroundStyle(.white)
                    Text("Versão \(status.latestVersion.isEmpty ? "nova" : status.latestVersion) · build \(status.latestBuild)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                    Text("Você está na build \(status.buildAtual).")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.45))
                }

                if !status.downloadURL.isEmpty {
                    Button {
                        if let url = URL(string: status.downloadURL) { UIApplication.shared.open(url) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.to.line.compact")
                            Text("Baixar IPA nova")
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(17)
                        .frame(maxWidth: .infinity)
                        .background(LinearGradient(colors: [vermelho, Color(red: 0.5, green: 0.02, blue: 0.06)],
                                                   startPoint: .leading, endPoint: .trailing),
                                    in: RoundedRectangle(cornerRadius: 15))
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIPasteboard.general.string = status.downloadURL
                        copiado = true
                    } label: {
                        Text(copiado ? "Link copiado" : "Copiar link do arquivo")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("O arquivo ainda não foi publicado no painel. Fale com o dono da IPA.")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }

                Text("Depois de baixar, assine a IPA com o seu certificado e instale por cima. Sua key continua a mesma.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)

                Spacer(minLength: 0)

                Button { dismiss() } label: {
                    Text("Agora não")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 18)
            }
            .padding(.horizontal, 24)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Emblema da Tropa do D

struct EscudoShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        p.move(to: CGPoint(x: w * 0.5, y: 0))
        p.addLine(to: CGPoint(x: w, y: h * 0.15))
        p.addLine(to: CGPoint(x: w, y: h * 0.52))
        p.addCurve(to: CGPoint(x: w * 0.5, y: h),
                   control1: CGPoint(x: w * 0.98, y: h * 0.78),
                   control2: CGPoint(x: w * 0.74, y: h * 0.93))
        p.addCurve(to: CGPoint(x: 0, y: h * 0.52),
                   control1: CGPoint(x: w * 0.26, y: h * 0.93),
                   control2: CGPoint(x: w * 0.02, y: h * 0.78))
        p.addLine(to: CGPoint(x: 0, y: h * 0.15))
        p.closeSubpath()
        return p
    }
}

struct TPDEmblema: View {
    let vermelho: Color
    let ativo: Bool
    @State private var gira = false

    var body: some View {
        ZStack {
            Circle()
                .fill(vermelho.opacity(0.20))
                .frame(width: 154, height: 154)
                .blur(radius: 20)

            Circle()
                .stroke(vermelho.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [3, 8]))
                .frame(width: 138, height: 138)
                .rotationEffect(.degrees(gira ? 360 : 0))
                .animation(.linear(duration: 18).repeatForever(autoreverses: false), value: gira)

            Circle()
                .stroke(.white.opacity(0.07), lineWidth: 6)
                .frame(width: 112, height: 112)

            ZStack {
                EscudoShape()
                    .fill(LinearGradient(colors: [.white,
                                                  Color(red: 0.97, green: 0.72, blue: 0.73),
                                                  vermelho],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 84, height: 98)
                    .overlay(
                        EscudoShape()
                            .stroke(.white.opacity(0.85), lineWidth: 1.4)
                            .frame(width: 84, height: 98)
                    )
                    .shadow(color: vermelho.opacity(0.7), radius: 18)
                Text("D")
                    .font(.system(size: 42, weight: .black, design: .rounded))
                    .foregroundStyle(Color(red: 0.42, green: 0.02, blue: 0.05))
                    .offset(y: -1)
            }
            .scaleEffect(ativo ? 1.04 : 0.98)
            .animation(.easeInOut(duration: 3).repeatForever(autoreverses: true), value: ativo)
        }
        .frame(width: 160, height: 160)
        .onAppear { gira = true }
    }
}

// MARK: - Carregando a licença

struct TPDLoadingView: View {
    @State private var brilho = false
    private let vermelho = Color(red: 0.86, green: 0.08, blue: 0.12)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RadialGradient(colors: [vermelho.opacity(0.20), .black], center: .center,
                           startRadius: 20, endRadius: 420)
                .ignoresSafeArea()
            VStack(spacing: 26) {
                TPDEmblema(vermelho: vermelho, ativo: brilho)
                VStack(spacing: 8) {
                    Text("TROPA DO D")
                        .font(.system(size: 17, weight: .heavy, design: .rounded))
                        .tracking(4)
                        .foregroundStyle(.white)
                    Text("Conferindo sua key…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
                ProgressView()
                    .tint(vermelho)
                    .scaleEffect(0.9)
            }
        }
        .onAppear { brilho = true }
        .preferredColorScheme(.dark)
    }
}
