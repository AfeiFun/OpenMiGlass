import SwiftUI
import XiaoLinkCore

struct IOSTranslateView: View {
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
            VStack(spacing: 10) {
                HStack {
                    Text(L("目标语言", "Target")).font(.subheadline.bold())
                    TextField("Chinese / English", text: $model.translateTarget)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.translate.isActive)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(presets, id: \.value) { p in
                            Button(p.label) { model.translateTarget = p.value }
                                .buttonStyle(.bordered)
                                .tint(model.translateTarget.caseInsensitiveCompare(p.value) == .orderedSame ? .accentColor : .secondary)
                                .controlSize(.small)
                                .disabled(model.translate.isActive)
                        }
                    }
                }
                HStack {
                    Text(model.translate.phase.localizedTitle)
                        .font(.caption.bold())
                        .foregroundStyle(model.translate.isActive ? .green : .secondary)
                    Spacer()
                    if model.translate.isActive {
                        Button(L("停止同传", "Stop"), role: .destructive) {
                            model.stopTranslate()
                            IOSAudioRoute.deactivate()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    } else {
                        Button(L("开始实时同传", "Start Translating")) {
                            IOSAudioRoute.configure(mode: .bluetoothOrDefault)
                            model.startTranslate()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.isConnected || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let err = model.translate.error {
                    Text(err).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .background(Color(.secondarySystemBackground))

            Divider()

            ScrollView {
                let allLines = model.translate.lines + (model.translate.current.map { [$0] } ?? [])
                LazyVStack(alignment: .leading, spacing: 10) {
                    if allLines.isEmpty {
                        Text(L("点击「开始实时同传」，对方说话时这里会实时显示双语字幕并播报译文。",
                               "Tap Start Translating for live speech interpretation and bilingual captions."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.top, 32)
                    } else {
                        ForEach(allLines) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                if !line.heard.isEmpty {
                                    Text(line.heard).font(.caption).foregroundStyle(.secondary)
                                }
                                if !line.translation.isEmpty {
                                    Text(line.translation).font(.headline)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle(L("实时同传", "Live Translate"))
        .onChange(of: model.translate.isActive) { _, active in
            if !active && !model.videoChat.isActive && !model.isStartingVideoChat && model.aiPhase == .idle {
                IOSAudioRoute.deactivate()
            }
        }
    }
}
