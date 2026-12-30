import SwiftUI
import UIKit
import XiaoLinkCore

struct IOSMoreView: View {
    @Bindable var model: GlassesAppModel
    @Bindable var ble: IOSBleManager

    var body: some View {
        NavigationStack {
            List {
                Section(L("通用", "General")) {
                    Picker(L("语言 / Language", "Language"), selection: $model.appLanguage) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }

                Section(L("眼镜设置", "Glasses Settings")) {
                    if !model.isConnected {
                        Text(L("请先连接眼镜以读写设置", "Connect glasses first to read or edit settings")).foregroundStyle(.secondary)
                    } else if let settingData = model.settingsData {
                        ForEach(GlassesSettings.groups) { group in
                            NavigationLink(group.title) {
                                List {
                                    ForEach(group.items) { item in
                                        let current = GlassesSettings.get(settingData, group: group, item: item)
                                        settingRow(group: group, item: item, current: current)
                                    }
                                }
                                .navigationTitle(group.title)
                            }
                        }
                        Button(L("重新读取眼镜设置", "Reload Settings")) { model.readSettings() }
                    } else {
                        Button(L("读取眼镜设置", "Read Settings")) { model.readSettings() }
                    }
                }

                Section(L("开发者工具", "Developer Tools")) {
                    NavigationLink(L("BLE GATT 探测仪", "BLE GATT Inspector")) {
                        IOSBleInspectorView(ble: ble)
                    }
                    NavigationLink(L("协议指令调试", "Protocol Commands")) {
                        List(GlassesCommands.catalog) { cmd in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(cmd.title)
                                    Text("type \(cmd.type) / id \(cmd.commandId) · \(cmd.explanation)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(cmd.changesDevice ? L("执行", "Run") : L("发送", "Send")) { model.sendCommand(cmd) }
                                    .buttonStyle(.bordered)
                                    .disabled(!model.isConnected)
                            }
                        }
                        .navigationTitle(L("协议指令", "Commands"))
                    }
                    NavigationLink(L("运行日志（\(model.logs.count) 行）", "Logs (\(model.logs.count) lines)")) {
                        List {
                            ForEach(model.logs.reversed()) { entry in
                                Text(entry.text).font(.caption2.monospaced()).textSelection(.enabled)
                            }
                        }
                        .navigationTitle(L("运行日志", "Logs"))
                        .toolbar {
                            ToolbarItemGroup(placement: .primaryAction) {
                                Button(L("复制", "Copy")) { UIPasteboard.general.string = model.logs.map(\.text).joined(separator: "\n") }
                                Button(L("清空", "Clear")) { model.clearLogs() }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L("更多", "More"))
        }
    }

    @ViewBuilder
    private func settingRow(group: GlassesSettings.Group, item: GlassesSettings.Item, current: Int64?) -> some View {
        switch item.kind {
        case .bool:
            Toggle(item.label, isOn: Binding(
                get: { current == 1 },
                set: { model.writeSetting(group: group, item: item, value: $0 ? 1 : 0) }
            ))
        case .choice(let options):
            Picker(item.label, selection: Binding(
                get: { current ?? options.first?.value ?? 0 },
                set: { model.writeSetting(group: group, item: item, value: $0) }
            )) {
                ForEach(options) { opt in Text(opt.label).tag(opt.value) }
                if let current, !options.contains(where: { $0.value == current }) {
                    Text(L("当前值 (\(current))", "Current (\(current))")).tag(current)
                }
            }
        case .number:
            LabeledContent(item.label, value: current.map(String.init) ?? L("未设置", "Unset"))
        }
    }
}
