import Foundation

public enum BluetoothTransportKind: String, Sendable {
    case classicSPP
    case bleGatt
}

/// 平台无关的蓝牙字节流传输抽象（macOS 实现为 IOBluetooth RFCOMM SPP，iOS 实现为 CoreBluetooth BLE GATT）
public protocol BluetoothLink: AnyObject, Sendable {
    var displayName: String { get }
    var address: String { get }
    var transportKind: BluetoothTransportKind { get }
    var maxWriteChunkSize: Int { get }

    func open(
        onBytes: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Swift.Error?) -> Void
    ) async throws

    func write(_ data: Data) throws
    func close()
}

public extension BluetoothLink {
    var maxWriteChunkSize: Int { 16394 }
}
