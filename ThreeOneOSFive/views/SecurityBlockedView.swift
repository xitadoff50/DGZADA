import SwiftUI

/// Tela exibida quando AntiCrack.verifyAtLaunch() retorna false.
/// Interface completamente bloqueada — sem forma de voltar ao app real.
struct SecurityBlockedView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 32) {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "lock.slash.fill")
                        .font(.system(size: 64, weight: .light))
                        .foregroundStyle(AppTheme.accent)
                    Text("ACESSO BLOQUEADO")
                        .font(.system(size: 11, weight: .bold)).tracking(3)
                        .foregroundStyle(AppTheme.accent)
                }
                VStack(spacing: 12) {
                    Text("Esta versão do app foi\nmodificada ou crackeada.")
                        .font(.system(size: 22, weight: .black, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                    Text("Entre em contato com o suporte para verificar seu acesso.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                Spacer()
                Text("Código de erro: AC-\(errorCode)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.2))
                    .padding(.bottom, 24)
            }
            .padding(.horizontal, 32)
        }
        .preferredColorScheme(.dark)
    }

    /// Código de erro derivado do fingerprint atual — identifica o dispositivo
    /// sem expor informações, útil para diagnóstico em suporte.
    private var errorCode: String {
        let fp = AntiCrack.deviceFingerprint()
        return String(fp.prefix(8)).uppercased()
    }
}
