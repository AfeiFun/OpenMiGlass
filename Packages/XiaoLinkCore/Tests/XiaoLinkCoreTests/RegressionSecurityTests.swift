import Foundation
import Network
import XCTest
@testable import XiaoLinkCore

final class RegressionSecurityTests: XCTestCase {

    @MainActor
    private func makeIsolatedModel(phoneModel: String, defaults: UserDefaults, secretStore: SecretStore = InMemorySecretStore()) -> GlassesAppModel {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("miglass_reg_\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }
        return GlassesAppModel(
            phoneModel: phoneModel,
            defaults: defaults,
            secretStore: secretStore,
            mediaStore: LocalMediaStore(baseDirectory: tmp.appendingPathComponent("media")),
            aiHistoryStore: AiHistoryStore(directory: tmp.appendingPathComponent("hist"))
        )
    }

    // P0-1 & P0-7: MainActor 启动视频预览不崩溃，且敏感信息存入 SecretStore 而非 UserDefaults
    @MainActor
    func testAppModelStartVideoChatAndSecretPersistence() async throws {
        let suiteName = "RegressionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 模拟旧版明文遗留，验证自动迁移并清除
        defaults.set("00112233445566778899aabbccddeeff", forKey: "glasses_token")
        defaults.set("secret-wifi-pwd", forKey: "wifi_pwd")

        let secretStore = InMemorySecretStore()
        let model = makeIsolatedModel(phoneModel: "TestMac", defaults: defaults, secretStore: secretStore)

        XCTAssertNil(defaults.string(forKey: "glasses_token"))
        XCTAssertNil(defaults.string(forKey: "wifi_pwd"))
        XCTAssertEqual(secretStore.load(account: "glasses_encrypt_key"), "00112233445566778899aabbccddeeff")
        XCTAssertEqual(secretStore.load(account: "glasses_wifi_password"), "secret-wifi-pwd")

        // 启动预览模式（以前这里会在后台队列调用 MainActor.assumeIsolated 导致 SIGTRAP 必崩）
        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        try await Task.sleep(for: .milliseconds(150))
        model.stopVideoChat()
        try await Task.sleep(for: .milliseconds(100))

        // 验证 API Key 写入 SecretStore 而 UserDefaults 中为 ""
        model.aiSettings.apiKey = "test-user-api-key-123"
        XCTAssertEqual(secretStore.load(account: "gemini_api_key"), "test-user-api-key-123")
        let storedJson = try XCTUnwrap(defaults.data(forKey: "ai_settings_json"))
        let decoded = try JSONDecoder().decode(AiSettingsConfig.self, from: storedJson)
        XCTAssertEqual(decoded.apiKey, "")
    }

    // P0-2: ephemeral session cookieStorage 能正常存取 Cookie（裸 HTTPCookieStorage() 不能）
    func testEphemeralCookieStoragePersistsCookies() {
        let cfg = URLSessionConfiguration.ephemeral
        let storage = cfg.httpCookieStorage
        XCTAssertNotNil(storage)
        let cookie = HTTPCookie(properties: [
            .name: "serviceToken",
            .value: "abc123",
            .domain: ".xiaomi.com",
            .path: "/",
            .secure: "TRUE",
        ])!
        storage?.setCookie(cookie)
        XCTAssertEqual(storage?.cookies?.first(where: { $0.name == "serviceToken" })?.value, "abc123")
    }

    // P0-3 & P1-12: RtmpServer.stop() 后立刻置 nil 也能彻底释放端口，二次启动监听同一端口成功
    func testRtmpServerStopImmediatelyDropsPortAndRebinds() throws {
        let ready1 = expectation(description: "server1 ready")
        var server1: RtmpServer? = RtmpServer(port: 0, callbacks: RtmpServer.Callbacks(
            onReady: { _ in ready1.fulfill() }
        ))
        try server1?.start()
        wait(for: [ready1], timeout: 3.0)
        let port = try XCTUnwrap(server1?.boundPort)
        XCTAssertGreaterThan(port, 0)

        // 调用 stop 后立刻置 nil（之前 [weak self] 会导致 listener 永远不 cancel，二次绑定报 Address already in use）
        server1?.stop()
        server1 = nil

        // 给 NWListener 短暂时间完成异步 cancel
        Thread.sleep(forTimeInterval: 0.25)

        let ready2 = expectation(description: "server2 ready on same port")
        let server2 = RtmpServer(port: port, callbacks: RtmpServer.Callbacks(
            onReady: { bound in
                if bound == port { ready2.fulfill() }
            }
        ))
        try server2.start()
        wait(for: [ready2], timeout: 3.0)
        server2.stop()
    }

    // P0-4: AacAudioDecoder 解码 <=14B 内联小帧（如 6 字节静音帧）不产生悬空指针崩溃
    func testAacAudioDecoderHandlesTinyInlineFramesSafely() {
        let decoder = AacAudioDecoder(onPcm: { _ in })
        // AAC-LC 48kHz stereo AudioSpecificConfig: 0x11 0x90 -> FLV tag: [0xAF, 0x00, 0x11, 0x90]
        decoder.feed(tag: Data([0xAF, 0x00, 0x11, 0x90]))
        // 发送 20 帧 6 字节极小静音帧（Swift Data 内联存储）
        let tinyFrame = Data([0xAF, 0x01, 0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C])
        for _ in 0..<20 {
            decoder.feed(tag: tinyFrame)
        }
        Thread.sleep(forTimeInterval: 0.15)
        decoder.reset()
    }

    // P0-5: AMF0 深度恶意嵌套不触发栈溢出
    func testAmf0DeepNestingDoesNotCrash() {
        // 500 层嵌套对象：每层 0x03 0x00 0x01 'a'
        var malicious = Data()
        for _ in 0..<500 {
            malicious.append(contentsOf: [0x03, 0x00, 0x01, 0x61])
        }
        let decoded = Amf0.decode(malicious)
        XCTAssertTrue(decoded.isEmpty)

        // 畸形严格数组声称 65536 个元素但只有 1 字节
        let badArray = Data([0x0A, 0x00, 0x01, 0x00, 0x00, 0x05])
        let decodedArray = Amf0.decode(badArray)
        XCTAssertTrue(decodedArray.isEmpty)
    }

    // P1-1 & P1-13: WearTransport 首个版本探测帧重传 + 乱码前导重同步 + 超过最大重传次数返回 false
    func testWearTransportRetriesInitialProbeAndEnforcesMaxRetries() throws {
        var sent: [Data] = []
        let t = WearTransport(
            send: { sent.append($0) },
            onMessage: { _, _, _ in },
            onReady: { _ in }
        )
        try t.start()
        XCTAssertEqual(sent.count, 1)
        // 握手前 retryPending 必须重发探测帧（修复前 startFrame 为 nil，什么都不发）
        XCTAssertTrue(t.retryPending())
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0], sent[1])

        // 喂入前导垃圾字节 + V1 版本号 2.0 响应，验证线性重同步
        var garbage = Data(repeating: 0xAA, count: 100)
        garbage.append(WearTransport.v1Frame(channel: 0, opcode: 0, sequence: 0, dataType: 0, payload: Data([2, 0])))
        try t.receive(garbage)
        XCTAssertEqual(t.version, "2.0")

        // 完成 L1 协商
        let cfgReply = Data([2, 2, 2, 0, 0x00, 0x10]) // type=2 (MPS), len=2, value=4096
        try t.receive(WearTransport.l1Frame(type: 2, sequence: 0, payload: cfgReply))
        XCTAssertTrue(t.ready)

        // 发送一条消息且永远不回 ACK，验证 5 次重传后第 6 次返回 false
        try t.sendMessage(Data([1, 2, 3]), encrypted: false)
        for _ in 0..<5 {
            XCTAssertTrue(t.retryPending())
        }
        XCTAssertFalse(t.retryPending())
    }

    // 真机实测回归：O95 BLE GATT (FE95 005F/005E) 跳过 V1 探测帧，直接收发 V2 L1 Start Config 并解析版本 3.1.65
    func testWearTransportBleDirectV2HandshakeMatchesRealO95Hardware() throws {
        var sent: [Data] = []
        var readyVersion: String?
        let t = WearTransport(
            mtu: 495,
            skipV1Probe: true,
            send: { sent.append($0) },
            onMessage: { _, _, _ in },
            onReady: { readyVersion = $0 }
        )
        try t.start()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0], WearTransport.v2StartFrame())

        // 真实 O95 眼镜在 FE95/005E 返回的 30 字节 L1 Config Reply
        let realO95Reply = Proto.fromHex("a5a502001600c15702010300030141020200008003020003000402007017")!
        try t.receive(realO95Reply)
        XCTAssertTrue(t.ready)
        XCTAssertTrue(t.isV2)
        XCTAssertEqual(readyVersion, "3.1.65")
    }

    // P1-11: RtmpServer 校验 expectedStream，拒绝错误流名并保留正常流
    func testRtmpServerRejectsUnauthorizedStreamName() throws {
        let readyExp = expectation(description: "rtmp ready")
        let publishExp = expectation(description: "authorized publish")
        var publishedStream: String?

        let server = RtmpServer(port: 0, expectedStream: "secret_token_xyz", callbacks: RtmpServer.Callbacks(
            onReady: { _ in readyExp.fulfill() },
            onPublish: { _, _, stream in
                publishedStream = stream
                publishExp.fulfill()
            }
        ))
        try server.start()
        wait(for: [readyExp], timeout: 3.0)
        defer { server.stop() }

        let port = server.boundPort

        // 客户端 1 使用错误流名推流（应被拒绝，不触发 onPublish）
        sendRtmpPublish(port: port, streamName: "wrong_stream")
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertNil(publishedStream)

        // 客户端 2 使用正确流名推流（应成功）
        sendRtmpPublish(port: port, streamName: "secret_token_xyz")
        wait(for: [publishExp], timeout: 3.0)
        XCTAssertEqual(publishedStream, "secret_token_xyz")
    }

    // P1-6: WearSession close() 之后再调用 start() 不能复活，且 .failed 后 close() 不覆盖失败状态
    func testWearSessionCannotRestartAfterCloseAndPreservesFailedState() {
        let closedExp = expectation(description: "closed")
        var states: [WearSession.State] = []
        let session = WearSession(
            token: Data(repeating: 1, count: 16),
            write: { _ in },
            callbacks: WearSession.Callbacks(
                onState: { state, _ in
                    states.append(state)
                    if state == .closed { closedExp.fulfill() }
                }
            )
        )
        session.close()
        wait(for: [closedExp], timeout: 2.0)
        session.start()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(states.last, .closed)

        // 验证 .failed 后调用 close() 不被覆盖成 .closed
        let failedExp = expectation(description: "failed")
        var failedStates: [WearSession.State] = []
        let failSession = WearSession(
            token: Data(repeating: 1, count: 16),
            write: { _ in },
            callbacks: WearSession.Callbacks(
                onState: { state, _ in
                    failedStates.append(state)
                    if state == .failed { failedExp.fulfill() }
                }
            )
        )
        failSession.start()
        // 喂入非法 SPP 长度帧触发 .failed
        failSession.receive(Data([0xBA, 0xDC, 0xFE, 0x00, 0x80, 0x01, 0x00, 0x00, 0x00, 0x00, 0xEF]))
        wait(for: [failedExp], timeout: 2.0)
        failSession.close()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(failedStates.last, .failed)
    }

    // 复审回归 1 & 2: 假链路模拟完整握手 + 开启视频预览 + disconnect() -> 断言 liveStop 已写出且链路 close() 确实执行
    @MainActor
    func testDisconnectFlushesLiveStopAndClosesLink() async throws {
        let suiteName = "DisconnectFlush.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let token = Data((0..<16).map { UInt8($0 + 1) })
        let link = MockSimulatedGlassesLink(token: token)
        let model = makeIsolatedModel(phoneModel: "TestMac", defaults: defaults)
        model.encryptKeyHex = token.map { String(format: "%02x", $0) }.joined()
        model.connect(using: link)

        // 等待鉴权完成进入 ready
        for _ in 0..<40 {
            if model.isConnected { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.isConnected)

        // 启动视频预览（不需外部设备推流，仅需监听就绪并进入活跃状态）
        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        for _ in 0..<40 {
            if model.videoChat.isActive { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.videoChat.isActive)

        // 执行断开，等待 liveStop 刷出与延迟关闭完成
        model.disconnect()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(link.didClose, "disconnect() 必须真正调用底层链路 close()")
        XCTAssertTrue(link.receivedLiveStop, "disconnect() 前必须将 liveStop 指令送达底层链路")
    }

    // 复审回归 3: AI 语音通道分片 JPEG（type=3）重组后必须正确投递给助手（避免先 reset 清零 aiImageType）
    @MainActor
    func testAiImageReassemblyDeliversJpegToAssistant() {
        let suiteName = "AiImg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = makeIsolatedModel(phoneModel: "TestMac", defaults: defaults)
        var delivered: Data?
        model.onTestAiImageDelivered = { delivered = $0 }

        let fakeJpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let total = UInt32(fakeJpeg.count)

        // 第一片 type = 3（头部 12 字节 + 前 6 字节 JPEG）
        var pkt1 = Data([
            0x00, 0x02, 0x00, 0x00,
            0x00, 0x03, // type = 3
            UInt8((total >> 24) & 0xFF), UInt8((total >> 16) & 0xFF), UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF),
            0x00, 0x00,
        ])
        pkt1.append(fakeJpeg.prefix(6))

        // 续片 type = 4（头部 12 字节 + 后 6 字节 JPEG）
        var pkt2 = Data([
            0x00, 0x02, 0x00, 0x00,
            0x00, 0x04, // continuation chunk
            UInt8((total >> 24) & 0xFF), UInt8((total >> 16) & 0xFF), UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF),
            0x00, 0x00,
        ])
        pkt2.append(fakeJpeg.suffix(6))

        model.ingestVoiceForTesting(pkt1)
        XCTAssertNil(delivered)
        model.ingestVoiceForTesting(pkt2)
        XCTAssertEqual(delivered, fakeJpeg)
    }

    // 复审回归 4: RtmpServer.stop(completion:) 后立即重绑同一端口 5/5 成功；LiveVideoChat 前台恢复不崩不断
    func testRtmpServerStopCompletionAllowsImmediateRebind() throws {
        var port: UInt16 = 0
        for round in 0..<5 {
            let readyExp = expectation(description: "ready \(round)")
            let server = RtmpServer(port: port, callbacks: RtmpServer.Callbacks(
                onReady: { bound in
                    port = bound
                    readyExp.fulfill()
                }
            ))
            try server.start()
            wait(for: [readyExp], timeout: 3.0)

            let stopExp = expectation(description: "stop \(round)")
            server.stop {
                stopExp.fulfill()
            }
            wait(for: [stopExp], timeout: 3.0)
        }
    }

    @MainActor
    func testLiveVideoChatForegroundResumeStaysAlive() async throws {
        let suiteName = "FgResume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let token = Data((0..<16).map { UInt8($0 + 2) })
        let link = MockSimulatedGlassesLink(token: token)
        let model = makeIsolatedModel(phoneModel: "TestiPhone", defaults: defaults)
        model.encryptKeyHex = token.map { String(format: "%02x", $0) }.joined()
        model.connect(using: link)
        for _ in 0..<40 {
            if model.isConnected { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.isConnected)

        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        for _ in 0..<40 {
            if model.videoChat.isActive && link.liveStartCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.videoChat.isActive)

        // 场景 A：后台挂起期间监听报 .failed(ECONNABORTED) + 眼镜通过 BLE 上报 liveStatus 2(已停止) 与 5(RTMP 失败)
        // 会话绝不能终止，回到前台自动重建监听、重发 liveStart，且 1935 端口实际可连
        let initialStarts = link.liveStartCount
        XCTAssertGreaterThanOrEqual(initialStarts, 1)

        model.notifyVideoChatEnteredBackground()
        try await Task.sleep(for: .milliseconds(50))
        model.simulateRtmpListenerFailureForTesting("ECONNABORTED (background socket reclaimed)")
        model.simulateLiveStatusForTesting(code: 5)
        model.simulateLiveStatusForTesting(code: 2)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(model.videoChat.isActive, "后台监听失效及瞬态状态码 2/5 不应终止视频会话")
        XCTAssertNil(model.videoChat.error)

        model.resumeVideoChatAfterForeground()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(model.videoChat.isActive, "回前台重建监听后会话应保持活跃")
        XCTAssertNil(model.videoChat.error)
        XCTAssertGreaterThan(link.liveStartCount, initialStarts, "回前台重建后应向眼镜重新下发 liveStart")
        XCTAssertTrue(canConnectTcp(port: RtmpServer.defaultPort), "回前台重建后 RTMP :1935 端口必须实际可连接")

        model.disconnect()
        try await Task.sleep(for: .milliseconds(200))
    }

    // 独立全新会话测试 P1-b：经历后台返回前台时必须重建并立即开启宽限期，抵御迟到的状态码 5
    @MainActor
    func testForegroundResumeRebuildsAndIgnoresLateCode5() async throws {
        let suiteName = "FgRebuildCode5.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let token = Data((0..<16).map { UInt8($0 + 4) })
        let link = MockSimulatedGlassesLink(token: token)
        let model = makeIsolatedModel(phoneModel: "TestiPhone", defaults: defaults)
        model.encryptKeyHex = token.map { String(format: "%02x", $0) }.joined()
        model.connect(using: link)
        for _ in 0..<40 {
            if model.isConnected { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.isConnected)

        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        for _ in 0..<40 {
            if model.videoChat.isActive && link.liveStartCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let initialStarts = link.liveStartCount
        XCTAssertGreaterThanOrEqual(initialStarts, 1)

        // 全新会话（无任何前置宽限期）：进后台 -> 回前台 -> 立刻注入迟到的状态码 5
        model.notifyVideoChatEnteredBackground()
        try await Task.sleep(for: .milliseconds(50))
        model.resumeVideoChatAfterForeground()
        model.simulateLiveStatusForTesting(code: 5)
        try await Task.sleep(for: .milliseconds(350))

        XCTAssertTrue(model.videoChat.isActive, "回前台后立刻到达的状态码 5 不得误杀会话")
        XCTAssertNil(model.videoChat.error)
        XCTAssertGreaterThan(link.liveStartCount, initialStarts, "回前台必须真正重建并重发 liveStart")
        XCTAssertTrue(canConnectTcp(port: RtmpServer.defaultPort))

        model.disconnect()
        try await Task.sleep(for: .milliseconds(200))
    }

    // 独立全新会话测试 P2：重建途中再次切入后台时，不得在后台启动监听或 25s 看门狗；再次回到前台后才重建
    @MainActor
    func testReEnteringBackgroundDuringRebuildDefersListenerUntilForeground() async throws {
        let suiteName = "ReBgRebuild.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let token = Data((0..<16).map { UInt8($0 + 5) })
        let link = MockSimulatedGlassesLink(token: token)
        let model = makeIsolatedModel(phoneModel: "TestiPhone", defaults: defaults)
        model.encryptKeyHex = token.map { String(format: "%02x", $0) }.joined()
        model.connect(using: link)
        for _ in 0..<40 {
            if model.isConnected { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.isConnected)

        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        for _ in 0..<40 {
            if model.videoChat.isActive && link.liveStartCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let startsBefore = link.liveStartCount
        XCTAssertGreaterThanOrEqual(startsBefore, 1)

        // 进后台 -> 回前台（触发异步停止旧监听） -> 立刻再次切后台
        model.notifyVideoChatEnteredBackground()
        try await Task.sleep(for: .milliseconds(50))
        model.resumeVideoChatAfterForeground()
        model.notifyVideoChatEnteredBackground()
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertTrue(model.videoChat.isActive)
        XCTAssertEqual(link.liveStartCount, startsBefore, "重建途中再次切后台时不应在后台拉起新监听与重发 liveStart")

        // 真正回到前台后再恢复监听
        model.resumeVideoChatAfterForeground()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(model.videoChat.isActive)
        XCTAssertGreaterThan(link.liveStartCount, startsBefore, "再次回到前台后应正常重建并重发 liveStart")
        XCTAssertTrue(canConnectTcp(port: RtmpServer.defaultPort))

        model.disconnect()
        try await Task.sleep(for: .milliseconds(200))
    }

    // 独立全新会话测试 P1-a：前台监听失效后 0.25s 重试延迟窗口内到达状态码 5，不得误杀会话且能成功重建
    @MainActor
    func testForegroundListenerFailureRetryWindowIgnoresCode5() async throws {
        let suiteName = "FgRetryWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let token = Data((0..<16).map { UInt8($0 + 3) })
        let link = MockSimulatedGlassesLink(token: token)
        let model = makeIsolatedModel(phoneModel: "TestiPhone", defaults: defaults)
        model.encryptKeyHex = token.map { String(format: "%02x", $0) }.joined()
        model.connect(using: link)
        for _ in 0..<40 {
            if model.isConnected { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.isConnected)

        model.selectedLocalIp = "127.0.0.1"
        model.startVideoChat(previewOnly: true)
        for _ in 0..<40 {
            if model.videoChat.isActive && link.liveStartCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.videoChat.isActive)
        let startsBefore = link.liveStartCount

        // 全新会话（无任何前置宽限期）直接触发前台 .failed，80ms 后注入状态码 5
        model.simulateRtmpListenerFailureForTesting("ECONNABORTED (fresh foreground)")
        try await Task.sleep(for: .milliseconds(80))
        model.simulateLiveStatusForTesting(code: 5)
        try await Task.sleep(for: .milliseconds(450))

        XCTAssertTrue(model.videoChat.isActive, "0.25s 重试延迟窗口内到达的状态码 5 不得误杀会话")
        XCTAssertNil(model.videoChat.error)
        XCTAssertGreaterThan(link.liveStartCount, startsBefore)
        XCTAssertTrue(canConnectTcp(port: RtmpServer.defaultPort))

        model.disconnect()
        try await Task.sleep(for: .milliseconds(150))
    }

    // 复审回归 5: GlassesEvents 双语切换生效
    func testGlassesEventsBilingualLocalization() {
        let saved = L10n.language
        defer { L10n.language = saved }

        L10n.language = .zhHans
        XCTAssertEqual(GlassesEvents.wifiCodes[0], "已连接")
        XCTAssertEqual(GlassesEvents.liveCodes[5], "RTMP 连接失败")

        L10n.language = .en
        XCTAssertEqual(GlassesEvents.wifiCodes[0], "Connected")
        XCTAssertEqual(GlassesEvents.liveCodes[5], "RTMP Connect Failed")
        XCTAssertTrue(GlassesEvents.Event.liveStatus(code: 5, rtspUrl: nil).summary.contains("RTMP Connect Failed"))
    }

    // MARK: - Mock Simulated Glasses BluetoothLink

    private final class MockSimulatedGlassesLink: BluetoothLink, @unchecked Sendable {
        let displayName = "Mock Glasses"
        let address = "AA:BB:CC:DD:EE:FF"
        let transportKind: BluetoothTransportKind = .classicSPP

        private let token: Data
        private let lock = NSLock()
        private var onBytes: (@Sendable (Data) -> Void)?
        private var keys: WearCrypto.Keys?
        private var deviceSeq = 0
        private var _didClose = false
        private var _receivedLiveStop = false
        private var _liveStartCount = 0
        private let deviceRandom = Data((0..<16).map { UInt8(0xA0 + $0) })

        var didClose: Bool { lock.withLock { _didClose } }
        var receivedLiveStop: Bool { lock.withLock { _receivedLiveStop } }
        var liveStartCount: Int { lock.withLock { _liveStartCount } }

        init(token: Data) { self.token = token }

        func open(onBytes: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (Swift.Error?) -> Void) async throws {
            lock.withLock { self.onBytes = onBytes }
        }

        func write(_ data: Data) throws {
            let b = [UInt8](data)
            // 1. V1 版本探测帧 -> 回复 2.0
            if b.count >= 3 && b[0] == 0xBA && b[1] == 0xDC && b[2] == 0xFE {
                let verReply = WearTransport.v1Frame(channel: 0, opcode: 0, sequence: 0, dataType: 0, payload: Data([2, 0]))
                deliver(verReply)
                return
            }
            // 2. V2 L1 帧
            guard b.count >= 8 && b[0] == 0xA5 && b[1] == 0xA5 else { return }
            let type = Int(b[2] & 15)
            let seq = Int(b[3])
            let payload = Data(b[8...])

            if type == 2 && payload.first == 1 {
                let cfgReply = Data([2, 2, 2, 0, 0x00, 0x40]) // MPS 16384
                deliver(WearTransport.l1Frame(type: 2, sequence: 0, payload: cfgReply))
                return
            }
            guard type == 3, payload.count >= 2 else { return }
            // 先回复 ACK
            deliver(WearTransport.l1Frame(type: 1, sequence: seq, payload: Data()))

            let encrypted = (payload[payload.startIndex + 1] == 2)
            let body = Data(payload.dropFirst(2))
            if !encrypted {
                handleAuthPlain(body)
            } else if let k = lock.withLock({ keys }),
                      let plain = try? WearCrypto.ctr(key: k.appKey, data: body),
                      let env = try? Proto.decode(plain),
                      Proto.scalar(env, 1) == 23, Proto.scalar(env, 2) == 46,
                      let ic = Proto.bytes(env, 25).flatMap({ try? Proto.decode($0) }),
                      let live = Proto.bytes(ic, 34).flatMap({ try? Proto.decode($0) }) {
                let cmd = Proto.scalar(live, 1)
                if cmd == 1 {
                    lock.withLock { _liveStartCount += 1 }
                } else if cmd == 2 {
                    // type=23 id=46 field 34 cmd=2 即 liveStop
                    lock.withLock { _receivedLiveStop = true }
                }
            }
        }

        func close() {
            lock.withLock {
                _didClose = true
                onBytes = nil
            }
        }

        private func handleAuthPlain(_ packet: Data) {
            guard let env = try? Proto.decode(packet),
                  let id = Proto.scalar(env, 2),
                  let acc = Proto.bytes(env, 3).flatMap({ try? Proto.decode($0) }) else { return }
            if id == 26, let vBytes = Proto.bytes(acc, 30), let v = try? Proto.decode(vBytes), let appRandom = Proto.bytes(v, 1) {
                guard let derived = try? WearCrypto.derive(token: token, appRandom: appRandom, deviceRandom: deviceRandom) else { return }
                lock.withLock { self.keys = derived }
                var devPlusApp = Data(deviceRandom)
                devPlusApp.append(appRandom)
                let devSign = WearCrypto.hmac(key: derived.deviceKey, input: devPlusApp)
                let reply = Proto.encode { w in
                    w.uint(1, 1); w.uint(2, 26)
                    w.message(3) { a in
                        a.message(31) { m in m.bytes(1, deviceRandom); m.bytes(2, devSign) }
                    }
                }
                sendV2Plain(reply)
            } else if id == 27 {
                let confirm = Proto.encode { w in
                    w.uint(1, 1); w.uint(2, 27)
                    w.message(3) { a in a.message(33) { m in m.uint(1, 1) } }
                }
                sendV2Plain(confirm)
            }
        }

        private func sendV2Plain(_ payload: Data) {
            let seq = lock.withLock { () -> Int in
                let s = deviceSeq
                deviceSeq = (deviceSeq + 1) & 0xFF
                return s
            }
            var l2 = Data([1, 1])
            l2.append(payload)
            deliver(WearTransport.l1Frame(type: 3, sequence: seq, payload: l2))
        }

        private func deliver(_ frame: Data) {
            let cb = lock.withLock { onBytes }
            DispatchQueue.global().async { cb?(frame) }
        }
    }

    // MARK: - Helper

    private func canConnectTcp(port: UInt16) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var connected = false
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "test.tcp.probe.\(port)")
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connected = true
                conn.cancel()
                sem.signal()
            case .failed:
                conn.cancel()
                sem.signal()
            default:
                break
            }
        }
        conn.start(queue: q)
        _ = sem.wait(timeout: .now() + 2.0)
        conn.cancel()
        return connected
    }

    private func sendRtmpPublish(port: UInt16, streamName: String) {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "test.rtmp.client.\(streamName)")
        conn.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            var c0c1 = Data([3])
            c0c1.append(Data(repeating: 0, count: 1536))
            conn.send(content: c0c1, completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 3073, maximumLength: 65536) { data, _, _, _ in
                    guard let data, data.count >= 1537 else { return }
                    let s1 = data.subdata(in: 1..<1537)
                    var out = Data()
                    out.append(s1) // C2
                    out.append(Self.makeChunk0(csid: 3, type: 20, streamId: 0, payload: Amf0.encode(["connect", 1.0, ["app": "live"] as [String: Any?]])))
                    out.append(Self.makeChunk0(csid: 3, type: 20, streamId: 0, payload: Amf0.encode(["createStream", 2.0, nil])))
                    out.append(Self.makeChunk0(csid: 8, type: 20, streamId: 1, payload: Amf0.encode(["publish", 3.0, nil, streamName, "live"])))
                    conn.send(content: out, completion: .contentProcessed { _ in })
                }
            })
        }
        conn.start(queue: q)
    }

    private static func makeChunk0(csid: UInt8, type: UInt8, streamId: UInt32, payload: Data) -> Data {
        var out = Data()
        out.append(csid)
        out.append(contentsOf: [0, 0, 0])
        out.append(UInt8((payload.count >> 16) & 0xFF))
        out.append(UInt8((payload.count >> 8) & 0xFF))
        out.append(UInt8(payload.count & 0xFF))
        out.append(type)
        out.append(UInt8(streamId & 0xFF))
        out.append(UInt8((streamId >> 8) & 0xFF))
        out.append(UInt8((streamId >> 16) & 0xFF))
        out.append(UInt8((streamId >> 24) & 0xFF))
        let bytes = [UInt8](payload)
        var p = 0
        while p < bytes.count {
            if p > 0 { out.append(0xC0 | csid) }
            let n = min(128, bytes.count - p)
            out.append(contentsOf: bytes[p..<(p + n)])
            p += n
        }
        return out
    }
}
