import SwiftUI
import XiaoLinkCore

struct MacTranslateView: View {
    @Bindable var model: GlassesAppModel

    private let presets: [(label: String, value: String)] = [
        ("中文", "Chinese"),
        ("English", "English"),
        ("日本語", "Japanese"),
        ("한국어", "Korean"),
        ("Deutsch", "German"),
        ("Français", "French"),
        ("Español", "Spanish"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            // 顶部控制卡片
            VStack(alignment: .leading, spacing: 14) {
                MacCardHeader(
                    icon: "character.bubble.fill",
                    iconColor: .purple,
                    title: L("实时同声传译", "Live Simultaneous Translation"),
                    subtitle: L("蓝牙翻译麦直连 Gemini Live，实时滚动双语字幕并播报译文",
                                "Streams glasses mic over Bluetooth into Gemini Live for real-time bilingual subtitles & speech")
                ) {
                    HStack(spacing: 10) {
                        MacStatusPill(
                            text: model.translate.phase.localizedTitle,
                            dotColor: model.translate.isActive ? .green : .secondary.opacity(0.5),
                            tint: model.translate.isActive ? .green : .secondary
                        )
                        if model.translate.isActive {
                            Button(L("停止同传", "Stop"), role: .destructive) {
                                model.stopTranslate()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                        } else {
                            Button {
                                model.startTranslate()
                            } label: {
                                Label(L("开始实时同传", "Start Translating"), systemImage: "waveform")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.isConnected || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Text(L("目标语言", "Target"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)

                    ForEach(presets, id: \.value) { p in
                        let selected = model.translateTarget.caseInsensitiveCompare(p.value) == .orderedSame
                        Button(p.label) {
                            model.translateTarget = p.value
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(selected ? .semibold : .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .foregroundStyle(selected ? .white : .primary)
                        .background(
                            Capsule()
                                .fill(selected ? Color.accentColor : MacTheme.subtleFill)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(selected ? Color.clear : MacTheme.hairline, lineWidth: 0.75)
                        )
                        .disabled(model.translate.isActive)
                    }

                    Spacer(minLength: 6)

                    TextField(L("自定义语言…", "Custom…"), text: $model.translateTarget)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                        .controlSize(.small)
                        .disabled(model.translate.isActive)
                }

                if model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label(L("请先在「AI 语音与设置」填入 Gemini API Key。", "Set your Gemini API Key in AI & Gemini settings first."), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let err = model.translate.error {
                    Label(err, systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(20)
            .background(MacTheme.elevatedSurface)

            Divider()

            // 双语实时字幕流
            ScrollViewReader { proxy in
                let allLines = model.translate.lines + (model.translate.current.map { [$0] } ?? [])
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if allLines.isEmpty {
                            VStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color.purple.opacity(0.10))
                                        .frame(width: 64, height: 64)
                                    Image(systemName: "waveform.and.mic")
                                        .font(.system(size: 26))
                                        .foregroundStyle(.purple)
                                }
                                Text(L("准备就绪", "Ready to Translate"))
                                    .font(.title3.weight(.semibold))
                                Text(L("点击右上角「开始实时同传」，对方说话时这里会实时滚动原文与译文，并自动播报语音译文。",
                                       "Click Start Translating to stream live source speech, bilingual captions, and spoken translations."))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 420)
                            }
                            .frame(maxWidth: .infinity, minHeight: 360)
                        } else {
                            ForEach(allLines) { line in
                                let isLive = (line.id == model.translate.current?.id)
                                MacSurfaceCard(padding: 16, cornerRadius: 14) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        if !line.heard.isEmpty {
                                            Text(line.heard)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        if !line.translation.isEmpty {
                                            Text(line.translation)
                                                .font(.title3.weight(.semibold))
                                                .textSelection(.enabled)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(isLive ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1.5)
                                )
                                .id(line.id)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: allLines.last?.id) { _, lastId in
                    if let lastId {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
        .navigationTitle(L("实时同传", "Live Translate"))
    }
}
