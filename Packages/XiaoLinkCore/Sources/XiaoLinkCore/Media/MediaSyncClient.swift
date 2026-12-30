import CryptoKit
import Foundation

/// 眼镜本地 HTTP :8080 媒体同步客户端（对齐 Android xiaolink MediaSync.kt；绝不删除眼镜原文件）
public enum MediaSyncClient {
    public struct RemoteFile: Identifiable, Equatable, Sendable {
        public let identifier: String
        public let fileName: String
        public let url: String
        public let mimeType: String
        public let size: Int64
        public let md5: String
        public let fileAdded: Int64

        public var id: String { identifier.isEmpty ? url : identifier }

        /// 普通单文件可直接下载；zip/folder 包需要进一步列目录提取主文件
        public var isPlain: Bool {
            !mimeType.lowercased().hasSuffix("/zip") && !mimeType.lowercased().hasSuffix("/folder")
        }

        private var rawBaseName: String {
            fileName.isEmpty ? (url.split(separator: "/").last.map(String.init) ?? identifier) : fileName
        }

        /// 录音文件（双指长按或 App 触发，纯 Ogg Opus）
        public var isAudio: Bool {
            mimeType.lowercased() == "audio/ogg" || rawBaseName.lowercased().hasSuffix(".ogg")
        }

        public var isVideo: Bool {
            mimeType.lowercased().hasPrefix("video/") || rawBaseName.lowercased().hasSuffix(".mp4")
        }

        /// 对齐 DeviceMediaDataHandler.n：优先 fileName，否则取 URL 末段，音频确保 .ogg 后缀
        public var name: String {
            let base = rawBaseName
            if isAudio && !base.lowercased().hasSuffix(".ogg") {
                return "\(base).ogg"
            }
            return base
        }

        public init(
            identifier: String,
            fileName: String,
            url: String,
            mimeType: String,
            size: Int64,
            md5: String,
            fileAdded: Int64
        ) {
            self.identifier = identifier
            self.fileName = fileName
            self.url = url
            self.mimeType = mimeType
            self.size = size
            self.md5 = md5
            self.fileAdded = fileAdded
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case invalidURL(String)
        case httpError(Int)
        case invalidJSON
        case fileTooLarge(fileName: String, size: Int64)
        case sizeMismatch(fileName: String, expected: Int64, actual: Int64)
        case md5Mismatch(fileName: String, expected: String, actual: String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let s): return L("无效的同步地址：\(s)", "Invalid sync URL: \(s)")
            case .httpError(let code): return L("眼镜媒体服务返回 HTTP \(code)", "Glasses media server returned HTTP \(code)")
            case .invalidJSON: return L("无法解析眼镜媒体列表 JSON", "Failed to parse glasses media list JSON")
            case .fileTooLarge(let f, let sz):
                return L("文件 \(f) 超过单文件大小上限（\(sz) B）", "File \(f) exceeds maximum download size (\(sz) B)")
            case .sizeMismatch(let f, let exp, let act):
                return L("文件 \(f) 下载不完整（期望 \(exp) B，实际 \(act) B）", "Incomplete download for \(f) (expected \(exp) B, got \(act) B)")
            case .md5Mismatch(let f, let exp, let act):
                return L("文件 \(f) MD5 校验失败（期望 \(exp)，实际 \(act)）", "MD5 mismatch for \(f) (expected \(exp), got \(act))")
            }
        }
    }

    public static let maxDownloadBytes: Int64 = 4_294_967_296 // 4 GiB 上限

    /// 直连眼镜的会话：绕过系统 HTTP 代理，且不允许 iOS 因热点无外网而改走蜂窝
    public static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.allowsCellularAccess = false
        return URLSession(configuration: cfg)
    }()

    /// GET http://<ip>:8080/v1/filelists
    public static func listFiles(ip: String, port: Int = 8080, session: URLSession = directSession) async throws -> [RemoteFile] {
        let urlString = "http://\(ip):\(port)/v1/filelists"
        let data = try await fetchData(urlString, session: session)
        return try parseList(data)
    }

    /// GET http://<ip>:8080/v1/<folder.url>
    public static func listFolder(ip: String, folder: RemoteFile, port: Int = 8080, session: URLSession = directSession) async throws -> [RemoteFile] {
        let cleanPath = folder.url.hasPrefix("/") ? String(folder.url.dropFirst()) : folder.url
        let urlString = "http://\(ip):\(port)/v1/\(cleanPath)"
        let data = try await fetchData(urlString, session: session)
        return try parseList(data)
    }

    public static func parseList(_ data: Data) throws -> [RemoteFile] {
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw Error.invalidJSON
        }
        return arr.map { o in
            RemoteFile(
                identifier: (o["identifier"] as? String) ?? "",
                fileName: (o["fileName"] as? String) ?? "",
                url: (o["url"] as? String) ?? "",
                mimeType: (o["mimeType"] as? String) ?? "",
                size: (o["size"] as? NSNumber)?.int64Value ?? 0,
                md5: (o["md5sum"] as? String) ?? "",
                fileAdded: (o["fileAdded"] as? NSNumber)?.int64Value ?? 0
            )
        }
    }

    /// 从 folder 包中挑出可保存主文件：video/folder -> .mp4；image/folder -> ev0_ .heic/.jpg
    public static func pickFromFolder(_ folder: RemoteFile, children: [RemoteFile]) -> (file: RemoteFile, saveName: String)? {
        func extOf(_ f: RemoteFile) -> String {
            (f.url as NSString).pathExtension.lowercased()
        }
        if folder.mimeType.lowercased().hasPrefix("video") {
            guard let mp4 = children.first(where: { extOf($0) == "mp4" }) else { return nil }
            let outName = folder.name.lowercased().hasSuffix(".mp4") ? folder.name : "\(folder.name).mp4"
            return (mp4, outName)
        } else {
            let frames = children
                .filter { ["heic", "jpg", "jpeg"].contains(extOf($0)) }
                .sorted { $0.url < $1.url }
            guard let chosen = frames.first(where: { $0.url.contains("ev0_") }) ?? frames.first else { return nil }
            let ext = extOf(chosen)
            let outName = folder.name.lowercased().hasSuffix(".\(ext)") ? folder.name : "\(folder.name).\(ext)"
            return (chosen, outName)
        }
    }

    /// 流式下载到临时文件并做 MD5 / 长度校验，通过后原子落盘到 destURL；绝不发 DELETE 删除眼镜原件
    public static func download(
        ip: String,
        file: RemoteFile,
        destURL: URL,
        port: Int = 8080,
        session: URLSession = directSession,
        maxBytes: Int64 = maxDownloadBytes,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        if file.size > maxBytes {
            throw Error.fileTooLarge(fileName: file.name, size: file.size)
        }
        let cleanPath = file.url.hasPrefix("/") ? String(file.url.dropFirst()) : file.url
        let urlString = "http://\(ip):\(port)/v1/files/\(cleanPath)"
        guard let url = URL(string: urlString) else { throw Error.invalidURL(urlString) }

        try await withTransientNetworkRetry {
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            let (bytes, response) = try await session.bytes(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw Error.httpError(http.statusCode)
            }
            let headerExpectedLength = (response as? HTTPURLResponse)?.expectedContentLength ?? -1
            if headerExpectedLength > maxBytes {
                throw Error.fileTooLarge(fileName: file.name, size: headerExpectedLength)
            }

            let dir = destURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmpURL = dir.appendingPathComponent(".dl_\(UUID().uuidString)_\(destURL.lastPathComponent)")
            FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmpURL)

            var hasher = Insecure.MD5()
            var total: Int64 = 0
            var chunk = Data()
            chunk.reserveCapacity(65_536)

            do {
                for try await byte in bytes {
                    try Task.checkCancellation()
                    chunk.append(byte)
                    if chunk.count >= 65_536 {
                        total += Int64(chunk.count)
                        if total > maxBytes {
                            throw Error.fileTooLarge(fileName: file.name, size: total)
                        }
                        try handle.write(contentsOf: chunk)
                        hasher.update(data: chunk)
                        chunk.removeAll(keepingCapacity: true)
                        onProgress?(total)
                    }
                }
                if !chunk.isEmpty {
                    total += Int64(chunk.count)
                    if total > maxBytes {
                        throw Error.fileTooLarge(fileName: file.name, size: total)
                    }
                    try handle.write(contentsOf: chunk)
                    hasher.update(data: chunk)
                    onProgress?(total)
                }
                try handle.close()

                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                if !file.md5.isEmpty {
                    if file.md5.caseInsensitiveCompare(digest) != .orderedSame {
                        throw Error.md5Mismatch(fileName: file.name, expected: file.md5, actual: digest)
                    }
                } else {
                    // 无 md5sum 时必须核对已知长度，防止截断残缺文件落盘后被 exists() 永久跳过
                    let expectedSize = file.size > 0 ? file.size : (headerExpectedLength > 0 ? headerExpectedLength : 0)
                    if expectedSize > 0 && total != expectedSize {
                        throw Error.sizeMismatch(fileName: file.name, expected: expectedSize, actual: total)
                    }
                }

                if FileManager.default.fileExists(atPath: destURL.path) {
                    try FileManager.default.removeItem(at: destURL)
                }
                try FileManager.default.moveItem(at: tmpURL, to: destURL)
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: tmpURL)
                throw error
            }
        }
    }

    private static func fetchData(_ urlString: String, session: URLSession) async throws -> Data {
        guard let url = URL(string: urlString) else { throw Error.invalidURL(urlString) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let (data, response): (Data, URLResponse) = try await withTransientNetworkRetry {
            try await session.data(for: req)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw Error.httpError(http.statusCode)
        }
        return data
    }

    /// iOS 刚加入无外网的眼镜热点时，系统网络路径探测可能触发短暂的 notConnectedToInternet 抖动，短退避重试即可恢复
    private static func withTransientNetworkRetry<T>(
        maxRetries: Int = 2,
        operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                if error is CancellationError { throw error }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
                guard attempt < maxRetries, isTransientNetworkError(error) else { throw error }
                attempt += 1
                try await Task.sleep(for: .milliseconds(attempt == 1 ? 600 : 1200))
            }
        }
    }

    private static func isTransientNetworkError(_ error: Swift.Error) -> Bool {
        guard let urlErr = error as? URLError else { return false }
        switch urlErr.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dataNotAllowed:
            return true
        default:
            return false
        }
    }
}

/// 本地已同步的媒体条目（照片、视频、录音）
public struct LocalMediaItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case photo
        case video
        case audio
    }

    public let id: String
    public let url: URL
    public let fileName: String
    public let kind: Kind
    public let fileSize: Int64
    public let createdAt: Date

    public init(url: URL, fileName: String, kind: Kind, fileSize: Int64, createdAt: Date) {
        self.id = url.path
        self.url = url
        self.fileName = fileName
        self.kind = kind
        self.fileSize = fileSize
        self.createdAt = createdAt
    }
}

/// 管理本地媒体目录与缩略图缓存目录（macOS 默认 ~/Pictures/MiGlassMod，iOS 默认 Documents/MiGlassMedia）
public final class LocalMediaStore: @unchecked Sendable {
    public let mediaDirectory: URL
    public let thumbnailDirectory: URL

    public init(baseDirectory: URL? = nil) {
        let fm = FileManager.default
        if let baseDirectory {
            self.mediaDirectory = baseDirectory.appendingPathComponent("Media", isDirectory: true)
            self.thumbnailDirectory = baseDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
        } else {
            #if os(macOS)
            let pictures = fm.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
            self.mediaDirectory = pictures.appendingPathComponent("MiGlassMod", isDirectory: true)
            #else
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.mediaDirectory = docs.appendingPathComponent("MiGlassMedia", isDirectory: true)
            #endif
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
            self.thumbnailDirectory = caches.appendingPathComponent("MiGlassMod/Thumbnails", isDirectory: true)
        }
        try? fm.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        cleanupStaleTempFiles()
    }

    /// 清理上次进程异常退出残留的 `.dl_*` 临时下载文件
    public func cleanupStaleTempFiles() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: mediaDirectory.path) else { return }
        for name in names where name.hasPrefix(".dl_") {
            try? fm.removeItem(at: mediaDirectory.appendingPathComponent(name))
        }
    }

    /// 保留合法 Unicode 字符（避免中文文件名碰撞），同时彻底拒绝路径分隔符、控制字符与 `.`/`..` 路径穿越
    public func safeFileName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)
        let cleaned = trimmed.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.hasPrefix(".") {
            return "media_\(Int(Date().timeIntervalSince1970))_\(abs(raw.hashValue) % 100_000)"
        }
        return cleaned
    }

    public func mediaURL(for name: String) -> URL {
        mediaDirectory.appendingPathComponent(safeFileName(name))
    }

    public func exists(name: String) -> Bool {
        FileManager.default.fileExists(atPath: mediaURL(for: name).path)
    }

    public func thumbnailURL(for id: String) -> URL {
        let safe = safeFileName(id)
        let name = safe.lowercased().hasSuffix(".jpg") ? safe : "\(safe).jpg"
        return thumbnailDirectory.appendingPathComponent(name)
    }

    public func hasThumbnail(for id: String) -> Bool {
        FileManager.default.fileExists(atPath: thumbnailURL(for: id).path)
    }

    public func saveThumbnail(id: String, data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        let dest = thumbnailURL(for: id)
        try data.write(to: dest, options: .atomic)
        return dest
    }

    public func setCreationDate(_ timestampSeconds: Int64, for url: URL) {
        guard timestampSeconds > 1_500_000_000 else { return }
        let seconds = timestampSeconds > 10_000_000_000 ? Double(timestampSeconds) / 1000.0 : Double(timestampSeconds)
        let date = Date(timeIntervalSince1970: seconds)
        try? FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
    }

    public func listLocalMedia() -> [LocalMediaItem] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: mediaDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls.compactMap { url -> LocalMediaItem? in
            guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { return nil }
            let ext = url.pathExtension.lowercased()
            let kind: LocalMediaItem.Kind
            if ["jpg", "jpeg", "heic", "png"].contains(ext) {
                kind = .photo
            } else if ["mp4", "mov"].contains(ext) {
                kind = .video
            } else if ["ogg", "m4a", "wav", "opus"].contains(ext) {
                kind = .audio
            } else {
                return nil
            }
            let size = Int64(vals.fileSize ?? 0)
            let date = vals.contentModificationDate ?? vals.creationDate ?? Date.distantPast
            return LocalMediaItem(url: url, fileName: url.lastPathComponent, kind: kind, fileSize: size, createdAt: date)
        }
        .sorted { $0.createdAt > $1.createdAt }
    }
}
