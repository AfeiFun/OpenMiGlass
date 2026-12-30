import SwiftUI
import XiaoLinkCore

/// iOS 专属 BLE GATT 探测仪：扫描眼镜全部 Service & Characteristic，支持手动锁定 (Service, Write, Notify) 三元组并实测版本探测帧
struct IOSBleInspectorView: View {
    @Bindable var ble: IOSBleManager

    var body: some View {
        List {
            Section(L("当前锁定通道", "Locked GATT Channel")) {
                LabeledContent(L("外设", "Peripheral"), value: ble.isPeripheralConnected ? ble.connectedPeripheralName : L("未连接", "Disconnected"))
                LabeledContent("Service UUID") {
                    Text(ble.selectedServiceUUID.isEmpty ? "-" : ble.selectedServiceUUID).font(.caption2.monospaced())
                }
                LabeledContent("Write UUID") {
                    Text(ble.selectedWriteUUID.isEmpty ? L("自动匹配", "Auto") : ble.selectedWriteUUID).font(.caption2.monospaced())
                }
                LabeledContent("Notify UUID") {
                    Text(ble.selectedNotifyUUID.isEmpty ? L("自动匹配", "Auto") : ble.selectedNotifyUUID).font(.caption2.monospaced())
                }
                HStack {
                    Button(L("应用所选 UUID", "Apply UUIDs")) { ble.applySelectedCharacteristics() }
                        .buttonStyle(.bordered)
                        .disabled(!ble.isPeripheralConnected)
                    Button(L("发版本探测帧", "Send V1 Probe")) { ble.sendVersionProbe() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!ble.isPeripheralConnected)
                }
            }

            Section(L("扫描并连接目标外设", "Scan & Inspect Peripheral")) {
                Button(ble.isScanning ? L("停止扫描", "Stop Scan") : L("开始扫描 BLE 外设", "Start BLE Scan")) {
                    ble.isScanning ? ble.stopScan() : ble.startScan()
                }
                ForEach(ble.discoveredDevices) { dev in
                    Button {
                        ble.inspectPeripheral(id: dev.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(dev.name).foregroundStyle(.primary)
                                Text("RSSI \(dev.rssi) dBm" + (dev.serviceUUIDs.isEmpty ? "" : " · \(dev.serviceUUIDs.joined(separator: ", "))"))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if ble.connectedPeripheralId == dev.id && ble.isPeripheralConnected {
                                Text(L("已连", "Connected")).font(.caption).foregroundStyle(.green)
                            } else if ble.connectedPeripheralId == dev.id {
                                Text(L("连接中", "Connecting")).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }

            if !ble.discoveredCharacteristics.isEmpty {
                Section(L("已发现 GATT 特征（共 \(ble.discoveredCharacteristics.count) 个）", "Discovered Characteristics (\(ble.discoveredCharacteristics.count))")) {
                    ForEach(ble.discoveredCharacteristics) { ch in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Service: \(ch.serviceUUID)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            Text("Char: \(ch.uuid)").font(.caption.monospaced().bold())
                            Text(L("属性：\(ch.properties.joined(separator: " / "))", "Props: \(ch.properties.joined(separator: " / "))")).font(.caption2).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                if ch.canWrite || ch.canWriteWithoutResponse {
                                    Button(L("设为 Write", "Set Write")) {
                                        ble.selectWriteCharacteristic(serviceUUID: ch.serviceUUID, charUUID: ch.uuid)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                if ch.canNotify {
                                    Button(L("设为 Notify", "Set Notify")) {
                                        ble.selectNotifyCharacteristic(serviceUUID: ch.serviceUUID, charUUID: ch.uuid)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section(L("原始 Hex 探测日志", "Raw Hex Probe Log")) {
                if ble.probeLogs.isEmpty {
                    Text(L("暂无日志", "No logs")).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(ble.probeLogs.reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle(L("BLE GATT 探测仪", "BLE GATT Inspector"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
