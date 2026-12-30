import Foundation
import Security

/// WearAuthV2 鉴权握手（对齐 Android xiaolink WearAuth.kt）
public final class WearAuth {
    public enum Error: Swift.Error, LocalizedError {
        case deviceNotBound
        case appVerifyFailed(Int64)
        case unexpectedReply(String)
        case signatureMismatch
        case appConfirmFailed(Int64)
        case confirmRejected
        case wearPacketError(Int64)

        public var errorDescription: String? {
            switch self {
            case .deviceNotBound: return L("设备未绑定（错误码 4），请先绑定小米账号", "Device not bound (code 4). Please bind to a Xiaomi account first")
            case .appVerifyFailed(let c): return L("AppVerify 失败（错误码 \(c)）", "AppVerify failed (code \(c))")
            case .unexpectedReply(let detail): return L("鉴权回包异常：\(detail)", "Unexpected auth reply: \(detail)")
            case .signatureMismatch: return L("设备签名校验失败：encrypt_key 不匹配", "Device signature mismatch: wrong encrypt_key")
            case .appConfirmFailed(let c): return L("AppConfirm 失败（错误码 \(c)）", "AppConfirm failed (code \(c))")
            case .confirmRejected: return L("设备拒绝了确认请求", "Device rejected confirmation")
            case .wearPacketError(let c): return L("WearPacket 协议错误（错误码 \(c)）", "WearPacket protocol error (code \(c))")
            }
        }
    }

    private let token: Data
    private let phoneModel: String
    private let sdkInt: Int
    private let deviceType: Int
    private let appCapability: UInt64?
    private let appRandom: Data
    public private(set) var keys: WearCrypto.Keys?

    /// - Parameters:
    ///   - deviceType: CompanionDevice.device_type 枚举（`0 = Android` 走 SPP；`1 = iOS` 走 BLE V2 并保持 BLE 长连接不断开）
    ///   - appCapability: 可选的 App 能力位掩码（字段 4，BLE V2 推荐 `0xFFFF_FFFF`）
    public init(
        token: Data,
        phoneModel: String = "Mac",
        sdkInt: Int = 34,
        deviceType: Int = 0,
        appCapability: UInt64? = nil,
        appRandom: Data? = nil
    ) {
        self.token = token
        self.phoneModel = phoneModel
        self.sdkInt = sdkInt
        self.deviceType = deviceType
        self.appCapability = appCapability
        if let appRandom, appRandom.count == 16 {
            self.appRandom = appRandom
        } else {
            var bytes = [UInt8](repeating: 0, count: 16)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
            self.appRandom = Data(bytes)
        }
    }

    public func appVerify() -> Data {
        account(id: 26) { w in
            w.message(30) { $0.bytes(1, appRandom) }
        }
    }

    public func onDeviceVerify(_ packet: Data) throws -> Data {
        let acc = try accountOf(packet)
        if let code = Proto.scalar(acc, 3) {
            if code == 4 { throw Error.deviceNotBound }
            throw Error.appVerifyFailed(code)
        }
        guard let verifyBytes = Proto.bytes(acc, 31) else {
            throw Error.unexpectedReply(L("缺少 DeviceVerify 字段 31", "Missing DeviceVerify field 31"))
        }
        let verify = try Proto.decode(verifyBytes)
        guard let deviceRandom = Proto.bytes(verify, 1),
              let deviceSign = Proto.bytes(verify, 2) else {
            throw Error.unexpectedReply(L("缺少 deviceRandom 或 deviceSign", "Missing deviceRandom or deviceSign"))
        }

        var derived = try WearCrypto.derive(token: token, appRandom: appRandom, deviceRandom: deviceRandom)
        var devPlusApp = Data(capacity: 32)
        devPlusApp.append(deviceRandom)
        devPlusApp.append(appRandom)
        let expected = WearCrypto.hmac(key: derived.deviceKey, input: devPlusApp)
        guard WearCrypto.constantTimeEquals(expected, deviceSign) else {
            derived.clear()
            throw Error.signatureMismatch
        }
        self.keys = derived

        var appPlusDev = Data(capacity: 32)
        appPlusDev.append(appRandom)
        appPlusDev.append(deviceRandom)
        let appSign = WearCrypto.hmac(key: derived.appKey, input: appPlusDev)

        let companion = Proto.encode { w in
            w.uint(1, deviceType) // 0 = Android (SPP), 1 = iOS (BLE V2 保持长连接)
            w.float(2, Float(sdkInt))
            w.string(3, phoneModel)
            if let cap = appCapability {
                w.uint(4, cap)
            }
        }
        var nonce = Data(capacity: 12)
        nonce.append(derived.appIv)
        nonce.append(Data(repeating: 0, count: 8))
        let encrypted = try WearCrypto.ccmEncrypt(key: derived.appKey, nonce: nonce, plaintext: companion)

        return account(id: 27) { w in
            w.message(32) { m in
                m.bytes(1, appSign)
                m.bytes(2, encrypted)
            }
        }
    }

    public func onDeviceConfirm(_ packet: Data) throws -> String {
        let acc = try accountOf(packet)
        if let code = Proto.scalar(acc, 3) {
            throw Error.appConfirmFailed(code)
        }
        guard let confirmBytes = Proto.bytes(acc, 33) else {
            throw Error.unexpectedReply(L("缺少 DeviceConfirm 字段 33", "Missing DeviceConfirm field 33"))
        }
        let confirm = try Proto.decode(confirmBytes)
        guard Proto.scalar(confirm, 1) == 1 else {
            throw Error.confirmRejected
        }
        let cap1 = Proto.scalar(confirm, 2).map(String.init) ?? "nil"
        let cap2 = Proto.scalar(confirm, 3).map(String.init) ?? "nil"
        let cap3 = Proto.scalar(confirm, 4).map(String.init) ?? "nil"
        return "cap=\(cap1) cap2=\(cap2) cap3=\(cap3)"
    }

    private func account(id: Int, _ block: (Proto.Writer) -> Void) -> Data {
        Proto.encode { w in
            w.uint(1, 1)
            w.uint(2, id)
            w.bytes(3, Proto.encode(block))
        }
    }

    private func accountOf(_ packet: Data) throws -> [Proto.Field] {
        let envelope = try Proto.decode(packet)
        if let err = Proto.scalar(envelope, 100), err != 0 {
            throw Error.wearPacketError(err)
        }
        guard let accBytes = Proto.bytes(envelope, 3) else {
            throw Error.unexpectedReply(L("缺少 Account 负载", "Missing Account payload"))
        }
        return try Proto.decode(accBytes)
    }
}
