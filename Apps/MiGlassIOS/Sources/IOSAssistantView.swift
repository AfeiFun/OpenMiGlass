import SwiftUI
import UIKit
import XiaoLinkCore

struct IOSAssistantView: View {
    @Bindable var model: GlassesAppModel
    @State private var photoPrompt = ""

    var body: some View {
        NavigationStack {
            List {
                Section(L("语音助手状态", "Voice Assistant")) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.aiPhase.localizedTitle).font(.headline)
                            Text(L("点击「唤醒」、喊「小爱同学」或长按右侧镜腿均可对话；询问眼前物体时自动蓝牙抓拍小图识图。",
                                   "Tap Wake, say wake word, or long-press the right temple to talk; visual questions auto-snap a Bluetooth preview."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.aiPhase != .idle {
                            Button(L("停止", "Stop"), role: .destructive) { model.stopAiAssistant() }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button(L("唤醒", "Wake")) { model.triggerAiWake() }
                                .buttonStyle(.bordered)
                                .disabled(!model.isConnected || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    NavigationLink {
                        IOSTranslateView(model: model)
                    } label: {
                        Label(L("实时同声传译", "Live Translation"), systemImage: "character.bubble.fill")
                    }

                    HStack {
                        TextField(L("问眼前画面（留空自动描述）…", "Ask about what you see…"), text: $photoPrompt)
                        Button(model.aiPhotoBusy ? L("识图中…", "Busy…") : L("拍图问 AI", "Snap & Ask")) {
                            let q = photoPrompt
                            photoPrompt = ""
                            model.askPhotoQuestion(q)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.isConnected || model.aiPhotoBusy || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section(L("Gemini 配置", "Gemini Configuration")) {
                    SecureField("Gemini API Key", text: $model.aiSettings.apiKey)
                        .textInputAutocapitalization(.never)
                    if model.isUsingEnvApiKey {
                        Text(L("正在使用启动环境变量 GEMINI_API_KEY（仅驻留内存）", "Using launch GEMINI_API_KEY (in memory only)"))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    TextField(L("Live 模型（默认 \(AiSettingsConfig.defaultLiveModel)）", "Live Model (default \(AiSettingsConfig.defaultLiveModel))"), text: $model.aiSettings.liveModel)
                        .textInputAutocapitalization(.never)
                    TextField(L("识图模型（默认 \(AiSettingsConfig.defaultVisionModel)）", "Vision Model (default \(AiSettingsConfig.defaultVisionModel))"), text: $model.aiSettings.visionModel)
                        .textInputAutocapitalization(.never)
                    Picker(L("语音音色", "Voice"), selection: $model.aiSettings.voice) {
                        Text(L("默认", "Default")).tag("")
                        ForEach(AiSettingsConfig.voices, id: \.self) { v in Text(v).tag(v) }
                    }
                    TextField(L("回答语言（留空跟随提问）", "Reply Language (blank = auto)"), text: $model.aiSettings.language)
                    Toggle(L("启用 Google 联网搜索", "Google Search Grounding"), isOn: $model.aiSettings.googleSearch)
                    Text(L("需 Gemini API 已开通结算（Billing）；若配额不足将自动降级。",
                           "Requires Gemini API billing; automatically falls back if quota is unavailable."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L("自定义提示词", "Custom Instructions"), text: $model.aiSettings.customInstructions, axis: .vertical)
                        .lineLimit(3...5)
                }

                Section {
                    if model.aiTurns.isEmpty {
                        Text(L("暂无记录", "No turns yet")).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.aiTurns) { turn in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(turn.question.isEmpty ? L("（未转写）", "(No transcript)") : turn.question).font(.subheadline.bold())
                                if let data = turn.photoData, let uiImg = UIImage(data: data) {
                                    Image(uiImage: uiImg)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxHeight: 160)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                if !turn.answer.isEmpty {
                                    Text(turn.answer).font(.body)
                                }
                                if let err = turn.error {
                                    Text(err).font(.caption).foregroundStyle(.red)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    HStack {
                        Text(L("最近对话记录", "Recent Turns"))
                        Spacer()
                        if !model.aiTurns.isEmpty {
                            Button(L("清空", "Clear")) { model.clearAiHistory() }
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("Gemini")
        }
    }
}
