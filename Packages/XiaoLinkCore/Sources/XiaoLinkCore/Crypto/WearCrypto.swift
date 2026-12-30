import CommonCrypto
import CryptoKit
import Foundation

/// WearAuthV2 / SecurityUtil 密码原语（对齐 Android xiaolink WearCrypto.kt）
public enum WearCrypto {
    public struct Keys: Sendable {
        public var deviceKey: Data
        public var appKey: Data
        public var deviceIv: Data
        public var appIv: Data

        public init(deviceKey: Data, appKey: Data, deviceIv: Data, appIv: Data) {
            self.deviceKey = deviceKey
            self.appKey = appKey
            self.deviceIv = deviceIv
            self.appIv = appIv
        }

        public mutating func clear() {
            if !deviceKey.isEmpty { deviceKey.resetBytes(in: 0..<deviceKey.count) }
            if !appKey.isEmpty { appKey.resetBytes(in: 0..<appKey.count) }
            if !deviceIv.isEmpty { deviceIv.resetBytes(in: 0..<deviceIv.count) }
            if !appIv.isEmpty { appIv.resetBytes(in: 0..<appIv.count) }
            deviceKey.removeAll(keepingCapacity: false)
            appKey.removeAll(keepingCapacity: false)
            deviceIv.removeAll(keepingCapacity: false)
            appIv.removeAll(keepingCapacity: false)
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case invalidInput(String)
        case cryptoFailure(Int32)
        case authTagMismatch

        public var errorDescription: String? {
            switch self {
            case .invalidInput(let msg): return L("加密输入参数无效：\(msg)", "Invalid crypto input: \(msg)")
            case .cryptoFailure(let status): return L("底层加密调用失败（status=\(status)）", "Crypto operation failed (status=\(status))")
            case .authTagMismatch: return L("AES-CCM 认证标签校验失败", "AES-CCM authentication tag mismatch")
            }
        }
    }

    public static func hmac(key: Data, input: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: input, using: symKey)
        return Data(mac)
    }

    public static func hkdf(ikm: Data, salt: Data, info: Data, length: Int) throws -> Data {
        guard (1...8160).contains(length) else {
            throw Error.invalidInput("HKDF length out of range")
        }
        let prk = hmac(key: salt, input: ikm)
        var previous = Data()
        var output = Data(capacity: length)
        var counter: UInt8 = 1
        while output.count < length {
            var blockInput = Data()
            blockInput.append(previous)
            blockInput.append(info)
            blockInput.append(counter)
            previous = hmac(key: prk, input: blockInput)
            output.append(previous)
            counter &+= 1
        }
        return output.prefix(length)
    }

    public static func derive(token: Data, appRandom: Data, deviceRandom: Data) throws -> Keys {
        guard !token.isEmpty, appRandom.count == 16, deviceRandom.count == 16 else {
            throw Error.invalidInput("token/random size invalid")
        }
        var salt = Data(capacity: 32)
        salt.append(appRandom)
        salt.append(deviceRandom)
        let material = try hkdf(ikm: token, salt: salt, info: Data("miwear-auth".utf8), length: 64)
        return Keys(
            deviceKey: Data(material[0..<16]),
            appKey: Data(material[16..<32]),
            deviceIv: Data(material[32..<36]),
            appIv: Data(material[36..<40])
        )
    }

    /// AES-CCM with 4-byte authentication tag (RFC 3610, mac = 32 bits).
    public static func ccmEncrypt(key: Data, nonce: Data, plaintext: Data, aad: Data = Data()) throws -> Data {
        guard (7...13).contains(nonce.count), aad.count < 0xFF00 else {
            throw Error.invalidInput("nonce or aad length invalid")
        }
        let q = 15 - nonce.count
        guard q >= 4 || plaintext.count < (1 << (8 * q)) else {
            throw Error.invalidInput("plaintext too large for q=\(q)")
        }

        func aesBlock(_ block16: Data) throws -> Data {
            try aesEcbEncryptBlock(key: key, block: block16)
        }

        func absorb(mac initial: Data, data: Data) throws -> Data {
            var m = [UInt8](initial)
            let raw = [UInt8](data)
            var offset = 0
            while offset < raw.count {
                var block = [UInt8](repeating: 0, count: 16)
                let n = min(16, raw.count - offset)
                for i in 0..<n { block[i] = raw[offset + i] }
                for i in 0..<16 { block[i] ^= m[i] }
                m = [UInt8](try aesBlock(Data(block)))
                offset += 16
            }
            return Data(m)
        }

        let flags: UInt8 = (aad.isEmpty ? 0 : 0x40) | UInt8(((4 - 2) / 2) << 3) | UInt8(q - 1)
        var b0 = Data([flags])
        b0.append(nonce)
        b0.append(lengthBytes(plaintext.count, size: q))
        var mac = try aesBlock(b0)

        if !aad.isEmpty {
            var aadBlock = lengthBytes(aad.count, size: 2)
            aadBlock.append(aad)
            mac = try absorb(mac: mac, data: aadBlock)
        }
        if !plaintext.isEmpty {
            mac = try absorb(mac: mac, data: plaintext)
        }

        func keystream(index: Int) throws -> [UInt8] {
            var ctr = Data([UInt8(q - 1)])
            ctr.append(nonce)
            ctr.append(lengthBytes(index, size: q))
            return [UInt8](try aesBlock(ctr))
        }

        let plainBytes = [UInt8](plaintext)
        var cipherBytes = [UInt8](repeating: 0, count: plainBytes.count)
        var offset = 0
        while offset < plainBytes.count {
            let s = try keystream(index: offset / 16 + 1)
            let n = min(16, plainBytes.count - offset)
            for i in 0..<n {
                cipherBytes[offset + i] = plainBytes[offset + i] ^ s[i]
            }
            offset += 16
        }

        let s0 = try keystream(index: 0)
        let macBytes = [UInt8](mac)
        var tag = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 {
            tag[i] = macBytes[i] ^ s0[i]
        }

        var out = Data(cipherBytes)
        out.append(contentsOf: tag)
        return out
    }

    public static func ccmDecrypt(key: Data, nonce: Data, ciphertext: Data, aad: Data = Data()) throws -> Data {
        guard (7...13).contains(nonce.count), ciphertext.count >= 4 else {
            throw Error.invalidInput("invalid ccm ciphertext")
        }
        let q = 15 - nonce.count
        let plainCount = ciphertext.count - 4
        let cipherBytes = [UInt8](ciphertext)
        var plainBytes = [UInt8](repeating: 0, count: plainCount)

        var offset = 0
        while offset < plainCount {
            var ctr = Data([UInt8(q - 1)])
            ctr.append(nonce)
            ctr.append(lengthBytes(offset / 16 + 1, size: q))
            let s = [UInt8](try aesEcbEncryptBlock(key: key, block: ctr))
            let n = min(16, plainCount - offset)
            for i in 0..<n {
                plainBytes[offset + i] = cipherBytes[offset + i] ^ s[i]
            }
            offset += 16
        }

        let plain = Data(plainBytes)
        let expected = try ccmEncrypt(key: key, nonce: nonce, plaintext: plain, aad: aad)
        guard constantTimeEquals(expected, ciphertext) else {
            throw Error.authTagMismatch
        }
        return plain
    }

    /// V2 使用 AES-CTR，IV 等于方向密钥本身且每条消息重置（受小米 O95 固件协议约束，与 Android AESCrypt 一致，仅作协议兼容而非独立安全通道）
    public static func ctr(key: Data, data: Data) throws -> Data {
        guard key.count == 16 || key.count == 24 || key.count == 32 else {
            throw Error.invalidInput("AES-CTR key length must be 16/24/32")
        }
        if data.isEmpty { return Data() }

        var cryptorRef: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            CCCryptorCreateWithMode(
                CCOperation(kCCEncrypt),
                CCMode(kCCModeCTR),
                CCAlgorithm(kCCAlgorithmAES),
                CCPadding(ccNoPadding),
                keyPtr.baseAddress,
                keyPtr.baseAddress,
                key.count,
                nil,
                0,
                0,
                CCModeOptions(kCCModeOptionCTR_BE),
                &cryptorRef
            )
        }
        guard createStatus == kCCSuccess, let cryptor = cryptorRef else {
            throw Error.cryptoFailure(createStatus)
        }
        defer { CCCryptorRelease(cryptor) }

        var out = Data(count: data.count)
        var outMoved = 0
        let updateStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    data.count,
                    outPtr.baseAddress,
                    data.count,
                    &outMoved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            throw Error.cryptoFailure(updateStatus)
        }
        return out.prefix(outMoved)
    }

    public static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }

    private static func aesEcbEncryptBlock(key: Data, block: Data) throws -> Data {
        guard block.count == 16 else { throw Error.invalidInput("AES block must be 16 bytes") }
        var out = Data(count: 16)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            block.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress,
                        key.count,
                        nil,
                        inPtr.baseAddress,
                        block.count,
                        outPtr.baseAddress,
                        16,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess, moved == 16 else {
            throw Error.cryptoFailure(status)
        }
        return out
    }

    private static func lengthBytes(_ value: Int, size: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        let u = UInt64(value)
        for i in 0..<size {
            bytes[i] = UInt8((u >> (8 * (size - 1 - i))) & 0xFF)
        }
        return Data(bytes)
    }
}
