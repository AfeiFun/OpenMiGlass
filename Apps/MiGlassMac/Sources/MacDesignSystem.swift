import AppKit
import SwiftUI

/// MiGlass Mac 统一视觉体系：黑曜石钛金属硬件质感 + 原生 macOS 层次卡片，自动适配浅色与深色模式
enum MacTheme {
    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.08, green: 0.10, blue: 0.16),
            Color(red: 0.13, green: 0.16, blue: 0.25),
            Color(red: 0.07, green: 0.09, blue: 0.14),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let cinemaGradient = LinearGradient(
        colors: [
            Color(red: 0.07, green: 0.09, blue: 0.13),
            Color(red: 0.03, green: 0.04, blue: 0.06),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let canvasBackground = Color(nsColor: .windowBackgroundColor)
    static let elevatedSurface = Color(nsColor: .controlBackgroundColor)
    static let subtleFill = Color.primary.opacity(0.045)
    static let hairline = Color.primary.opacity(0.09)
}

/// 真实渲染的黑曜石钛金属眼镜产品图（取自 Assets.xcassets 中的 GlassesHero，兜底 AppIcon）
struct MacGlassesArtworkView: View {
    var size: CGFloat = 76
    var cornerRadius: CGFloat = 18
    var glowing: Bool = false

    var body: some View {
        ZStack {
            if let nsImg = NSImage(named: "GlassesHero") ?? NSImage(named: "AppIcon") {
                Image(nsImage: nsImg)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(MacTheme.heroGradient)
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: "eyeglasses")
                            .font(.system(size: size * 0.42, weight: .medium))
                            .foregroundStyle(.white)
                    }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(glowing ? 0.38 : 0.22),
                            Color.white.opacity(0.06),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(
            color: glowing ? Color.blue.opacity(0.35) : Color.black.opacity(0.28),
            radius: glowing ? 14 : 8,
            y: 4
        )
    }
}

/// 统一卡片容器：柔和阴影 + 极细描边 + 充裕留白
struct MacSurfaceCard<Content: View>: View {
    var padding: CGFloat = 18
    var cornerRadius: CGFloat = 16
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(MacTheme.elevatedSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(MacTheme.hairline, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.045), radius: 10, y: 3)
    }
}

/// 统一卡片标题栏（SF Symbol 徽章 + 标题 + 可选副标题与右侧操作区）
struct MacCardHeader<Trailing: View>: View {
    let icon: String
    let iconColor: Color
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let trailing: Trailing

    init(
        icon: String,
        iconColor: Color = .accentColor,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.icon = icon
        self.iconColor = iconColor
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// 状态胶囊标签（用于在线状态、电量、模式与统计）
struct MacStatusPill: View {
    let text: String
    var systemImage: String? = nil
    var dotColor: Color? = nil
    var tint: Color = .secondary
    var onDarkSurface: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
            }
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(onDarkSurface ? (tint == .secondary ? Color.white.opacity(0.85) : tint) : tint)
        .background(
            Capsule()
                .fill(onDarkSurface ? Color.white.opacity(0.11) : tint.opacity(0.13))
        )
        .overlay(
            Capsule()
                .strokeBorder(onDarkSurface ? Color.white.opacity(0.14) : tint.opacity(0.18), lineWidth: 0.75)
        )
    }
}

/// 硬件快捷操作磁贴按钮（用于拍照、录像、录音、唤醒、校准时钟）
struct MacActionTile: View {
    let title: String
    let icon: String
    var active: Bool = false
    var activeTint: Color = .red
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(active ? activeTint.opacity(0.18) : Color.accentColor.opacity(hovered ? 0.18 : 0.11))
                        .frame(width: 38, height: 38)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(active ? activeTint : .accentColor)
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(active ? activeTint : .primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(active ? activeTint.opacity(0.08) : (hovered ? Color.primary.opacity(0.06) : MacTheme.subtleFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? activeTint.opacity(0.45) : Color.primary.opacity(hovered ? 0.14 : 0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hovered = $0 }
    }
}
