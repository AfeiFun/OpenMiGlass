import Foundation
import Network
import XCTest
@testable import XiaoLinkCore

/// 除纯函数断言外，全部走真实 127.0.0.1 TCP，不依赖 mDNS
@MainActor
final class DeviceHandoffTests: XCTestCase {
    private nonisolated static let keyHex = "00112233445566778899aabbccddeeff"
    private nonisolated static let otherKeyHex = "ffeeddccbbaa99887766554433221100"
    private nonisolated static let fixedNow: Int64 = 1_700_000_000

    /// 记录宿主回调
    private final class ReleaseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _names: [String] = []
        var names: [String] { lock.withLock { _names } }
        func record(_ name: String) { lock.withLock { _names.append(name) } }
    }

    private func makeServer(
        keyHex: String = DeviceHandoffTests.keyHex,
        recorder: ReleaseRecorder,
        releaseDelay: Duration = .zero
    ) async throws -> (coordinator: DeviceHandoffCoordinator, port: NWEndpoint.Port) {
        let server = DeviceHandoffCoordinator(deviceName: "Test Mac", platform: "macOS")
        server.now = { Self.fixedNow }
        let port = await server.startLoopbackForTesting(encryptKeyHexProvider: { keyHex }) { name in
            if releaseDelay > .zero { try? await Task.sleep(for: releaseDelay) }
            recorder.record(name)
        }
        addTeardownBlock { @MainActor in server.stop() }
        return (server, try XCTUnwrap(port, "本地监听未就绪"))
    }

    /// 以指定密钥签名、但不开启监听的请求方
    private func makeClient(keyHex: String = DeviceHandoffTests.keyHex, name: String = "Test iPhone") async -> DeviceHandoffCoordinator {
        let client = DeviceHandoffCoordinator(deviceName: name, platform: "iOS")
        client.now = { Self.fixedNow }
        _ = await client.startLoopbackForTesting(encryptKeyHexProvider: { keyHex }) { _ in }
        addTeardownBlock { @MainActor in client.stop() }
        return client
    }

    private func loopback(_ port: NWEndpoint.Port) -> NWEndpoint {
        .hostPort(host: .ipv4(.loopback), port: port)
    }

    private func signedRequest(
        keyHex: String = DeviceHandoffTests.keyHex,
        fromPeerId: String = "11111111-2222-3333-4444-555555555555",
        ts: Int64 = DeviceHandoffTests.fixedNow,
        nonce: String = HandoffAuth.randomNonce()
    ) throws -> HandoffRequest {
        let key = try XCTUnwrap(HandoffAuth.rawKey(fromHex: keyHex))
        return .signedRelease(key: key, fromPeerId: fromPeerId, fromName: "Test iPhone", ts: ts, nonce: nonce)
    }

    /// 裸 TCP 发送任意字节并读取一行回复，用于构造协调器自身不会发出的非法请求
    private func sendRaw(_ payload: Data, to port: NWEndpoint.Port) async throws -> HandoffResponse {
        let connection = NWConnection(to: loopback(port), using: .tcp)
        connection.start(queue: .main)
        defer { connection.cancel() }
        connection.send(content: payload, completion: .contentProcessed { _ in })
        var buffer = Data()
        while !buffer.contains(0x0A) {
            let chunk: Data? = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    if let error { cont.resume(throwing: error) } else { cont.resume(returning: data) }
                }
            }
            guard let chunk, !chunk.isEmpty else { break }
            buffer.append(chunk)
        }
        XCTAssertEqual(buffer.last, 0x0A, "回复必须是以换行结尾的单行 JSON")
        return try JSONDecoder().decode(HandoffResponse.self, from: buffer)
    }

    // MARK: - 1. 正确签名

    func testValidReleaseTriggersCallbackAndRepliesOk() async throws {
        let recorder = ReleaseRecorder()
        let (server, port) = try await makeServer(recorder: recorder)

        let response = try await sendRaw(signedRequest().encodedLine(), to: port)

        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.peerId, server.peerId)
        XCTAssertEqual(response.name, "Test Mac")
        XCTAssertEqual(recorder.names, ["Test iPhone"])
    }

    /// 签名格式是跨端协议，独立按规范重算一遍，防止两端同时改错仍互相通过
    func testSignatureFollowsDocumentedLayout() throws {
        let request = try signedRequest(nonce: "0123456789abcdef0123456789abcdef")
        let key = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        let message = "release|11111111-2222-3333-4444-555555555555|1700000000|0123456789abcdef0123456789abcdef"
        let expected = WearCrypto.hmac(key: key, input: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(request.sig, expected)

        let line = try request.encodedLine()
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["action", "fromPeerId", "fromName", "ts", "nonce", "sig"])
    }

    // MARK: - 2. 错误密钥 / 篡改

    func testWrongKeyOrTamperedPayloadIsRejected() async throws {
        let recorder = ReleaseRecorder()
        let (server, port) = try await makeServer(recorder: recorder)

        var tamperedPeer = try signedRequest()
        tamperedPeer.fromPeerId = "99999999-2222-3333-4444-555555555555"
        var tamperedTs = try signedRequest()
        tamperedTs.ts += 1
        var tamperedNonce = try signedRequest()
        tamperedNonce.nonce = HandoffAuth.randomNonce()
        var tamperedAction = try signedRequest()
        tamperedAction.action = "forget"
        var emptySig = try signedRequest()
        emptySig.sig = ""

        let payloads: [(String, Data)] = [
            ("错误密钥", try signedRequest(keyHex: Self.otherKeyHex).encodedLine()),
            ("篡改 fromPeerId", try tamperedPeer.encodedLine()),
            ("篡改 ts", try tamperedTs.encodedLine()),
            ("篡改 nonce", try tamperedNonce.encodedLine()),
            ("篡改 action", try tamperedAction.encodedLine()),
            ("空签名", try emptySig.encodedLine()),
            ("自己发给自己", try signedRequest(fromPeerId: server.peerId).encodedLine()),
            ("非 JSON", Data("hello\n".utf8)),
        ]
        for (label, payload) in payloads {
            let response = try await sendRaw(payload, to: port)
            XCTAssertFalse(response.ok, label)
            XCTAssertEqual(response.error, "unauthorized", label)
        }
        XCTAssertTrue(recorder.names.isEmpty, "未授权请求不得触发让出")
    }

    func testReceiverWithoutValidKeyRejects() async throws {
        for badKey in ["", "0011", Self.keyHex + "00"] {
            let recorder = ReleaseRecorder()
            let (_, port) = try await makeServer(keyHex: badKey, recorder: recorder)
            let response = try await sendRaw(signedRequest().encodedLine(), to: port)
            XCTAssertFalse(response.ok)
            XCTAssertTrue(recorder.names.isEmpty)
        }
    }

    // MARK: - 3. 重放

    func testReplayedNonceIsRejectedEvenAfterRestart() async throws {
        let recorder = ReleaseRecorder()
        let (server, port) = try await makeServer(recorder: recorder)
        let line = try signedRequest().encodedLine()

        let first = try await sendRaw(line, to: port)
        let second = try await sendRaw(line, to: port)
        XCTAssertTrue(first.ok)
        XCTAssertFalse(second.ok)

        // iOS 前后台切换会反复 stop/start，nonce 记录不能因此丢失
        server.stop()
        let restarted = await server.startLoopbackForTesting(encryptKeyHexProvider: { Self.keyHex }) { recorder.record($0) }
        let afterRestart = try await sendRaw(line, to: XCTUnwrap(restarted))
        XCTAssertFalse(afterRestart.ok)
        XCTAssertEqual(recorder.names.count, 1)
    }

    /// 对端时钟快 60s 时，请求在 120s 内都能通过时间校验，nonce 必须在整个区间内有效
    func testNonceIsRememberedForWholeAcceptanceWindow() throws {
        var auth = HandoffAuth()
        let key = HandoffAuth.rawKey(fromHex: Self.keyHex)
        let request = try signedRequest(ts: Self.fixedNow + 60)
        XCTAssertNil(auth.verify(request, key: key, selfPeerId: "me", now: Self.fixedNow))
        XCTAssertEqual(auth.verify(request, key: key, selfPeerId: "me", now: Self.fixedNow + 120), .replayed)
        XCTAssertEqual(auth.verify(request, key: key, selfPeerId: "me", now: Self.fixedNow + 121), .expired)
    }

    // MARK: - 4. 时间戳

    func testExpiredTimestampIsRejected() async throws {
        let recorder = ReleaseRecorder()
        let (_, port) = try await makeServer(recorder: recorder)

        for ts in [Self.fixedNow - 61, Self.fixedNow + 61, .min, .max] {
            let response = try await sendRaw(signedRequest(ts: ts).encodedLine(), to: port)
            XCTAssertFalse(response.ok, "ts=\(ts)")
        }
        XCTAssertTrue(recorder.names.isEmpty)

        for ts in [Self.fixedNow - 60, Self.fixedNow + 60] {
            let response = try await sendRaw(signedRequest(ts: ts).encodedLine(), to: port)
            XCTAssertTrue(response.ok, "ts=\(ts)")
        }
        XCTAssertEqual(recorder.names.count, 2)
    }

    // MARK: - 5. 端到端

    func testRequestReleaseEndToEndWaitsForHostCallback() async throws {
        let recorder = ReleaseRecorder()
        let (_, port) = try await makeServer(recorder: recorder, releaseDelay: .milliseconds(200))
        let client = await makeClient()

        let ok = await client.requestRelease(to: loopback(port))
        XCTAssertTrue(ok)
        XCTAssertEqual(recorder.names, ["Test iPhone"], "必须在宿主真正让出之后才回复 ok")

        let stranger = await makeClient(keyHex: Self.otherKeyHex)
        let strangerOk = await stranger.requestRelease(to: loopback(port))
        XCTAssertFalse(strangerOk)
        XCTAssertEqual(recorder.names.count, 1)
    }

    func testRequestPeersReturnsOnlyReleasedPeersWithinTimeout() async throws {
        let fast = ReleaseRecorder(), slow = ReleaseRecorder(), stranger = ReleaseRecorder()
        let (_, fastPort) = try await makeServer(recorder: fast)
        let (_, slowPort) = try await makeServer(recorder: slow, releaseDelay: .seconds(5))
        let (_, strangerPort) = try await makeServer(keyHex: Self.otherKeyHex, recorder: stranger)
        let client = await makeClient()
        client.updatePeers([
            (HandoffPeer(peerId: "a", name: "Fast", platform: "macOS"), loopback(fastPort)),
            (HandoffPeer(peerId: "b", name: "Slow", platform: "macOS"), loopback(slowPort)),
            (HandoffPeer(peerId: "c", name: "Stranger", platform: "macOS"), loopback(strangerPort)),
            (HandoffPeer(peerId: client.peerId, name: "Self", platform: "iOS"), loopback(fastPort)),
        ])
        XCTAssertEqual(client.discoveredPeers.map(\.name), ["Fast", "Slow", "Stranger"], "必须排除自己")

        let start = ContinuousClock.now
        let released = await client.requestPeersToRelease(timeoutSeconds: 0.5)
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(released, ["Fast"])
        XCTAssertEqual(fast.names.count, 1)
        XCTAssertTrue(stranger.names.isEmpty)
        XCTAssertLessThan(elapsed, .seconds(2), "单个慢对端不得拖过超时")
    }

    func testNoPeersOrUnreachablePeerReturnsWithoutBlocking() async throws {
        let client = await makeClient()
        var start = ContinuousClock.now
        let none = await client.requestPeersToRelease()
        XCTAssertEqual(none, [])
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))

        // 已停止监听的端口：连接被拒，应立即失败而不是等满超时
        let (server, port) = try await makeServer(recorder: ReleaseRecorder())
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        client.updatePeers([(HandoffPeer(peerId: "gone", name: "Gone", platform: "macOS"), loopback(port))])
        start = ContinuousClock.now
        let gone = await client.requestPeersToRelease(timeoutSeconds: 10)
        XCTAssertEqual(gone, [])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }

    func testStopFinishesPendingRequestsAndAllowsRestart() async throws {
        let recorder = ReleaseRecorder()
        let (_, port) = try await makeServer(recorder: recorder, releaseDelay: .seconds(5))
        let client = await makeClient()
        client.updatePeers([(HandoffPeer(peerId: "a", name: "Slow", platform: "macOS"), loopback(port))])

        let start = ContinuousClock.now
        let pending = Task { @MainActor in await client.requestPeersToRelease(timeoutSeconds: 10) }
        try await Task.sleep(for: .milliseconds(200))
        client.stop()
        let released = await pending.value
        XCTAssertEqual(released, [])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertFalse(client.isRunning)
        XCTAssertTrue(client.discoveredPeers.isEmpty)

        for _ in 0..<3 {
            let port = await client.startLoopbackForTesting(encryptKeyHexProvider: { Self.keyHex }) { _ in }
            XCTAssertNotNil(port)
            XCTAssertTrue(client.isRunning)
            client.stop()
        }
    }

    // MARK: - 健壮性

    func testIdleConnectionsCannotBlockLegitimateRequests() async throws {
        let recorder = ReleaseRecorder()
        let (_, port) = try await makeServer(recorder: recorder)
        let idle = (0..<12).map { _ in NWConnection(to: loopback(port), using: .tcp) }
        idle.forEach { $0.start(queue: .main) }
        defer { idle.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(200))

        let response = try await sendRaw(signedRequest().encodedLine(), to: port)
        XCTAssertTrue(response.ok)
    }

    func testPeerNameIsSanitized() {
        XCTAssertEqual(HandoffText.sanitizedName("My\nMac\u{0007}"), "MyMac")
        XCTAssertEqual(HandoffText.sanitizedName(String(repeating: "a", count: 500)).count, 48)
        XCTAssertFalse(HandoffText.sanitizedName(" \n ").isEmpty)
        XCTAssertFalse(HandoffText.sanitizedName(nil).isEmpty)
    }
}
