import SwiftUI

enum AppTheme {
    static let accent = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 1.00, green: 0.00, blue: 0.03, alpha: 1.00)
                : UIColor(red: 0.96, green: 0.00, blue: 0.03, alpha: 1.00)
        }
    )
    static let secondaryAccent = Color(red: 1.00, green: 0.00, blue: 0.12)
    static let pageBackground = Color.black
    static let consoleBackground = Color.black
    static let pageInset: CGFloat = 16
    static let rowIconSize: CGFloat = 17
    static let rowIconFrame: CGFloat = 28
    static let fileRowIconSize: CGFloat = 17
    static let fileRowIconFrame: CGFloat = 30
    static let fileRowHeight: CGFloat = 60
    static let appIconSize: CGFloat = 32
    static let emptyIconSize: CGFloat = 30
    static let selectionIconSize: CGFloat = 18
}

struct AppRowIcon: View {
    let systemName: String
    var tint: Color = AppTheme.accent
    var symbolSize: CGFloat = AppTheme.rowIconSize
    var frameSize: CGFloat = AppTheme.rowIconFrame

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(tint.opacity(0.12))
            Image(systemName: systemName)
                .font(.system(size: symbolSize, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: frameSize, height: frameSize)
        .accessibilityHidden(true)
    }
}

struct AppSearchField: View {
    @Binding var text: String
    let prompt: String
    let clearLabel: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(prompt, text: $text)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(clearLabel)
            }
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 36)
        .background(
            Color(uiColor: .secondarySystemFill),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .padding(.horizontal, AppTheme.pageInset)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

struct AppLogo: View {
    var size: CGFloat = 44

    var body: some View {
        Group {
            if let icon = UIImage(named: "AppIcon60x60")
                ?? Bundle.main.path(forResource: "AppIcon60x60@2x", ofType: "png").flatMap(UIImage.init(contentsOfFile:))
                ?? UIImage(named: "AppIcon") {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "slider.horizontal.3")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .accessibilityHidden(true)
    }
}

enum BrandLinks {
    static let tutorial = URL(string: "https://youtube.com/shorts/npSUpdj9NZ4?is=hshmE1U8jIjsefnc")!
    static let community = URL(string: "https://whatsapp.com/channel/0029Vb7aJm8FnSzIUyHLvb0h")!
    static let store = URL(string: "https://dgzadaxff.nrxx.online")!
}

struct BrandDestinationLink: View {
    let title: String
    let icon: String
    let destination: URL
    var body: some View {
        Link(destination: destination) {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(AppTheme.consoleBackground, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.accent.opacity(0.35)))
        }.buttonStyle(.plain)
    }
}

struct FlowTitle: View {
    let title: String
    var isPaused: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || isPaused || scenePhase != .active)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2
            Text(title)
                .foregroundStyle(.white)
                .overlay {
                    if !reduceMotion && !isPaused && scenePhase == .active {
                        GeometryReader { geometry in
                            LinearGradient(colors: [.clear, AppTheme.accent, .white, AppTheme.accent, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: geometry.size.width)
                                .offset(x: geometry.size.width * (phase * 2 - 1))
                        }.mask(Text(title))
                    }
                }
        }
    }
}

struct PatchLightningBorder: View {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.8) / 2.8
            let angle = reduceMotion ? 0.0 : phase * 360.0
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(AppTheme.accent.opacity(isActive ? 0.65 : 0.22), lineWidth: 1)
                RoundedRectangle(cornerRadius: 16)
                    .stroke(
                        AngularGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .clear, location: 0.65),
                            .init(color: AppTheme.accent.opacity(0.3), location: 0.78),
                            .init(color: AppTheme.accent, location: 0.92),
                            .init(color: Color(red: 1, green: 0.65, blue: 0.65), location: 0.96),
                            .init(color: .clear, location: 1)
                        ], center: .center, startAngle: .degrees(angle), endAngle: .degrees(angle + 360)),
                        lineWidth: isActive ? 2 : 1.5
                    )
                    .shadow(color: AppTheme.accent.opacity(0.5), radius: 4)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
