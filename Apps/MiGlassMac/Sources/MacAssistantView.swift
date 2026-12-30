import AppKit
import SwiftUI
import XiaoLinkCore

struct MacAssistantView: View {
    @Bindable var model: GlassesAppModel
    @State private var photoPrompt = ""

    var body: some View {
        HStack(spacing: 0) {
            // 左侧：Gemini 参数设置
            Form {
                Section(L("Gemini API 密钥", "Gemini API Key")) {
                    SecureField(
                        L("API Key", "API Key"),
                        text: $model.aiSettings.apiKey,
                        prompt: Text(L("粘贴 Gemini API Key（存入本机钥匙串）", "Paste Gemini API Key (saved in Keychain)"))
                    )
                    if model.aiSettings.apiKey.isEmpty {
                        Text(L("尚未配置 Key，可通过环境变量 GEMINI_API_KEY 注入启动或在此粘贴（安全存入钥匙串）。",
                               "No API Key set. Launch with GEMINI_API_KEY or paste here (saved in Keychain)."))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if model.isUsingEnvApiKey {
                        Text(L("正在使用启动环境变量 GEMINI_API_KEY（仅驻留内存，不落盘）。",
                               "Using GEMINI_API_KEY from launch environment (in memory only, never written to disk)."))
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text(L("已配置 API Key（安全保存在本机钥匙串）。", "API Key saved securely in Keychain."))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                Section(L("模型与语音", "Model & Voice")) {
                    TextField(L("Live 模型（默认 \(AiSettingsConfig.defaultLiveModel)）", "Live Model (default \(AiSettingsConfig.defaultLiveModel))"), text: $model.aiSettings.liveModel)
                    TextField(L("识图模型（默认 \(AiSettingsConfig.defaultVisionModel)）", "Vision Model (default \(AiSettingsConfig.defaultVisionModel))"), text: $model.aiSettings.visionModel)
                    Picker(L("语音音色", "Voice"), selection: $model.aiSettings.voice) {
                        Text(L("默认", "Default")).tag("")
                        ForEach(AiSettingsConfig.voices, id: \.self) { v in
                            Text(v).tag(v)
                        }
                    }
                    TextField(L("回答语言（留空跟随提问）", "Reply Language (blank = auto)"), text: $model.aiSettings.language)
                    Toggle(L("启用 Google 联网搜索", "Google Search Grounding"), isOn: $model.aiSettings.googleSearch)
                    Text(L("需 Gemini API 已开通结算（Billing）；若配额不足将自动降级为无联网模式。",
                           "Requires Gemini API billing; automatically falls back if quota is unavailable."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(L("自定义提示词", "Custom Instructions")) {
                    TextEditor(text: $model.aiSettings.customInstructions)
                        .frame(minHeight: 80)
                }
            }
            .formStyle(.grouped)
            .frame(width: 310)
            .frame(maxHeight: .infinity)

            Divider()

            // 右侧：镜腿语音助手状态与对话历史
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    MacCardHeader(
                        icon: "sparkles",
                        iconColor: .blue,
                        title: L("眼镜语音助手", "Glasses Voice Assistant"),
                        subtitle: L("点击「唤醒助手」、喊「小爱同学」或长按右侧镜腿均可对话，问眼前物体时自动抓拍 576×432 识图",
                                    "Click Wake AI, say wake word, or long-press right temple to talk; visual questions auto-snap a 576×432 preview")
                    ) {
                        HStack(spacing: 8) {
                            MacStatusPill(
                                text: model.aiPhase.localizedTitle,
                                dotColor: model.aiPhase == .idle ? .secondary.opacity(0.5) : .green,
                                tint: model.aiPhase == .idle ? .secondary : .green
                            )
                            if model.aiPhase != .idle {
                                Button(L("停止轮次", "Stop"), role: .destructive) { model.stopAiAssistant() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            } else {
                                Button(L("唤醒助手", "Wake AI")) { model.triggerAiWake() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(!model.isConnected || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            if !model.aiTurns.isEmpty {
                                Button(L("清空", "Clear")) { model.clearAiHistory() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }

                    // 独立 AI 拍照识图入口（蓝牙抓拍 576×432 小图直连 Gemini Vision）
                    HStack(spacing: 8) {
                        TextField(L("输入关于眼前画面的问题（留空则自动描述）…", "Ask about what you see (blank = describe)…"), text: $photoPrompt)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { triggerPhotoAsk() }
                        Button {
                            triggerPhotoAsk()
                        } label: {
                            Label(model.aiPhotoBusy ? L("识图中…", "Analyzing…") : L("拍眼前问 AI", "Snap & Ask"), systemImage: "camera.viewfinder")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.isConnected || model.aiPhotoBusy || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(18)
                .background(MacTheme.elevatedSurface)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if model.aiTurns.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "bubble.left.and.text.bubble.right")
                                    .font(.system(size: 32))
                                    .foregroundStyle(.tertiary)
                                Text(L("暂无语音或识图记录", "No Assistant History Yet"))
                                    .font(.subheadline.weight(.semibold))
                                Text(L("轻触镜腿唤醒语音助手，或点击上方「拍眼前问 AI」即可开始。",
                                       "Tap the temple to speak or use Snap & Ask above."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 280)
                        } else {
                            ForEach(model.aiTurns) { turn in
                                MacSurfaceCard(padding: 14, cornerRadius: 14) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(turn.question.isEmpty ? L("（未转写）", "(No transcript)") : turn.question)
                                            .font(.headline)
                                        if let data = turn.photoData, let img = NSImage(data: data) {
                                            Image(nsImage: img)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(maxHeight: 210)
                                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        }
                                        if !turn.answer.isEmpty {
                                            Text(turn.answer)
                                                .font(.body)
                                                .textSelection(.enabled)
                                                .padding(12)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(MacTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        }
                                        if let err = turn.error {
                                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                                .font(.caption)
                                                .foregroundStyle(.red)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(L("AI 语音与设置", "AI & Gemini"))
    }

    private func triggerPhotoAsk() {
        let q = photoPrompt
        photoPrompt = ""
        model.askPhotoQuestion(q)
    }
}
