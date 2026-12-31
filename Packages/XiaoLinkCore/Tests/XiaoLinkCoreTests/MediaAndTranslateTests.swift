import CoreGraphics
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers
import XCTest
@testable import XiaoLinkCore

/// 最小本地 HTTP 桩服务：用于测试 MediaSyncClient 下载校验、截断检测、单文件容错与取消重启竞态
private final class LocalMockHttpServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.miglassmod.mock-http")
    private let handler: @Sendable (String, NWConnection) -> Void
    var port: Int { Int(listener.port?.rawValue ?? 0) }

    init(handler: @escaping @Sendable (String, NWConnection) -> Void) throws {
        self.handler = handler
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let readySem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { readySem.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 3)
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = req.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            self.handler(path, conn)
        }
    }

    static func sendResponse(_ conn: NWConnection, status: String = "200 OK", contentLength: Int? = nil, body: Data) {
        let len = contentLength ?? body.count
        let header = "HTTP/1.1 \(status)\r\nContent-Length: \(len)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    func stop() {
        listener.cancel()
    }
}

/// 假内存 SecretStore（隔离测试，不碰真实钥匙串）
private final class MockSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String] = [:]
    @discardableResult func save(_ value: String, account: String) -> Bool {
        lock.withLock { map[account] = value }; return true
    }
    func load(account: String) -> String? { lock.withLock { map[account] } }
    func delete(account: String) { _ = lock.withLock { map.removeValue(forKey: account) } }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

/// 可控假蓝牙链路：自动完成 WearAuthV2 握手并记录所有发出指令
private final class MockGlassesLink: BluetoothLink, @unchecked Sendable {
    let displayName = "MockO95"
    let address = "AA:BB:CC:DD:EE:FF"
    let transportKind: BluetoothTransportKind = .bleGatt
    let maxWriteChunkSize: Int = 495

    private let token: Data
    private let lock = NSLock()
    private var onBytes: (@Sendable (Data) -> Void)?
    private var onClosed: (@Sendable (Swift.Error?) -> Void)?
    private var keys: WearCrypto.Keys?
    private var rxSeq = 0
    private var devTxSeq = 0
    private var appRandom = Data()
    private var deviceRandom = Data((0..<16).map { UInt8($0 + 1) })
    private var _sentPlainPackets: [Data] = []
    private var _sentEncryptedPackets: [Data] = []
    private var _isClosed = false

    var sentEncryptedPackets: [Data] { lock.withLock { _sentEncryptedPackets } }
    var isClosed: Bool { lock.withLock { _isClosed } }

    func clearSentEncryptedPackets() {
        lock.withLock { _sentEncryptedPackets.removeAll() }
    }

    init(token: Data) { self.token = token }

    func open(
        onBytes: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Swift.Error?) -> Void
    ) async throws {
        lock.withLock {
            self.onBytes = onBytes
            self.onClosed = onClosed
        }
    }

    func write(_ data: Data) throws {
        guard data.count >= 8, data[0] == 0xA5, data[1] == 0xA5 else { return }
        let type = Int(data[2] & 0x0F)
        let seq = Int(data[3])
        let len = Int(data[4]) | (Int(data[5]) << 8)
        guard data.count >= 8 + len else { return }
        let payload = data.subdata(in: 8..<(8 + len))

        if type == 2 {
            // L1 Config Reply (3.1.65)
            let reply = Data([0xA5, 0xA5, 0x02, 0x00, 0x16, 0x00, 0xC1, 0x57,
                              0x02, 0x01, 0x03, 0x00, 0x03, 0x01, 0x41,
                              0x02, 0x02, 0x00, 0x00, 0x80,
                              0x03, 0x02, 0x00, 0x03, 0x00,
                              0x04, 0x02, 0x00, 0x70, 0x17])
            deliver(reply)
            return
        }
        guard type == 3, payload.count >= 2 else { return }
        // Send ACK
        deliver(WearTransport.l1Frame(type: 1, sequence: seq, payload: Data()))
        let enc = payload[1] == 2
        let body = Data(payload[2...])

        if !enc {
            lock.withLock { _sentPlainPackets.append(body) }
            guard let env = try? Proto.decode(body),
                  let id = Proto.scalar(env, 2),
                  let accBytes = Proto.bytes(env, 3),
                  let acc = try? Proto.decode(accBytes) else { return }
            if id == 26, let v30 = Proto.bytes(acc, 30).flatMap({ try? Proto.decode($0) }), let ar = Proto.bytes(v30, 1) {
                self.appRandom = ar
                let k = try WearCrypto.derive(token: token, appRandom: ar, deviceRandom: deviceRandom)
                self.keys = k
                var devPlusApp = deviceRandom; devPlusApp.append(ar)
                let sign = WearCrypto.hmac(key: k.deviceKey, input: devPlusApp)
                let resp = Proto.encode { w in
                    w.uint(1, 1); w.uint(2, 26)
                    w.message(3) { a in a.message(31) { m in m.bytes(1, deviceRandom); m.bytes(2, sign) } }
                }
                sendFromDevice(resp, encrypted: false)
            } else if id == 27 {
                let resp = Proto.encode { w in
                    w.uint(1, 1); w.uint(2, 27)
                    w.message(3) { a in a.message(33) { $0.uint(1, 1); $0.uint(2, 31) } }
                }
                sendFromDevice(resp, encrypted: false)
            }
        } else if let k = keys, let plain = try? WearCrypto.ctr(key: k.appKey, data: body) {
            lock.withLock { _sentEncryptedPackets.append(plain) }
        }
    }

    func simulateUnexpectedDisconnect() {
        let cb = lock.withLock { onClosed }
        cb?(NSError(domain: "MockLink", code: -9, userInfo: [NSLocalizedDescriptionKey: "Link dropped"]))
    }

    func close() {
        lock.withLock { _isClosed = true }
    }

    private func sendFromDevice(_ packet: Data, encrypted: Bool) {
        let seq = lock.withLock { () -> Int in let s = devTxSeq; devTxSeq = (devTxSeq + 1) & 0xFF; return s }
        var l2 = Data([1, encrypted ? 2 : 1])
        l2.append(packet)
        deliver(WearTransport.l1Frame(type: 3, sequence: seq, payload: l2))
    }

    private func deliver(_ data: Data) {
        let cb = lock.withLock { onBytes }
        DispatchQueue.global().async { cb?(data) }
    }
}

final class MediaAndTranslateTests: XCTestCase {
    func testMassFileReceiverReassemblesAndVerifiesCRC32() {
        let idBytes = Data("IMG_001.jpg".utf8)
        let content = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9])
        var joined = Data()
        joined.append(UInt8(idBytes.count))
        joined.append(idBytes)
        joined.append(0x01)
        joined.append(Data(repeating: 0, count: 4))
        joined.append(content)
        let crc = MassFileReceiver.crc32(joined)
        joined.append(UInt8(crc & 0xFF))
        joined.append(UInt8((crc >> 8) & 0xFF))
        joined.append(UInt8((crc >> 16) & 0xFF))
        joined.append(UInt8((crc >> 24) & 0xFF))

        let mid = joined.count / 2
        var s1 = Data([0x00, MassFileReceiver.thumbnailCmd, 2, 0, 1, 0])
        s1.append(joined.prefix(mid))
        var s2 = Data([0x00, MassFileReceiver.thumbnailCmd, 2, 0, 2, 0])
        s2.append(joined.dropFirst(mid))

        let receiver = MassFileReceiver()
        XCTAssertNil(receiver.feed(s1))
        XCTAssertEqual(receiver.progress.received, 1)
        XCTAssertEqual(receiver.progress.total, 2)

        let file = receiver.feed(s2)
        XCTAssertNotNil(file)
        XCTAssertEqual(file?.id, "IMG_001.jpg")
        XCTAssertEqual(file?.flag, 1)
        XCTAssertEqual(file?.content, content)
        XCTAssertEqual(file?.crcOk, true)
    }

    func testMediaSyncClientParsesListAndPicksFolderFiles() throws {
        let json = """
        [
          {"identifier":"p1","fileName":"IMG_1","url":"img/IMG_1","mimeType":"image/folder","size":1234,"md5sum":"","fileAdded":1767000000},
          {"identifier":"v1","fileName":"VID_1","url":"vid/VID_1","mimeType":"video/folder","size":9999,"md5sum":"","fileAdded":1767000010},
          {"identifier":"a1","fileName":"REC_1","url":"aud/REC_1","mimeType":"audio/ogg","size":500,"md5sum":"abc","fileAdded":1767000020}
        ]
        """
        let files = try MediaSyncClient.parseList(Data(json.utf8))
        XCTAssertEqual(files.count, 3)
        XCTAssertFalse(files[0].isPlain)
        XCTAssertFalse(files[1].isPlain)
        XCTAssertTrue(files[2].isPlain)
        XCTAssertTrue(files[2].isAudio)
        XCTAssertEqual(files[2].name, "REC_1.ogg")

        let imgChildren = [
            MediaSyncClient.RemoteFile(identifier: "c1", fileName: "", url: "img/IMG_1/ev-1_a.heic", mimeType: "image/heic", size: 100, md5: "", fileAdded: 0),
            MediaSyncClient.RemoteFile(identifier: "c2", fileName: "", url: "img/IMG_1/ev0_b.heic", mimeType: "image/heic", size: 100, md5: "", fileAdded: 0),
        ]
        let pickedImg = MediaSyncClient.pickFromFolder(files[0], children: imgChildren)
        XCTAssertEqual(pickedImg?.file.url, "img/IMG_1/ev0_b.heic")
        XCTAssertEqual(pickedImg?.saveName, "IMG_1.heic")

        let vidChildren = [
            MediaSyncClient.RemoteFile(identifier: "g1", fileName: "", url: "vid/VID_1/eis.bin", mimeType: "application/octet-stream", size: 10, md5: "", fileAdded: 0),
            MediaSyncClient.RemoteFile(identifier: "m1", fileName: "", url: "vid/VID_1/clip.mp4", mimeType: "video/mp4", size: 1000, md5: "", fileAdded: 0),
        ]
        let pickedVid = MediaSyncClient.pickFromFolder(files[1], children: vidChildren)
        XCTAssertEqual(pickedVid?.file.url, "vid/VID_1/clip.mp4")
        XCTAssertEqual(pickedVid?.saveName, "VID_1.mp4")
    }

    func testLocalMediaStoreUnicodeNamesDoNotCollideAndCleansStaleTemp() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_store_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mediaDir = tmpDir.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let stale = mediaDir.appendingPathComponent(".dl_orphan_test.jpg")
        try Data([1, 2, 3]).write(to: stale)

        let store = LocalMediaStore(baseDirectory: tmpDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertNotEqual(store.safeFileName("录音一.ogg"), store.safeFileName("录音二.ogg"))
        XCTAssertFalse(store.safeFileName("..").contains(".."))
        XCTAssertFalse(store.safeFileName("../evil.jpg").contains("/"))
    }

    func testDownloadRejectsTruncatedFileWithoutMD5AndContinuesBatchOnSingleFailure() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_http_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let server = try LocalMockHttpServer { path, conn in
            if path == "/v1/filelists" {
                let json = """
                [
                  {"identifier":"bad","fileName":"bad.jpg","url":"bad.jpg","mimeType":"image/jpeg","size":1000,"md5sum":"","fileAdded":1767000000},
                  {"identifier":"good","fileName":"good.jpg","url":"good.jpg","mimeType":"image/jpeg","size":5,"md5sum":"","fileAdded":1767000001}
                ]
                """
                LocalMockHttpServer.sendResponse(conn, body: Data(json.utf8))
            } else if path == "/v1/files/bad.jpg" {
                // 声明 1000 字节但只发 10 字节后断开（无 md5sum 时的截断场景）
                LocalMockHttpServer.sendResponse(conn, contentLength: 10, body: Data(repeating: 0xAB, count: 10))
            } else if path == "/v1/files/good.jpg" {
                LocalMockHttpServer.sendResponse(conn, body: Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9]))
            } else {
                LocalMockHttpServer.sendResponse(conn, status: "404 Not Found", body: Data())
            }
        }
        defer { server.stop() }

        let suiteName = "miglass.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run {
            let defaults = UserDefaults(suiteName: suiteName)!
            return GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist, mediaSyncPort: server.port)
        }

        await MainActor.run { model.syncMediaFromGlasses(directIp: "127.0.0.1") }
        for _ in 0..<50 {
            let syncing = await MainActor.run { model.isSyncingMedia }
            if !syncing { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // bad.jpg 被拒绝且未落盘；good.jpg 不受 bad.jpg 失败阻断，成功落盘！
        XCTAssertFalse(store.exists(name: "bad.jpg"))
        XCTAssertTrue(store.exists(name: "good.jpg"))
        let failedFlag = await MainActor.run { model.mediaSyncFailed }
        XCTAssertFalse(failedFlag, "有新增成功文件时不应标记整批彻底失败")
    }

    func testCancelMediaSyncAndImmediateRestartKeepsNewTaskAlive() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_cancel_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let counter = AtomicCounter()

        let server = try LocalMockHttpServer { path, conn in
            if path == "/v1/filelists" {
                let callNum = counter.next()
                let delay: Double = callNum == 1 ? 0.4 : 0.05
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    let json = """
                    [{"identifier":"f1","fileName":"ok.jpg","url":"ok.jpg","mimeType":"image/jpeg","size":4,"md5sum":"","fileAdded":1767000000}]
                    """
                    LocalMockHttpServer.sendResponse(conn, body: Data(json.utf8))
                }
            } else if path == "/v1/files/ok.jpg" {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                    LocalMockHttpServer.sendResponse(conn, body: Data([1, 2, 3, 4]))
                }
            } else {
                LocalMockHttpServer.sendResponse(conn, status: "404 Not Found", body: Data())
            }
        }
        defer { server.stop() }

        let suiteName = "miglass.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run {
            let defaults = UserDefaults(suiteName: suiteName)!
            return GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist, mediaSyncPort: server.port)
        }

        await MainActor.run {
            model.syncMediaFromGlasses(directIp: "127.0.0.1")
        }
        try await Task.sleep(for: .milliseconds(50))
        await MainActor.run {
            model.cancelMediaSync()
            model.syncMediaFromGlasses(directIp: "127.0.0.1")
        }
        // 旧任务取消后稍晚退出，绝不能把新任务的 isSyncingMedia 清成 false
        try await Task.sleep(for: .milliseconds(100))
        let stillSyncingOrDone = await MainActor.run { model.isSyncingMedia || store.exists(name: "ok.jpg") }
        XCTAssertTrue(stillSyncingOrDone)

        for _ in 0..<60 {
            let syncing = await MainActor.run { model.isSyncingMedia }
            if !syncing { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(store.exists(name: "ok.jpg"))
    }

    func testStalledThumbnailMidTransferAdvancesQueueAndDisconnectCleansUp() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_thumb_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-mutex-test"
            m.thumbTimeoutSeconds = 0.25
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)

        // 1. 测试缩略图中途只发 1/2 片后停住，看门狗必须顺延后自动推进到 thumb2
        // 关键时序：thumbTimeoutSeconds=0.25 -> 首个看门狗在 0.75s 触发；
        // 在 0.55s 时喂入 1/2 片，使 0.75s 时距上次活动仅 0.20s (< 0.25s)，旧代码不重排看门狗会永久卡死
        await MainActor.run {
            model.downloadThumbnails(ids: ["thumb1.jpg", "thumb2.jpg"])
        }
        let initialThumb = await MainActor.run { model.downloadingThumbnailId }
        XCTAssertEqual(initialThumb, "thumb1.jpg")
        try await Task.sleep(for: .milliseconds(550))
        await MainActor.run {
            model.ingestMassForTesting(Data([0x00, MassFileReceiver.thumbnailCmd, 2, 0, 1, 0, 0xAA, 0xBB]))
        }
        var advanced = false
        for _ in 0..<40 {
            if await MainActor.run(body: { model.downloadingThumbnailId }) == "thumb2.jpg" {
                advanced = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(advanced, "Stalled mid-transfer thumbnail must advance queue via re-armed watchdog")

        // 2. 测试同传运行期间收到镜腿唤醒：必须忽略唤醒并发送 aivsStopCapture，不进入 AiAssistant
        await MainActor.run { model.startTranslate() }
        try await Task.sleep(for: .milliseconds(120))
        let wakePacket = Proto.encode { w in
            w.uint(1, 14); w.uint(2, 10)
            w.message(16) { a in a.message(11) { m in m.uint(2, 2) } }
        }
        await MainActor.run { model.ingestPacketForTesting(wakePacket) }
        try await Task.sleep(for: .milliseconds(80))
        let aiPhaseAfterWake = await MainActor.run { model.aiPhase }
        XCTAssertEqual(aiPhaseAfterWake, .idle)

        // 3. 测试意外断连时立即清理 liveTranslator 和缩略图队列
        link.simulateUnexpectedDisconnect()
        try await Task.sleep(for: .milliseconds(120))
        let afterState = await MainActor.run { (model.translate.isActive, model.downloadingThumbnailId, model.isConnected) }
        XCTAssertFalse(afterState.0)
        XCTAssertNil(afterState.1)
        XCTAssertFalse(afterState.2)
    }

    func testConsecutivePhotoAskOldTimerDoesNotKillSecondRequestAndSendsStopMmImg() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_photo_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-photo-test"
            m.photoAskTimeoutSeconds = 0.50
            m.photoVisionHandler = { _, _, _, q in "OK:\(q.suffix(4))" }
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }

        let jpeg = Data([0xFF, 0xD8, 0x11, 0x22, 0xFF, 0xD9])
        let voiceImgPacket: Data = {
            var d = Data([0x00, 0x02, 0x00, 0x00, 0x00, 0x03,
                          0x00, 0x00, 0x00, UInt8(jpeg.count), 0x00, 0x00])
            d.append(jpeg)
            return d
        }()

        // 第 1 次拍照问答（t=0ms，超时点 500ms）：在 30ms 给图完成（旧定时器必须被取消）
        await MainActor.run { model.askPhotoQuestion("Q111") }
        try await Task.sleep(for: .milliseconds(30))
        await MainActor.run { model.ingestVoiceForTesting(voiceImgPacket) }
        for _ in 0..<30 {
            if await MainActor.run(body: { !model.aiPhotoBusy }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // 等到 t≈250ms 再发起第 2 次（超时点 t≈750ms），然后在 350ms 后（t≈600ms > 500ms 且 < 750ms）给图
        try await Task.sleep(for: .milliseconds(200))
        await MainActor.run { model.askPhotoQuestion("Q222") }
        try await Task.sleep(for: .milliseconds(350))
        await MainActor.run { model.ingestVoiceForTesting(voiceImgPacket) }
        for _ in 0..<30 {
            if await MainActor.run(body: { !model.aiPhotoBusy }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // 第 3 次拍照问答：故意不给图触发超时，验证超时路径同样发送 STOP_MM_IMG (cmd: 2)
        await MainActor.run {
            model.photoAskTimeoutSeconds = 0.15
            model.askPhotoQuestion("Q333")
        }
        for _ in 0..<30 {
            if await MainActor.run(body: { !model.aiPhotoBusy }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // 给 WearSession 发送队列短暂刷出时间
        try await Task.sleep(for: .milliseconds(60))
        let turns = await MainActor.run { model.aiTurns }
        XCTAssertEqual(turns.count, 3)
        XCTAssertFalse(turns[0].captured, "Third photo ask should time out")
        XCTAssertTrue(turns[1].captured, "Second photo ask must survive past first request's 500ms timeout")
        XCTAssertNil(turns[1].error)
        XCTAssertTrue(turns[2].captured)

        // 解析协议包统计 STOP_MM_IMG (type=14, id=4, aivs.field4.cmd==2)
        let stopMmCount = link.sentEncryptedPackets.filter { pkt in
            guard let env = try? Proto.decode(pkt),
                  Proto.scalar(env, 1) == 14,
                  Proto.scalar(env, 2) == 4,
                  let aivsBytes = Proto.bytes(env, 16),
                  let aivs = try? Proto.decode(aivsBytes),
                  let mBytes = Proto.bytes(aivs, 4),
                  let m = try? Proto.decode(mBytes) else { return false }
            return Proto.scalar(m, 2) == 2
        }.count
        XCTAssertEqual(stopMmCount, 3, "Both success (2x) and timeout (1x) must send STOP_MM_IMG (cmd: 2)")
    }

    func testStartTranslateWaitsForAssistantStopBeforeRecordStart() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_order_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-order-test"
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)

        let stopCapturePkt = GlassesCommands.aivsStopCapture()
        let recStartPkt = GlassesCommands.translateRecord(start: true)
        let wakePacket = Proto.encode { w in
            w.uint(1, 14); w.uint(2, 10)
            w.message(16) { a in a.message(11) { m in m.uint(2, 2) } }
        }
        let dummyVoice: Data = {
            var d = Data(repeating: 0x55, count: 252)
            d[1] = 2; d[4] = 0; d[5] = 1
            return d
        }()

        for round in 0..<10 {
            link.clearSentEncryptedPackets()
            await MainActor.run { model.ingestPacketForTesting(wakePacket) }
            for _ in 0..<30 {
                if await MainActor.run(body: { model.aiPhase == .listening }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let isListening = await MainActor.run { model.aiPhase == .listening }
            XCTAssertTrue(isListening, "Round \(round): assistant must enter listening before switching to translate")

            await MainActor.run {
                for _ in 0..<200 {
                    model.ingestVoiceForTesting(dummyVoice)
                }
                model.startTranslate()
            }
            var sawRecStart = false
            for _ in 0..<40 {
                if link.sentEncryptedPackets.contains(recStartPkt) {
                    sawRecStart = true
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(sawRecStart, "Round \(round): translateRecord(start: true) was not sent")
            // 等待可能迟到的 assistant.stop() 停麦包全部落盘后再校验顺序
            try await Task.sleep(for: .milliseconds(80))
            let sent = link.sentEncryptedPackets
            let recIdx = try XCTUnwrap(sent.firstIndex(of: recStartPkt))
            let lastStopIdx = try XCTUnwrap(sent.lastIndex(of: stopCapturePkt), "Round \(round): assistant.stop() must emit STOP_CAPTURE")
            XCTAssertLessThan(lastStopIdx, recIdx, "Round \(round): STOP_CAPTURE must precede REC_START (got stop@\(lastStopIdx), rec@\(recIdx))")
            await MainActor.run { model.stopTranslate() }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func testCropSpecRectAndPhotoCropExport() async throws {
        let spec = CropSpec(zoom: 1.5, aspect: .wide)
        let r = spec.rect(width: 4032, height: 3024)
        XCTAssertEqual(Int(r.width) % 2, 0)
        XCTAssertEqual(Int(r.height) % 2, 0)
        XCTAssertEqual(spec.suffix, "crop1.5x-16x9")
        XCTAssertEqual(Int(r.width), 2688)
        XCTAssertEqual(Int(r.height), 1512)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_crop_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcURL = tmpDir.appendingPathComponent("sample.jpg")
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 200, height: 150, bitsPerComponent: 8, bytesPerRow: 200 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 150))
        let cg = ctx.makeImage()!
        let dst = CGImageDestinationCreateWithURL(srcURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))

        let outURL = try await MediaCropper.cropPhoto(sourceURL: srcURL, spec: CropSpec(zoom: 2.0, aspect: .square))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        XCTAssertTrue(outURL.lastPathComponent.hasSuffix("_crop2x-1x1.jpg"))
        let outSrc = CGImageSourceCreateWithURL(outURL as CFURL, nil)!
        let outImg = CGImageSourceCreateImageAtIndex(outSrc, 0, nil)!
        XCTAssertEqual(outImg.width, 74)
        XCTAssertEqual(outImg.height, 74)

        // 验证同 basename 不同扩展名（.heic vs .jpg）裁剪输出不互相覆盖
        let heicOut = MediaCropper.outputURL(for: tmpDir.appendingPathComponent("IMG_1.heic"), spec: CropSpec(zoom: 2.0, aspect: .original), isVideo: false)
        let jpgOut = MediaCropper.outputURL(for: tmpDir.appendingPathComponent("IMG_1.jpg"), spec: CropSpec(zoom: 2.0, aspect: .original), isVideo: false)
        XCTAssertNotEqual(heicOut.lastPathComponent, jpgOut.lastPathComponent)
    }

    func testTranslatorPromptAndAiHistoryPersistence() throws {
        let prompt = TranslatorPrompt.build(target: "Japanese")
        XCTAssertTrue(prompt.contains("Japanese"))
        XCTAssertTrue(prompt.contains("already in Japanese"))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_hist_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = AiHistoryStore(directory: tmpDir)
        let jpeg = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])
        let rec = AiTurnRecord(timestamp: Date(timeIntervalSince1970: 1767000000), question: "这是什么？", answer: "这是一杯咖啡。", photoData: jpeg, captured: true, error: nil)
        store.save([rec])
        store.flushForTesting()
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].id, rec.id, "Loaded record must preserve stable UUID")
        XCTAssertEqual(loaded[0].question, "这是什么？")
        XCTAssertEqual(loaded[0].answer, "这是一杯咖啡。")
        XCTAssertEqual(loaded[0].photoData, jpeg)

        // 损坏 JSON 后连续保存 3 次，最多产生 1 份备份文件且原有旧照片不被误删
        let corruptDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_corrupt_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not-valid-json".utf8).write(to: corruptDir.appendingPathComponent("turns.json"))
        let legacyPhoto = corruptDir.appendingPathComponent("photo_legacy_keep.jpg")
        try jpeg.write(to: legacyPhoto)
        let store2 = AiHistoryStore(directory: corruptDir)
        XCTAssertTrue(store2.load().isEmpty)
        for _ in 0..<3 {
            store2.save([rec])
            store2.flushForTesting()
        }
        let backups = (try FileManager.default.contentsOfDirectory(atPath: corruptDir.path))
            .filter { $0.hasPrefix("turns.corrupted.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyPhoto.path), "Legacy photo referenced by corrupted backup must be preserved")
    }

    func testQuickSnapOverBluetoothUpgradesToHdAndFallsBackGracefully() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_btsnap_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.btsnap.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.bluetoothSnapTimeoutSeconds = 0.4
            m.bluetoothHdTimeoutSeconds = 0.25
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)

        let previewJpeg = Data([0xFF, 0xD8, 0x01, 0x02, 0x03, 0xFF, 0xD9])
        let hdJpeg = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22, 0xFF, 0xD9])

        func makeVoiceImg(type: UInt8, total: Int, payload: Data) -> Data {
            let t3 = UInt8((total >> 24) & 0xFF)
            let t2 = UInt8((total >> 16) & 0xFF)
            let t1 = UInt8((total >> 8) & 0xFF)
            let t0 = UInt8(total & 0xFF)
            let header: [UInt8] = [0x00, 0x02, 0x00, 0x00, 0x00, type, t3, t2, t1, t0, 0x00, 0x00]
            var d = Data(header)
            d.append(payload)
            return d
        }

        // 1. 正常路径：cmd=1 收到 type=3 预览图（中途穿插 type=10 元数据） -> cmd=3 收到分片 type=9 + 中途穿插 type=5 元数据 + type=11 HD 图 -> 落盘 HD 图并发送 cmd=2
        let previewPkt = makeVoiceImg(type: 3, total: previewJpeg.count, payload: previewJpeg)
        let metaType10 = makeVoiceImg(type: 10, total: 4, payload: Data([0x01, 0x02, 0x03, 0x04]))
        let metaType5 = makeVoiceImg(type: 5, total: 4, payload: Data([0x05, 0x06, 0x07, 0x08]))
        let hdPkt1 = makeVoiceImg(type: 9, total: hdJpeg.count, payload: hdJpeg.prefix(6))
        // 模拟末尾带额外填充字节，验证 contentLen 精确截取不会触发误丢图
        let hdPkt2: Data = {
            let body = Data(hdJpeg.dropFirst(6))
            let total = hdJpeg.count
            let len = body.count
            let t3 = UInt8((total >> 24) & 0xFF)
            let t2 = UInt8((total >> 16) & 0xFF)
            let t1 = UInt8((total >> 8) & 0xFF)
            let t0 = UInt8(total & 0xFF)
            let l1 = UInt8((len >> 8) & 0xFF)
            let l0 = UInt8(len & 0xFF)
            let header: [UInt8] = [0x00, 0x02, 0x00, 0x00, 0x00, 11, t3, t2, t1, t0, l1, l0]
            var d = Data(header)
            d.append(body)
            d.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            return d
        }()

        link.clearSentEncryptedPackets()
        await MainActor.run { model.quickSnapOverBluetooth() }
        try await Task.sleep(for: .milliseconds(50))
        await MainActor.run {
            model.ingestVoiceForTesting(previewPkt)
            model.ingestVoiceForTesting(metaType10)
        }
        try await Task.sleep(for: .milliseconds(50))
        await MainActor.run {
            model.ingestVoiceForTesting(hdPkt1)
            // O95 真机实测：type=9 与 type=11 中间会穿插 type=5 非 JPEG 元数据，绝不能覆盖 HD 缓冲区
            model.ingestVoiceForTesting(metaType5)
            model.ingestVoiceForTesting(hdPkt2)
        }
        for _ in 0..<30 {
            if await MainActor.run(body: { !model.isBluetoothSnapping }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let items1 = await MainActor.run { model.localMedia }
        XCTAssertEqual(items1.count, 1)
        let saved1 = try Data(contentsOf: items1[0].url)
        XCTAssertEqual(saved1, hdJpeg, "Should save the 960x720 HD JPEG when START_ORI_IMG succeeds")

        // 2. 降级路径：HD 图超时时自动保留已收到的 576×432 预览图，且依然发送 STOP_MM_IMG(2)
        await MainActor.run { model.quickSnapOverBluetooth() }
        try await Task.sleep(for: .milliseconds(50))
        await MainActor.run { model.ingestVoiceForTesting(previewPkt) }
        for _ in 0..<40 {
            if await MainActor.run(body: { !model.isBluetoothSnapping }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(60))

        let items2 = await MainActor.run { model.localMedia }
        XCTAssertEqual(items2.count, 2)
        let newest = items2.first { $0.url != items1[0].url }
        XCTAssertNotNil(newest)
        if let newest {
            XCTAssertEqual(try Data(contentsOf: newest.url), previewJpeg, "Should fall back to 576x432 preview JPEG on HD timeout")
        }

        func countMultiModal(cmd target: Int64) -> Int {
            link.sentEncryptedPackets.filter { pkt in
                guard let env = try? Proto.decode(pkt),
                      Proto.scalar(env, 1) == 14,
                      Proto.scalar(env, 2) == 4,
                      let aivsBytes = Proto.bytes(env, 16),
                      let aivs = try? Proto.decode(aivsBytes),
                      let mBytes = Proto.bytes(aivs, 4),
                      let m = try? Proto.decode(mBytes) else { return false }
                return Proto.scalar(m, 2) == target
            }.count
        }
        XCTAssertEqual(countMultiModal(cmd: 1), 2)
        XCTAssertEqual(countMultiModal(cmd: 3), 2)
        XCTAssertEqual(countMultiModal(cmd: 4), 0)
        XCTAssertEqual(countMultiModal(cmd: 2), 2)
    }

    func testTriggerAiWakeStartsLocalAssistantListeningAndSendsWakeCommand() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_wake_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.wake.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-wake-test"
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)

        link.clearSentEncryptedPackets()
        await MainActor.run { model.triggerAiWake() }

        var enteredListening = false
        for _ in 0..<30 {
            if await MainActor.run(body: { model.aiPhase == .listening }) {
                enteredListening = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(enteredListening, "Phone-initiated triggerAiWake() must move local AiAssistant to .listening immediately")

        var sentWakeCmd = false
        for _ in 0..<25 {
            if link.sentEncryptedPackets.contains(where: { pkt in
                guard let env = try? Proto.decode(pkt) else { return false }
                return Proto.scalar(env, 1) == 14 && Proto.scalar(env, 2) == 10
            }) {
                sentWakeCmd = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(sentWakeCmd, "triggerAiWake() must also send AIVS wake command (type=14, id=10)")

        await MainActor.run { model.stopAiAssistant() }
        for _ in 0..<30 {
            if await MainActor.run(body: { model.aiPhase == .idle }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let backToIdle = await MainActor.run { model.aiPhase == .idle }
        XCTAssertTrue(backToIdle)
    }

    func testWakeBlockedDuringBluetoothSnapAndCustomStreamAndSendCommandRoutesWake() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_mutex_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.mutex.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let store = LocalMediaStore(baseDirectory: tmpDir)
        let hist = AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
        final class TransitionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(WearSession.State, WearSession.State)] = []
            func append(_ pair: (WearSession.State, WearSession.State)) { lock.withLock { items.append(pair) } }
            var snapshot: [(WearSession.State, WearSession.State)] { lock.withLock { items } }
        }
        let transitions = TransitionBox()

        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(phoneModel: "Test", defaults: defaults, secretStore: MockSecretStore(), mediaStore: store, aiHistoryStore: hist)
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-mutex-test"
            m.bluetoothSnapTimeoutSeconds = 0.6
            m.bluetoothHdTimeoutSeconds = 0.15
            m.onConnectionStateChanged = { old, new in
                transitions.append((old, new))
            }
            m.connect(using: link)
            return m
        }

        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)
        XCTAssertTrue(transitions.snapshot.contains(where: { $0.1 == .ready }), "onConnectionStateChanged must fire on .ready")

        // 1. 蓝牙快拍进行中：手机端 triggerAiWake 与镜腿 aivsWakeUp 都必须被拦截，且镜腿唤醒要回 STOP_CAPTURE
        link.clearSentEncryptedPackets()
        let wakePacket = Proto.encode { w in
            w.uint(1, 14); w.uint(2, 10)
            w.message(16) { a in a.message(11) { m in m.uint(2, 2) } }
        }
        await MainActor.run { model.quickSnapOverBluetooth() }
        try await Task.sleep(for: .milliseconds(40))
        await MainActor.run {
            model.triggerAiWake()
            model.ingestPacketForTesting(wakePacket)
        }
        try await Task.sleep(for: .milliseconds(60))
        let phaseDuringSnap = await MainActor.run { model.aiPhase }
        XCTAssertEqual(phaseDuringSnap, .idle, "AI assistant must stay .idle during Bluetooth snap")
        XCTAssertTrue(
            link.sentEncryptedPackets.contains(GlassesCommands.aivsStopCapture()),
            "Glasses wake during Bluetooth snap must receive STOP_CAPTURE"
        )

        // 让快拍结束
        let previewJpeg = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])
        let previewPkt: Data = {
            var d = Data([0x00, 0x02, 0x00, 0x00, 0x00, 3, 0x00, 0x00, 0x00, UInt8(previewJpeg.count), 0x00, 0x00])
            d.append(previewJpeg)
            return d
        }()
        await MainActor.run { model.ingestVoiceForTesting(previewPkt) }
        for _ in 0..<30 {
            if await MainActor.run(body: { !model.isBluetoothSnapping }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // 2. 自定义推流进行中：快拍、拍照问答、唤醒助手均被拦截
        await MainActor.run {
            model.startCustomRtmpStream(url: "rtmp://127.0.0.1:1935/live/test")
            model.quickSnapOverBluetooth()
            model.askPhotoQuestion("test")
            model.triggerAiWake()
        }
        try await Task.sleep(for: .milliseconds(40))
        let snappingDuringStream = await MainActor.run { model.isBluetoothSnapping }
        let photoBusyDuringStream = await MainActor.run { model.aiPhotoBusy }
        let phaseDuringStream = await MainActor.run { model.aiPhase }
        XCTAssertFalse(snappingDuringStream, "Bluetooth snap must be blocked during custom RTMP stream")
        XCTAssertFalse(photoBusyDuringStream, "AI photo ask must be blocked during custom RTMP stream")
        XCTAssertEqual(phaseDuringStream, .idle, "AI wake must be blocked during custom RTMP stream")
        await MainActor.run { model.stopCustomRtmpStream() }

        // 3. 通过协议指令目录 sendCommand(ai_wake) 调用，必须同样路由到 triggerAiWake 并进入 .listening；
        // 且助手聆听期间，反向互斥必须拦截媒体同步与自定义推流
        let aiWakeCmd = try XCTUnwrap(GlassesCommands.catalog.first(where: { $0.key == "ai_wake" }))
        await MainActor.run { model.sendCommand(aiWakeCmd) }
        var wokeViaCatalog = false
        for _ in 0..<30 {
            if await MainActor.run(body: { model.aiPhase == .listening }) {
                wokeViaCatalog = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(wokeViaCatalog, "sendCommand(ai_wake) must route through triggerAiWake() so local assistant starts listening")

        await MainActor.run {
            model.syncMediaFromGlasses()
            model.startCustomRtmpStream(url: "rtmp://127.0.0.1:1935/live/blocked")
        }
        let syncingDuringAi = await MainActor.run { model.isSyncingMedia }
        let streamingDuringAi = await MainActor.run { model.isCustomStreaming }
        XCTAssertFalse(syncingDuringAi, "Media sync must be blocked while AI assistant is listening")
        XCTAssertFalse(streamingDuringAi, "Custom RTMP stream must be blocked while AI assistant is listening")

        await MainActor.run {
            model.stopAiAssistant()
            model.disconnect()
        }
        XCTAssertTrue(transitions.snapshot.contains(where: { $0.0 == .ready && $0.1 == .closed }), "onConnectionStateChanged must fire (.ready -> .closed) on disconnect")
    }

    /// 回归测试 P1-1：当会话鉴权/握手进入 .failed 触发 onConnectionStateChanged 时，底层蓝牙链路必须已经关闭释放，确保后台重连不会被 activeLink 非空静默拦截
    func testFailedStateCallbackFiresAfterLinkIsClosed() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_failclose_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.failclose.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        // 使用不匹配的 encrypt_key 触发真实 WearAuthV2 握手失败进入 .failed
        let deviceToken = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: deviceToken)
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var sawFailed = false
            var linkClosedAtFailedCallback = false
            func record(closed: Bool) {
                lock.withLock {
                    sawFailed = true
                    linkClosedAtFailedCallback = closed
                }
            }
            var result: (Bool, Bool) { lock.withLock { (sawFailed, linkClosedAtFailedCallback) } }
        }
        let box = CaptureBox()

        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(
                phoneModel: "Test",
                defaults: defaults,
                secretStore: MockSecretStore(),
                mediaStore: LocalMediaStore(baseDirectory: tmpDir),
                aiHistoryStore: AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
            )
            m.encryptKeyHex = "ffeeddccbbaa99887766554433221100"
            m.onConnectionStateChanged = { _, newState in
                if newState == .failed {
                    box.record(closed: link.isClosed)
                }
            }
            m.connect(using: link)
            return m
        }

        for _ in 0..<60 {
            if box.result.0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let (sawFailed, closedAtCallback) = box.result
        XCTAssertTrue(sawFailed, "Wrong encrypt_key must drive session into .failed")
        XCTAssertTrue(closedAtCallback, "Underlying BluetoothLink must already be closed when .failed callback fires so background reconnect can arm immediately")
        _ = model

        // 同样覆盖 link.open() 抛错走 catch 分支时，.failed 回调触发瞬间底层链路也已关闭
        final class FailingOpenLink: BluetoothLink, @unchecked Sendable {
            let displayName = "FailOpenO95"
            let address = "11:22:33:44:55:66"
            let transportKind: BluetoothTransportKind = .bleGatt
            let maxWriteChunkSize = 180
            private let lock = NSLock()
            private var _closed = false
            var isClosed: Bool { lock.withLock { _closed } }
            func open(onBytes: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (Swift.Error?) -> Void) async throws {
                throw NSError(domain: "FailOpenLink", code: -1, userInfo: [NSLocalizedDescriptionKey: "open failed"])
            }
            func write(_ data: Data) throws {}
            func close() { lock.withLock { _closed = true } }
        }
        let failLink = FailingOpenLink()
        let box2 = CaptureBox()
        let model2 = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(
                phoneModel: "Test",
                defaults: defaults,
                secretStore: MockSecretStore(),
                mediaStore: LocalMediaStore(baseDirectory: tmpDir),
                aiHistoryStore: AiHistoryStore(directory: tmpDir.appendingPathComponent("hist2"))
            )
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.onConnectionStateChanged = { _, newState in
                if newState == .failed {
                    box2.record(closed: failLink.isClosed)
                }
            }
            m.connect(using: failLink)
            return m
        }
        for _ in 0..<40 {
            if box2.result.0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let (sawFailed2, closedAtCallback2) = box2.result
        XCTAssertTrue(sawFailed2, "link.open failure must drive session into .failed")
        XCTAssertTrue(closedAtCallback2, "Underlying link must be closed before .failed callback fires in catch branch")
        _ = model2
    }

    func testStartVideoChatWaitsForTranslateAndAssistantStopBeforeAudioRouteConfig() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_vchat_order_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let suiteName = "miglass.vchat.order.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let link = MockGlassesLink(token: token)
        let model = await MainActor.run { () -> GlassesAppModel in
            let defaults = UserDefaults(suiteName: suiteName)!
            let m = GlassesAppModel(
                phoneModel: "Test",
                defaults: defaults,
                secretStore: MockSecretStore(),
                mediaStore: LocalMediaStore(baseDirectory: tmpDir),
                aiHistoryStore: AiHistoryStore(directory: tmpDir.appendingPathComponent("hist"))
            )
            m.encryptKeyHex = "00112233445566778899aabbccddeeff"
            m.aiSettings.apiKey = "fake-key-for-order-test"
            m.selectedLocalIp = "127.0.0.1"
            m.connect(using: link)
            return m
        }
        for _ in 0..<40 {
            if await MainActor.run(body: { model.isConnected }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let connected = await MainActor.run { model.isConnected }
        XCTAssertTrue(connected)

        await MainActor.run { model.startTranslate() }
        for _ in 0..<40 {
            if await MainActor.run(body: { model.translate.isActive }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let translating = await MainActor.run { model.translate.isActive }
        XCTAssertTrue(translating)

        final class OrderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var called = false
            private var startingFlag = false
            private var translateStoppedBeforeRoute = false
            func record(starting: Bool, translateStopped: Bool) {
                lock.withLock {
                    called = true
                    startingFlag = starting
                    translateStoppedBeforeRoute = translateStopped
                }
            }
            var snapshot: (Bool, Bool, Bool) {
                lock.withLock { (called, startingFlag, translateStoppedBeforeRoute) }
            }
        }
        let box = OrderBox()
        let stopRecordPacket = GlassesCommands.translateRecord(start: false)

        await MainActor.run {
            model.startVideoChat(previewOnly: true) {
                box.record(
                    starting: model.isStartingVideoChat,
                    translateStopped: !model.isLiveTranslatorActiveForTesting
                )
            }
        }

        for _ in 0..<80 {
            let ready = await MainActor.run { model.videoChat.isActive && !model.isStartingVideoChat }
            if ready { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // 等 WearSession 异步加密发包队列排空后，验证 translateRecord(start: false) 严格早于 liveStart
        let isLiveStart: (Data) -> Bool = { pkt in
            guard let env = try? Proto.decode(pkt) else { return false }
            return Proto.scalar(env, 1) == 23 && Proto.scalar(env, 2) == 46
        }
        for _ in 0..<40 {
            let sent = link.sentEncryptedPackets
            if sent.contains(stopRecordPacket) && sent.contains(where: isLiveStart) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let (called, startingFlag, translateStopped) = box.snapshot
        XCTAssertTrue(called, "beforeStartLive hook must run before starting LiveVideoChat")
        XCTAssertTrue(startingFlag, "isStartingVideoChat must stay true during audio route setup so TranslateView does not deactivate audio session")
        XCTAssertTrue(translateStopped, "LiveTranslator must finish stopping before beforeStartLive configures audio route")
        let sent = link.sentEncryptedPackets
        let stopIdx = sent.lastIndex(of: stopRecordPacket)
        let liveStartIdx = sent.firstIndex(where: isLiveStart)
        XCTAssertNotNil(stopIdx, "translateRecord(start: false) must be sent when switching to video chat")
        XCTAssertNotNil(liveStartIdx, "liveStart must be sent after stopping translator")
        if let s = stopIdx, let l = liveStartIdx {
            XCTAssertLessThan(s, l, "translateRecord(start: false) must precede liveStart")
        }
        let finalState = await MainActor.run { (model.videoChat.isActive, model.isStartingVideoChat, model.translate.isActive) }
        XCTAssertTrue(finalState.0)
        XCTAssertFalse(finalState.1)
        XCTAssertFalse(finalState.2)

        await MainActor.run { model.stopVideoChat() }
        for _ in 0..<40 {
            if await MainActor.run(body: { !model.videoChat.isActive }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func testGeminiGoogleSearchConfigAndSetupPayload() throws {
        // 1. 旧版 JSON 无 googleSearch 字段时默认关闭（避免免费 Key 触发 1011 配额错误），且默认模型为最新组合
        let legacyJson = #"{"apiKey":"","liveModel":"","visionModel":"","voice":"","language":"","customInstructions":""}"#
        let decoded = try JSONDecoder().decode(AiSettingsConfig.self, from: Data(legacyJson.utf8))
        XCTAssertFalse(decoded.googleSearch)
        XCTAssertEqual(decoded.resolvedLiveModel, "gemini-4-live")
        XCTAssertEqual(decoded.resolvedVisionModel, "gemini-flash-latest")

        // 2. GeminiLiveClient 同时开启 tools + googleSearch 时共存
        let liveBoth = GeminiLiveClient(
            apiKey: "k",
            model: decoded.resolvedLiveModel,
            voice: "",
            systemPrompt: "sys",
            config: .init(tools: true, googleSearch: true),
            callbacks: .init()
        )
        let setupBoth = (liveBoth.buildSetupMessage()["setup"] as? [String: Any])
        let toolsBoth = setupBoth?["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(toolsBoth.count, 2)
        XCTAssertNotNil(toolsBoth[0]["googleSearch"])
        XCTAssertNotNil(toolsBoth[1]["functionDeclarations"])

        // 3. 视频对话模式：仅开 googleSearch，不含 take_photo
        let liveSearchOnly = GeminiLiveClient(
            apiKey: "k",
            model: decoded.resolvedLiveModel,
            voice: "",
            systemPrompt: "sys",
            config: .init(tools: false, googleSearch: true),
            callbacks: .init()
        )
        let toolsSearchOnly = (liveSearchOnly.buildSetupMessage()["setup"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(toolsSearchOnly.count, 1)
        XCTAssertNotNil(toolsSearchOnly[0]["googleSearch"])

        // 4. 同传模式：两者均关，不下发 tools
        let liveNone = GeminiLiveClient(
            apiKey: "k",
            model: decoded.resolvedLiveModel,
            voice: "",
            systemPrompt: "sys",
            config: .init(tools: false, googleSearch: false),
            callbacks: .init()
        )
        XCTAssertNil((liveNone.buildSetupMessage()["setup"] as? [String: Any])?["tools"])

        // 5. GeminiVisionClient 请求体按开关携带 googleSearch
        let visionWithSearch = GeminiVisionClient.buildRequestBody(jpeg: Data([0xFF, 0xD8]), question: "what?", googleSearch: true)
        let vTools = visionWithSearch["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(vTools.count, 1)
        XCTAssertNotNil(vTools[0]["googleSearch"])

        let visionWithoutSearch = GeminiVisionClient.buildRequestBody(jpeg: Data([0xFF, 0xD8]), question: "what?", googleSearch: false)
        XCTAssertNil(visionWithoutSearch["tools"])
    }
}

/// 假热点连接器：记录加入 / 离开次数，不碰真实 Wi-Fi
private final class MockHotspotConnector: HotspotConnector, @unchecked Sendable {
    private let lock = NSLock()
    private var _joined: [GlassesHotspot] = []
    private var _left: [GlassesHotspot] = []
    private let joinError: Swift.Error?
    private let joinSeconds: Double
    private let restores: Bool

    var joined: [GlassesHotspot] { lock.withLock { _joined } }
    var left: [GlassesHotspot] { lock.withLock { _left } }

    init(joinError: Swift.Error? = nil, joinSeconds: Double = 0, restores: Bool = true) {
        self.joinError = joinError
        self.joinSeconds = joinSeconds
        self.restores = restores
    }

    func join(_ hotspot: GlassesHotspot) async throws {
        lock.withLock { _joined.append(hotspot) }
        if joinSeconds > 0 { try await Task.sleep(for: .seconds(joinSeconds)) }
        if let joinError { throw joinError }
    }

    func leave(_ hotspot: GlassesHotspot) async -> Bool {
        lock.withLock { _left.append(hotspot) }
        return restores
    }
}

/// 眼镜热点（System 88/89）同步流程：任何结局都必须关闭热点并恢复本机网络
@MainActor
final class HotspotMediaSyncTests: XCTestCase {
    private let secret = "s3cret-pass"
    private let token = "00112233445566778899aabbccddeeff"
    private var tmpDir: URL!
    private var suiteName = ""
    private var link: MockGlassesLink!
    private var server: LocalMockHttpServer!
    private var store: LocalMediaStore!

    override func setUp() async throws {
        tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_ap_\(UUID().uuidString)")
        suiteName = "miglass.test.\(UUID().uuidString)"
        link = MockGlassesLink(token: Proto.fromHex(token)!)
        store = LocalMediaStore(baseDirectory: tmpDir)
        server = try LocalMockHttpServer { path, conn in
            switch path {
            case "/v1/filelists":
                let json = #"[{"identifier":"f1","fileName":"ok.jpg","url":"ok.jpg","mimeType":"image/jpeg","size":4,"md5sum":"","fileAdded":1767000000}]"#
                LocalMockHttpServer.sendResponse(conn, body: Data(json.utf8))
            case "/v1/files/ok.jpg":
                LocalMockHttpServer.sendResponse(conn, body: Data([1, 2, 3, 4]))
            default:
                LocalMockHttpServer.sendResponse(conn, status: "404 Not Found", body: Data())
            }
        }
    }

    override func tearDown() async throws {
        server.stop()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func makeConnectedModel(_ connector: MockHotspotConnector) async throws -> GlassesAppModel {
        let model = GlassesAppModel(
            phoneModel: "Test",
            defaults: UserDefaults(suiteName: suiteName)!,
            secretStore: MockSecretStore(),
            mediaStore: store,
            aiHistoryStore: AiHistoryStore(directory: tmpDir.appendingPathComponent("hist")),
            mediaSyncPort: server.port,
            hotspotConnector: connector
        )
        model.encryptKeyHex = token
        model.connect(using: link)
        let connected = await waitUntil { model.isConnected }
        XCTAssertTrue(connected)
        return model
    }

    private func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 50) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func sentCount(_ id: Int64) -> Int {
        link.sentEncryptedPackets.filter {
            guard let env = try? Proto.decode($0) else { return false }
            return Proto.scalar(env, 1) == 2 && Proto.scalar(env, 2) == id
        }.count
    }

    private func apReply(code: UInt64, gateway: String? = "127.0.0.1") -> Data {
        Proto.encode { w in
            w.uint(1, 2); w.uint(2, 88)
            w.message(4) { sys in
                sys.message(56) { r in
                    r.uint(1, code)
                    if let gateway {
                        r.message(2) { ap in
                            ap.string(1, "Glasses AP")
                            ap.string(2, self.secret)
                            ap.string(3, gateway)
                        }
                    }
                }
            }
        }
    }

    func testSyncOverHotspotDownloadsThenClosesHotspotAndRestoresNetwork() async throws {
        let connector = MockHotspotConnector()
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        let asked = await waitUntil { self.sentCount(88) == 1 }
        XCTAssertTrue(asked)
        model.ingestPacketForTesting(apReply(code: 0))

        let done = await waitUntil { !model.hasPendingMediaSyncWork }
        XCTAssertTrue(done)
        XCTAssertTrue(store.exists(name: "ok.jpg"))
        XCTAssertFalse(model.mediaSyncFailed)
        XCTAssertEqual(connector.joined, [GlassesHotspot(ssid: "Glasses AP", password: secret, gateway: "127.0.0.1")])
        XCTAssertEqual(connector.left, connector.joined)
        let closed = await waitUntil { self.sentCount(89) == 1 }
        XCTAssertTrue(closed)
        XCTAssertFalse(model.lastPacketDump.contains(secret), "报文 dump 不得出现热点密码")
        XCTAssertFalse(model.logs.contains { "\($0)".contains(secret) }, "日志不得出现热点密码")
    }

    func testJoinFailureStillClosesHotspotAndRestoresNetwork() async throws {
        let connector = MockHotspotConnector(joinError: HotspotError.notFound(ssid: "Glasses AP"), restores: false)
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        _ = await waitUntil { self.sentCount(88) == 1 }
        model.ingestPacketForTesting(apReply(code: 0))

        let done = await waitUntil { !model.hasPendingMediaSyncWork }
        XCTAssertTrue(done)
        XCTAssertTrue(model.mediaSyncFailed)
        XCTAssertEqual(connector.left.count, 1)
        let closed = await waitUntil { self.sentCount(89) == 1 }
        XCTAssertTrue(closed)
        XCTAssertTrue(model.mediaSyncStatus.contains("Wi-Fi"), "网络未恢复时必须提示手动重连")
    }

    func testCancelWhileJoiningWaitsForNetworkRestore() async throws {
        let connector = MockHotspotConnector(joinSeconds: 30)
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        _ = await waitUntil { self.sentCount(88) == 1 }
        model.ingestPacketForTesting(apReply(code: 0))
        let joining = await waitUntil { connector.joined.count == 1 }
        XCTAssertTrue(joining)

        await model.cancelMediaSyncAndRestoreNetwork()
        XCTAssertEqual(connector.left.count, 1)
        XCTAssertFalse(model.isSyncingMedia)
        XCTAssertFalse(model.hasPendingMediaSyncWork)
        let closed = await waitUntil { self.sentCount(89) == 1 }
        XCTAssertTrue(closed)
    }

    func testGlassesErrorCodeFailsWithoutTouchingNetwork() async throws {
        let connector = MockHotspotConnector()
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        _ = await waitUntil { self.sentCount(88) == 1 }
        model.ingestPacketForTesting(apReply(code: 4, gateway: nil))

        let done = await waitUntil { !model.hasPendingMediaSyncWork }
        XCTAssertTrue(done)
        XCTAssertTrue(model.mediaSyncFailed)
        XCTAssertTrue(model.mediaSyncStatus.contains(GlassesEvents.wifiApCodes[4]!))
        XCTAssertTrue(connector.joined.isEmpty)
    }

    func testNoReplyResendsOnceThenFailsAndLateReplyIsClosed() async throws {
        let connector = MockHotspotConnector()
        let model = try await makeConnectedModel(connector)
        model.hotspotReplyTimeoutSeconds = 0.2
        model.syncMediaFromGlasses()
        let done = await waitUntil { !model.hasPendingMediaSyncWork }
        XCTAssertTrue(done)
        XCTAssertTrue(model.mediaSyncFailed)
        XCTAssertEqual(sentCount(88), 2)
        XCTAssertTrue(connector.joined.isEmpty)

        XCTAssertEqual(sentCount(89), 0)
        model.ingestPacketForTesting(apReply(code: 0))
        let closed = await waitUntil { self.sentCount(89) == 1 }
        XCTAssertTrue(closed, "超时后迟到的热点必须立即关闭")
        XCTAssertTrue(connector.joined.isEmpty)
    }

    func testUnassignedGatewayRetriesAndCancelStillClosesHotspot() async throws {
        let connector = MockHotspotConnector()
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        _ = await waitUntil { self.sentCount(88) == 1 }
        model.ingestPacketForTesting(apReply(code: 0, gateway: "0.0.0.0"))
        let retried = await waitUntil { self.sentCount(88) == 2 }
        XCTAssertTrue(retried)
        XCTAssertTrue(connector.joined.isEmpty)

        await model.cancelMediaSyncAndRestoreNetwork()
        let closed = await waitUntil { self.sentCount(89) == 1 }
        XCTAssertTrue(closed, "热点已开启但网关未就绪时取消，也必须关闭热点")
    }

    func testDisconnectWhileWaitingFailsImmediately() async throws {
        let connector = MockHotspotConnector()
        let model = try await makeConnectedModel(connector)
        model.syncMediaFromGlasses()
        _ = await waitUntil { self.sentCount(88) == 1 }
        link.simulateUnexpectedDisconnect()
        let done = await waitUntil(seconds: 3) { !model.hasPendingMediaSyncWork }
        XCTAssertTrue(done, "断连后不应继续等到 15s 超时")
        XCTAssertTrue(model.mediaSyncFailed)
    }

    func testAr1SilentWhileSystemCoreRespondsFlagsOccupationAndClearsOnRecovery() async throws {
        let connector = MockHotspotConnector()
        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let localLink = MockGlassesLink(token: token)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar1_test_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "miglass.ar1.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let model = GlassesAppModel(
            phoneModel: "Test",
            defaults: UserDefaults(suiteName: suite)!,
            secretStore: MockSecretStore(),
            mediaStore: LocalMediaStore(baseDirectory: dir),
            aiHistoryStore: AiHistoryStore(directory: dir.appendingPathComponent("hist")),
            hotspotConnector: connector
        )
        model.encryptKeyHex = "00112233445566778899aabbccddeeff"
        model.ar1ProbeInitialDelaySeconds = 0.08
        model.ar1ProbeFollowupDelaySeconds = 0.08
        model.connect(using: localLink)

        let ready = await waitUntil { model.isConnected }
        XCTAssertTrue(ready)

        // 只注入小核 type=2 id=1 回包，不发任何 type=18/14/23
        let sysReply = Proto.encode { w in
            w.uint(1, 2); w.uint(2, 1)
        }
        model.ingestPacketForTesting(sysReply)

        let flagged = await waitUntil(seconds: 1.5) { model.isAr1ChannelSuspectedOccupied }
        XCTAssertTrue(flagged, "仅小核回包而 AR1 持续静默时应标记为疑似被其他设备占用")
        XCTAssertFalse(model.isAr1ChannelResponsive)

        // 应至少补发过一次 mediaSummary (type=18, id=14) 探测
        let sentSummary = localLink.sentEncryptedPackets.contains { pkt in
            guard let env = try? Proto.decode(pkt) else { return false }
            return Proto.scalar(env, 1) == 18 && Proto.scalar(env, 2) == 14
        }
        XCTAssertTrue(sentSummary, "探测期应自动补发一次 type=18 id=14 媒体统计探测")

        // 收到 AR1 的 type=18 回包后，立即恢复并清除警告
        let ar1Reply = Proto.encode { w in
            w.uint(1, 18); w.uint(2, 16)
        }
        model.ingestPacketForTesting(ar1Reply)
        XCTAssertTrue(model.isAr1ChannelResponsive)
        XCTAssertFalse(model.isAr1ChannelSuspectedOccupied)

        model.disconnect()
        XCTAssertFalse(model.isAr1ChannelResponsive)
        XCTAssertFalse(model.isAr1ChannelSuspectedOccupied)
    }

    func testAr1ResponsiveImmediatelyDoesNotFlagOccupation() async throws {
        let connector = MockHotspotConnector()
        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let localLink = MockGlassesLink(token: token)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar1_ok_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "miglass.ar1ok.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let model = GlassesAppModel(
            phoneModel: "Test",
            defaults: UserDefaults(suiteName: suite)!,
            secretStore: MockSecretStore(),
            mediaStore: LocalMediaStore(baseDirectory: dir),
            aiHistoryStore: AiHistoryStore(directory: dir.appendingPathComponent("hist")),
            hotspotConnector: connector
        )
        model.encryptKeyHex = "00112233445566778899aabbccddeeff"
        model.ar1ProbeInitialDelaySeconds = 0.08
        model.ar1ProbeFollowupDelaySeconds = 0.08
        model.connect(using: localLink)

        let ready = await waitUntil { model.isConnected }
        XCTAssertTrue(ready)

        model.ingestPacketForTesting(Proto.encode { w in w.uint(1, 2); w.uint(2, 1) })
        model.ingestPacketForTesting(Proto.encode { w in w.uint(1, 18); w.uint(2, 21) })
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertTrue(model.isAr1ChannelResponsive)
        XCTAssertFalse(model.isAr1ChannelSuspectedOccupied)
        model.disconnect()
    }
}
