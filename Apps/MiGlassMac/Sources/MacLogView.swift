import AppKit
import SwiftUI
import XiaoLinkCore

struct MacLogView: View {
    @Bindable var model: GlassesAppModel

    var body: some View {
        HStack(spacing: 0) {
            // 左侧：快捷协议指令
            List {
                Section(L("底层协议指令调试", "Protocol Commands")) {
                    ForEach(GlassesCommands.catalog) { cmd in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cmd.title).font(.body.weight(.medium))
                                Text("type \(cmd.type) / id \(cmd.commandId) · \(cmd.explanation)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(cmd.changesDevice ? L("执行", "Run") : L("发送", "Send")) {
                                model.sendCommand(cmd)
                            }
                            .disabled(!model.isConnected)
                        }
                        .padding(.vertical, 4)
                    }
                }
                if !model.lastPacketDump.isEmpty {
                    Section(L("最近一次响应 Protobuf Dump", "Last Protobuf Response Dump")) {
                        Text(model.lastPacketDump)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(width: 320)
            .frame(maxHeight: .infinity)

            Divider()

            // 右侧：实时运行日志
            VStack(spacing: 0) {
                HStack {
                    Text(L("运行日志（共 \(model.logs.count) 行）", "Logs (\(model.logs.count) lines)"))
                        .font(.headline)
                    Spacer()
                    Button(L("复制全部", "Copy All")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.logs.map(\.text).joined(separator: "\n"), forType: .string)
                    }
                    Button(L("清空", "Clear")) { model.clearLogs() }
                }
                .padding(12)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(model.logs) { entry in
                                Text(entry.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(lineColor(entry.text))
                                    .textSelection(.enabled)
                                    .id(entry.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: model.logs.last?.id) { _, lastId in
                        if let lastId { proxy.scrollTo(lastId, anchor: .bottom) }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(L("日志与指令", "Logs & Commands"))
    }

    private func lineColor(_ line: String) -> Color {
        if line.contains("失败") || line.contains("错误") || line.contains("Error") || line.contains("failed") { return .red }
        if line.contains("事件：") || line.contains("Event:") { return .green }
        if line.contains("→") || line.contains("←") { return .blue }
        return .primary
    }
}
