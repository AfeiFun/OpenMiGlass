import SwiftUI
import UIKit

/// MiGlass iOS 统一视觉体系：与 Mac 端一致的黑曜石钛金属硬件质感
enum IOSTheme {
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
}

/// 真实渲染的黑曜石钛金属眼镜产品图（取自 Assets.xcassets 中的 GlassesHero）
struct IOSGlassesArtworkView: View {
    var size: CGFloat = 68
    var cornerRadius: CGFloat = 16
    var glowing: Bool = false

    var body: some View {
        ZStack {
            if let uiImg = UIImage(named: "GlassesHero") {
                Image(uiImage: uiImg)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(IOSTheme.heroGradient)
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
                        colors: [Color.white.opacity(glowing ? 0.36 : 0.20), Color.white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(
            color: glowing ? Color.blue.opacity(0.32) : Color.black.opacity(0.25),
            radius: glowing ? 12 : 6,
            y: 3
        )
    }
}

/// 统一状态胶囊标签
struct IOSStatusPill: View {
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
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(onDarkSurface ? (tint == .secondary ? Color.white.opacity(0.86) : tint) : tint)
        .background(
            Capsule()
                .fill(onDarkSurface ? Color.white.opacity(0.12) : tint.opacity(0.13))
        )
        .overlay(
            Capsule()
                .strokeBorder(onDarkSurface ? Color.white.opacity(0.15) : tint.opacity(0.18), lineWidth: 0.75)
        )
    }
}

/// 硬件快捷操作磁贴按钮
struct IOSActionTile: View {
    let title: String
    let icon: String
    var active: Bool = false
    var activeTint: Color = .red
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(active ? activeTint.opacity(0.18) : Color.accentColor.opacity(0.12))
                        .frame(width: 36, height: 36)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(active ? activeTint : .accentColor)
                }
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(active ? activeTint : .primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(active ? activeTint.opacity(0.08) : Color(.tertiarySystemFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? activeTint.opacity(0.4) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}
