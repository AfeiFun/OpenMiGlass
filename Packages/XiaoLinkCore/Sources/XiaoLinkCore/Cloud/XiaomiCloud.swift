import CryptoKit
import Foundation
import Security

/// 小米云登录与眼镜 encrypt_key 拉取（对齐 Android xiaolink XiaomiCloud.kt）
public final class XiaomiCloud {
    public struct Auth: Sendable, Codable {
        public let userId: String
        public let cUserId: String
        public let ssecurity: String
        public let serviceToken: String
    }

    public struct Device: Identifiable, Sendable, Equatable {
        public let model: String
        public let name: String
        public let did: String
        public let mac: String
        public let encryptKey: String
        public var id: String { did.isEmpty ? mac : did }
    }

    public enum LoginResult: Sendable {
        case done(Auth)
        case needsCode(email: Bool, sms: Bool)
    }

    public enum Error: Swift.Error, LocalizedError {
        case message(String)
        public var errorDescription: String? {
            if case .message(let m) = self { return m }
            return nil
        }
    }

    public static let sid = "health-glasses"
    public static let host = "https://hlth.io.mi.com"
    public static let deviceListPath = "/glasses/source/get_source_list"
    /// 小米官方眼镜客户端公共常量（非用户私有密钥，与 Android xiaolink 一致）
    public static let authKey = "rwelJuWBFJxmbMKD"
    private static let accountHost = "https://account.xiaomi.com"
    private static let cookieSecretAccount = "xiaomi_cloud_cookies_v2"
    private static let persistedCookieNames: Set<String> = ["passToken", "userId", "cUserId", "serviceToken"]

    private let defaults: UserDefaults
    private let secretStore: SecretStore
    private let deviceId: String
    private let cookieStorage: HTTPCookieStorage
    private let session: URLSession
    private var twoFactorContext: String?

    public init(defaults: UserDefaults = .standard, secretStore: SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secretStore = secretStore
        if let saved = defaults.string(forKey: "cloud_device_id"), saved.count == 16 {
            self.deviceId = saved
        } else {
            let chars = Array("ABCDEF0123456789")
            let generated = String((0..<16).map { _ in chars.randomElement()! })
            defaults.set(generated, forKey: "cloud_device_id")
            self.deviceId = generated
        }

        // 必须使用 URLSessionConfiguration.ephemeral 自带的 httpCookieStorage（独立 HTTPCookieStorage() 实例不会保存任何 Cookie）
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        cfg.timeoutIntervalForRequest = 30
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Android-7.1.1-1.0.0-ONEPLUS A3010-136-\(deviceId) APP/xiaomi.smarthome APPV/62830",
        ]
        let storage = cfg.httpCookieStorage ?? HTTPCookieStorage.shared
        storage.cookieAcceptPolicy = .always
        self.cookieStorage = storage
        self.session = URLSession(configuration: cfg)
        restoreCookies()
    }

    public var savedUserId: String? {
        let uid = cookieValue("userId")
        let passToken = cookieValue("passToken")
        guard !uid.isEmpty, !passToken.isEmpty else { return nil }
        return uid
    }

    public func login(user: String, password: String) async throws -> LoginResult {
        let r = try await serviceLogin()
        if let ssec = r["ssecurity"] as? String, !ssec.isEmpty,
           let loc = r["location"] as? String, !loc.isEmpty {
            return .done(try await finish(r))
        }
        guard !user.trimmingCharacters(in: .whitespaces).isEmpty, !password.isEmpty else {
            throw Error.message(L("登录态已过期，请输入小米账号和密码", "Session expired. Please enter Xiaomi account and password"))
        }
        let hash = Insecure.MD5.hash(data: Data(password.utf8)).map { String(format: "%02X", $0) }.joined()
        let form: [String: String] = [
            "sid": Self.sid,
            "hash": hash,
            "callback": r["callback"] as? String ?? "",
            "qs": r["qs"] as? String ?? "",
            "_sign": r["_sign"] as? String ?? "",
            "user": user.trimmingCharacters(in: .whitespaces),
            "_json": "true",
        ]
        let r2 = try await parseJSON(postForm(url: URL(string: "\(Self.accountHost)/pass/serviceLoginAuth2")!, fields: form))
        if let notif = r2["notificationUrl"] as? String, !notif.isEmpty {
            return try await startTwoFactor(notificationUrl: notif)
        }
        guard r2["ssecurity"] is String else {
            throw Error.message(L("登录失败：\(Self.safeSummary(r2))", "Login failed: \(Self.safeSummary(r2))"))
        }
        return .done(try await finish(r2))
    }

    public func sendCode(email: Bool) async throws {
        guard let context = twoFactorContext else { throw Error.message(L("当前没有待完成的二次验证", "No pending two-factor verification")) }
        let kind = email ? "Email" : "Phone"
        let url = identityURL(path: "/identity/auth/send\(kind)Ticket", context: context)
        let form: [String: String] = [
            "retry": "0",
            "icode": "",
            "_json": "true",
            "ick": cookieValue("identity_session"),
        ]
        let sent = try await parseJSON(postForm(url: url, fields: form))
        if let code = sent["code"] as? Int, code != 0 {
            throw Error.message(L("发送验证码失败：\(Self.safeSummary(sent))", "Failed to send verification code: \(Self.safeSummary(sent))"))
        }
    }

    public func verifyCode(email: Bool, code: String) async throws -> Auth {
        guard let context = twoFactorContext else { throw Error.message(L("当前没有待完成的二次验证", "No pending two-factor verification")) }
        let kind = email ? "Email" : "Phone"
        let flag = email ? "8" : "4"
        var comps = URLComponents(url: identityURL(path: "/identity/auth/verify\(kind)", context: context), resolvingAgainstBaseURL: false)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "_flag", value: flag),
            URLQueryItem(name: "_json", value: "true"),
        ]
        let form: [String: String] = [
            "_flag": flag,
            "ticket": code.trimmingCharacters(in: .whitespacesAndNewlines),
            "trust": "true",
            "_json": "true",
            "ick": cookieValue("identity_session"),
        ]
        let verified = try await parseJSON(postForm(url: comps.url!, fields: form))
        guard (verified["code"] as? Int) == 0,
              let locStr = verified["location"] as? String,
              let locUrl = URL(string: locStr) else {
            throw Error.message(L("验证码校验失败：\(Self.safeSummary(verified))", "Verification code failed: \(Self.safeSummary(verified))"))
        }
        _ = try await get(url: locUrl)
        twoFactorContext = nil
        let r = try await serviceLogin()
        guard r["ssecurity"] is String else {
            throw Error.message(L("验证后登录失败：\(Self.safeSummary(r))", "Post-verification login failed: \(Self.safeSummary(r))"))
        }
        return try await finish(r)
    }

    public func fetchDevices(auth: Auth) async throws -> [Device] {
        let res = try await callSigned(auth: auth, path: Self.deviceListPath, data: #"{"model":"","page_size":100,"status":1}"#)
        if let code = res["code"] as? Int, code != 0 {
            throw Error.message(L("拉取设备列表失败：\(Self.safeSummary(res))", "Failed to fetch device list: \(Self.safeSummary(res))"))
        }
        let container = (res["result"] as? [String: Any]) ?? (res["data"] as? [String: Any])
        guard let list = container?["list"] as? [[String: Any]] else { return [] }
        return list.map { d in
            let detail = d["detail"] as? [String: Any] ?? [:]
            return Device(
                model: d["model"] as? String ?? "",
                name: d["name"] as? String ?? "",
                did: d["sid"] as? String ?? "",
                mac: detail["mac"] as? String ?? "",
                encryptKey: detail["encrypt_key"] as? String ?? ""
            )
        }
    }

    public func logout() {
        twoFactorContext = nil
        cookieStorage.cookies?.forEach { cookieStorage.deleteCookie($0) }
        defaults.removeObject(forKey: "cloud_cookies")
        secretStore.delete(account: Self.cookieSecretAccount)
        restoreCookies()
    }

    // MARK: - Private

    private func serviceLogin() async throws -> [String: Any] {
        var comps = URLComponents(string: "\(Self.accountHost)/pass/serviceLogin")!
        comps.queryItems = [
            URLQueryItem(name: "sid", value: Self.sid),
            URLQueryItem(name: "_json", value: "true"),
        ]
        return try await parseJSON(get(url: comps.url!))
    }

    private func startTwoFactor(notificationUrl: String) async throws -> LoginResult {
        guard let url = URL(string: notificationUrl),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Error.message(L("无效的二次验证地址", "Invalid 2FA notification URL"))
        }
        let context = comps.queryItems?.first(where: { $0.name == "context" })?.value ?? ""
        _ = try await get(url: url)
        twoFactorContext = context

        var listComps = URLComponents(string: "\(Self.accountHost)/identity/list")!
        listComps.queryItems = [
            URLQueryItem(name: "sid", value: Self.sid),
            URLQueryItem(name: "supportedMask", value: "0"),
            URLQueryItem(name: "context", value: context),
        ]
        let options = try await parseJSON(get(url: listComps.url!))
        var methods: [Int] = []
        if let arr = options["options"] as? [Int] {
            methods = arr
        } else if let flag = options["flag"] as? Int, flag != 0 {
            methods = [flag]
        }
        return .needsCode(email: methods.contains(8), sms: methods.contains(4) || !methods.contains(8))
    }

    private func finish(_ r: [String: Any]) async throws -> Auth {
        guard let locStr = r["location"] as? String, let locUrl = URL(string: locStr),
              let ssecurity = r["ssecurity"] as? String else {
            throw Error.message(L("登录响应缺少必要字段", "Missing required fields in login response"))
        }
        _ = try await get(url: locUrl)
        let serviceToken = cookieValue("serviceToken")
        guard !serviceToken.isEmpty else {
            throw Error.message(L("未能从重定向 Cookie 中获取到 serviceToken", "Could not obtain serviceToken from redirect cookies"))
        }
        saveCookies()
        let userId = "\(r["userId"] ?? "")"
        let cUserId = r["cUserId"] as? String ?? ""
        return Auth(userId: userId, cUserId: cUserId, ssecurity: ssecurity, serviceToken: serviceToken)
    }

    private func identityURL(path: String, context: String) -> URL {
        var comps = URLComponents(string: "\(Self.accountHost)\(path)")!
        comps.queryItems = [
            URLQueryItem(name: "_dc", value: String(Int64(Date().timeIntervalSince1970 * 1000))),
            URLQueryItem(name: "sid", value: Self.sid),
            URLQueryItem(name: "context", value: context),
            URLQueryItem(name: "mask", value: "0"),
            URLQueryItem(name: "_locale", value: "zh_CN"),
        ]
        return comps.url!
    }

    private func callSigned(auth: Auth, path: String, data: String) async throws -> [String: Any] {
        var nonce = [UInt8](repeating: 0, count: 8)
        let rngStatus = SecRandomCopyBytes(kSecRandomDefault, 8, &nonce)
        guard rngStatus == errSecSuccess else {
            throw Error.message(L("安全随机数生成失败（status=\(rngStatus)）", "Secure random generation failed (status=\(rngStatus))"))
        }
        let minutes = Int32(Int64(Date().timeIntervalSince1970 * 1000) / 60_000)
        var nonceRaw = Data(nonce)
        nonceRaw.append(contentsOf: [
            UInt8((minutes >> 24) & 0xFF),
            UInt8((minutes >> 16) & 0xFF),
            UInt8((minutes >> 8) & 0xFF),
            UInt8(minutes & 0xFF),
        ])
        guard let ssecData = Data(base64Encoded: auth.ssecurity) else {
            throw Error.message(L("ssecurity Base64 解码失败", "Failed to Base64-decode ssecurity"))
        }
        var nonceInput = ssecData
        nonceInput.append(nonceRaw)
        let signedNonce = Data(SHA256.hash(data: nonceInput))
        let signedNonceB64 = signedNonce.base64EncodedString()

        var params: [String: String] = ["data": data]
        params["rc4_hash__"] = Self.sha1Sig(method: "POST", path: path, params: params, signedNonce: signedNonceB64).base64EncodedString()

        let rc4 = Rc4(key: signedNonce)
        var enc: [String: String] = [:]
        for k in params.keys.sorted() {
            enc[k] = rc4.crypt(Data(params[k]!.utf8)).base64EncodedString()
        }
        enc["signature"] = Self.sha1Sig(method: "POST", path: path, params: enc, signedNonce: signedNonceB64).base64EncodedString()
        enc["_nonce"] = nonceRaw.base64EncodedString()

        var req = URLRequest(url: URL(string: Self.host + path)!)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(
            "serviceToken=\(auth.serviceToken); userId=\(auth.userId); cUserId=\(auth.cUserId); auth_key=\(Self.authKey); locale=zh_CN",
            forHTTPHeaderField: "Cookie"
        )
        req.httpBody = formEncode(enc)

        let (respData, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let bodyStr = String(data: respData, encoding: .utf8) ?? ""
        guard let cipherData = Data(base64Encoded: bodyStr.trimmingCharacters(in: .whitespacesAndNewlines)),
              let json = try? JSONSerialization.jsonObject(with: Rc4(key: signedNonce).crypt(cipherData)) as? [String: Any] else {
            throw Error.message(L("\(path) HTTP \(status) 响应解密失败", "\(path) HTTP \(status) response decryption failed"))
        }
        return json
    }

    private func get(url: URL) async throws -> (Data, URLResponse) {
        try await session.data(from: url)
    }

    private func postForm(url: URL, fields: [String: String]) async throws -> (Data, URLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode(fields)
        return try await session.data(for: req)
    }

    private func formEncode(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?;")
        let body = fields.keys.sorted().map { k -> String in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = (fields[k] ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private func parseJSON(_ response: (Data, URLResponse)) throws -> [String: Any] {
        let raw = (String(data: response.0, encoding: .utf8) ?? "").replacingOccurrences(of: "&&&START&&&", with: "")
        guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            let code = (response.1 as? HTTPURLResponse)?.statusCode ?? -1
            throw Error.message(L("响应格式异常（HTTP \(code)）", "Unexpected response format (HTTP \(code))"))
        }
        return obj
    }

    /// 脱敏提取接口错误摘要，避免把含 token/location/encrypt_key 的原始字典拼进错误信息
    private static func safeSummary(_ dict: [String: Any]) -> String {
        let code = dict["code"].map { "\($0)" } ?? "?"
        let desc = (dict["desc"] as? String) ?? (dict["message"] as? String) ?? (dict["description"] as? String) ?? ""
        return desc.isEmpty ? "code=\(code)" : "code=\(code) (\(desc))"
    }

    private func cookieValue(_ name: String) -> String {
        cookieStorage.cookies?.last(where: { $0.name == name })?.value ?? ""
    }

    private struct StoredCookie: Codable {
        let name: String
        let value: String
        let domain: String
    }

    private static func isXiaomiDomain(_ domain: String) -> Bool {
        let lower = domain.lowercased()
        return lower == "xiaomi.com" || lower.hasSuffix(".xiaomi.com")
    }

    private func restoreCookies() {
        // 迁移并清理旧版本遗留在 UserDefaults 中的明文 Cookie（仅当写入 Keychain 成功才删除）
        if let legacy = defaults.dictionary(forKey: "cloud_cookies") as? [String: String] {
            let migrated = legacy.compactMap { (k, v) -> StoredCookie? in
                guard Self.persistedCookieNames.contains(k) else { return nil }
                return StoredCookie(name: k, value: v, domain: ".xiaomi.com")
            }
            if migrated.isEmpty {
                defaults.removeObject(forKey: "cloud_cookies")
            } else if let data = try? JSONEncoder().encode(migrated),
                      let json = String(data: data, encoding: .utf8),
                      secretStore.save(json, account: Self.cookieSecretAccount) {
                defaults.removeObject(forKey: "cloud_cookies")
            }
        }

        var items: [StoredCookie] = []
        if let raw = secretStore.load(account: Self.cookieSecretAccount),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([StoredCookie].self, from: data) {
            items = decoded.filter { Self.isXiaomiDomain($0.domain) && Self.persistedCookieNames.contains($0.name) }
        }
        items.append(StoredCookie(name: "sdkVersion", value: "accountsdk-18.8.15", domain: ".xiaomi.com"))
        items.append(StoredCookie(name: "deviceId", value: deviceId, domain: ".xiaomi.com"))

        for item in items {
            if let c = HTTPCookie(properties: [
                .name: item.name,
                .value: item.value,
                .domain: item.domain,
                .path: "/",
                .secure: "TRUE",
            ]) {
                cookieStorage.setCookie(c)
            }
        }
    }

    private func saveCookies() {
        var persisted: [StoredCookie] = []
        for c in cookieStorage.cookies ?? []
        where Self.isXiaomiDomain(c.domain) && Self.persistedCookieNames.contains(c.name) {
            persisted.append(StoredCookie(name: c.name, value: c.value, domain: c.domain))
        }
        if let data = try? JSONEncoder().encode(persisted),
           let json = String(data: data, encoding: .utf8) {
            secretStore.save(json, account: Self.cookieSecretAccount)
        }
    }

    public static func sha1Sig(method: String, path: String, params: [String: String], signedNonce: String) -> Data {
        var parts = [method.uppercased(), path]
        for k in params.keys.sorted() {
            parts.append("\(k)=\(params[k]!)")
        }
        parts.append(signedNonce)
        return Data(Insecure.SHA1.hash(data: Data(parts.joined(separator: "&").utf8)))
    }

    /// RC4-drop1024（对齐小米 CloudUtil）
    public final class Rc4 {
        private var s = Array(0..<256)
        private var i = 0
        private var j = 0

        public init(key: Data) {
            let k = [UInt8](key)
            var x = 0
            for n in 0..<256 {
                x = (x + s[n] + Int(k[n % k.count])) & 0xFF
                s.swapAt(n, x)
            }
            _ = crypt(Data(repeating: 0, count: 1024))
        }

        public func crypt(_ data: Data) -> Data {
            var out = [UInt8](repeating: 0, count: data.count)
            let input = [UInt8](data)
            for n in 0..<input.count {
                i = (i + 1) & 0xFF
                j = (j + s[i]) & 0xFF
                s.swapAt(i, j)
                out[n] = input[n] ^ UInt8(s[(s[i] + s[j]) & 0xFF])
            }
            return Data(out)
        }
    }
}
