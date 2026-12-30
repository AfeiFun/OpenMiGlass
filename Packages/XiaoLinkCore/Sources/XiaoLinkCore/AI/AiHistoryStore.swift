import Foundation

/// AI 语音与识图对话历史持久化（JSON + JPEG，存入 Application Support；后台串行写入且不覆盖损坏的旧历史）
public final class AiHistoryStore: @unchecked Sendable {
    private struct StoredTurn: Codable {
        let id: UUID
        let timestamp: Date
        let question: String
        let answer: String
        let photoFile: String?
        let captured: Bool
        let error: String?
    }

    private let baseDir: URL
    private let jsonURL: URL
    private let ioQueue = DispatchQueue(label: "com.miglassmod.ai-history-io")
    private let maxEntries = 100
    private let lock = NSLock()
    private var loadFailedCorrupted = false

    public init(directory: URL? = nil) {
        let fm = FileManager.default
        if let directory {
            self.baseDir = directory
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.baseDir = appSupport.appendingPathComponent("MiGlassMod/AiHistory", isDirectory: true)
        }
        self.jsonURL = baseDir.appendingPathComponent("turns.json")
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
    }

    public func load() -> [AiTurnRecord] {
        guard FileManager.default.fileExists(atPath: jsonURL.path) else { return [] }
        guard let data = try? Data(contentsOf: jsonURL) else { return [] }
        guard let stored = try? JSONDecoder().decode([StoredTurn].self, from: data) else {
            // 保留损坏文件备份，避免下一次保存误删历史图片
            lock.withLock { loadFailedCorrupted = true }
            return []
        }
        return stored.map { item in
            let photoData = item.photoFile.flatMap { try? Data(contentsOf: baseDir.appendingPathComponent($0)) }
            return AiTurnRecord(
                id: item.id,
                timestamp: item.timestamp,
                question: item.question,
                answer: item.answer,
                photoData: photoData,
                captured: item.captured,
                error: item.error
            )
        }
    }

    public func save(_ turns: [AiTurnRecord]) {
        let capped = Array(turns.prefix(maxEntries))
        let corrupted = lock.withLock { () -> Bool in
            let was = loadFailedCorrupted
            loadFailedCorrupted = false
            return was
        }
        ioQueue.async { [baseDir, jsonURL] in
            if corrupted {
                let tag = String(UUID().uuidString.prefix(8))
                let backup = baseDir.appendingPathComponent("turns.corrupted.\(Int(Date().timeIntervalSince1970))_\(tag).json")
                try? FileManager.default.moveItem(at: jsonURL, to: backup)
            }
            try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            var keepPhotos = Set<String>()
            var encoded: [StoredTurn] = []
            for t in capped {
                var photoFile: String?
                if let jpeg = t.photoData, !jpeg.isEmpty {
                    let name = "photo_\(t.id.uuidString).jpg"
                    let url = baseDir.appendingPathComponent(name)
                    // 仅写入尚未落盘的新照片，避免每轮重写 100 张旧图
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try? jpeg.write(to: url, options: .atomic)
                    }
                    if FileManager.default.fileExists(atPath: url.path) {
                        photoFile = name
                        keepPhotos.insert(name)
                    }
                }
                encoded.append(StoredTurn(
                    id: t.id,
                    timestamp: t.timestamp,
                    question: t.question,
                    answer: t.answer,
                    photoFile: photoFile,
                    captured: t.captured,
                    error: t.error
                ))
            }
            if let data = try? JSONEncoder().encode(encoded) {
                try? data.write(to: jsonURL, options: .atomic)
            }
            if let files = try? FileManager.default.contentsOfDirectory(atPath: baseDir.path) {
                let hasCorruptedBackup = corrupted || files.contains(where: { $0.hasPrefix("turns.corrupted.") })
                if !hasCorruptedBackup {
                    for f in files where f.hasPrefix("photo_") && f.hasSuffix(".jpg") && !keepPhotos.contains(f) {
                        try? FileManager.default.removeItem(at: baseDir.appendingPathComponent(f))
                    }
                }
            }
        }
    }

    public func flushForTesting() {
        ioQueue.sync {}
    }

    public func clear() {
        lock.withLock { loadFailedCorrupted = false }
        ioQueue.async { [baseDir] in
            try? FileManager.default.removeItem(at: baseDir)
            try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        }
    }
}
