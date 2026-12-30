import SwiftUI
import XiaoLinkCore

struct MacSettingsView: View {
    @Bindable var model: GlassesAppModel

    var body: some View {
        VStack(spacing: 0) {
            MacCardHeader(
                icon: "slider.horizontal.3",
                iconColor: .blue,
                title: L("眼镜参数设置", "Glasses Settings"),
                subtitle: L("实时同步并修改小米 AI 眼镜硬件配置", "Read and update Xiaomi AI Glasses firmware settings")
            ) {
                Button {
                    model.readSettings()
                } label: {
                    Label(L("重新读取", "Reload"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(!model.isConnected)
            }
            .padding(18)
            .background(MacTheme.elevatedSurface)
            Divider()

            if !model.isConnected {
                ContentUnavailableView(
                    L("未连接眼镜", "Glasses Not Connected"),
                    systemImage: "eyeglasses",
                    description: Text(L("请先在「设备连接」页面连接小米 AI 眼镜。", "Connect your Xiaomi AI Glasses on the Device tab first."))
                )
            } else if let settingData = model.settingsData {
                Form {
                    ForEach(GlassesSettings.groups) { group in
                        Section(group.title) {
                            ForEach(group.items) { item in
                                let current = GlassesSettings.get(settingData, group: group, item: item)
                                settingRow(group: group, item: item, current: current)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                ProgressView(L("正在读取眼镜设置…", "Reading glasses settings…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(L("眼镜设置", "Glasses Settings"))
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
                ForEach(options) { opt in
                    Text(opt.label).tag(opt.value)
                }
                if let current, !options.contains(where: { $0.value == current }) {
                    Text(L("当前值 (\(current))", "Current (\(current))")).tag(current)
                }
            }
        case .number:
            LabeledContent(item.label, value: current.map(String.init) ?? L("未设置", "Unset"))
        }
    }
}
