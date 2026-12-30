import Foundation
import XCTest
@testable import XiaoLinkCore

final class ProtoCommandsEventsTests: XCTestCase {
    func testBatteryAndWifiAndLiveEvents() {
        // 电量上报 System id 97
        let batPkt = GlassesCommands.system(97, payload: Proto.encode { w in
            w.message(63) { b in b.uint(1, 87); b.uint(2, 0) }
        })
        XCTAssertEqual(GlassesCommands.batteryCapacity(from: batPkt), 87)

        // Wi-Fi 连接结果 System id 98
        let wifiPkt = GlassesCommands.system(98, payload: Proto.encode { w in
            w.message(64) { m in
                m.string(1, "HomeWiFi")
                m.uint(2, 0)
                m.string(3, "192.0.2.88")
            }
        })
        if case .wifiResult(let ssid, let code, let ip) = GlassesEvents.parse(wifiPkt) {
            XCTAssertEqual(ssid, "HomeWiFi")
            XCTAssertEqual(code, 0)
            XCTAssertEqual(ip, "192.0.2.88")
        } else {
            XCTFail("期望解析出 wifiResult")
        }

        // 直播推流状态 Interconnection id 47
        let livePkt = GlassesCommands.interconnection(47, payload: Proto.encode { w in
            w.message(35) { $0.uint(1, 1) }
        })
        if case .liveStatus(let code, _) = GlassesEvents.parse(livePkt) {
            XCTAssertEqual(code, 1)
        } else {
            XCTFail("期望解析出 liveStatus")
        }
    }

    func testGlassesHotspotCommandsMatchOfficialProtocol() {
        // type=2 id=88 System(4){ WiFiAP.Request(73){ frequency(1)=2 } }
        XCTAssertEqual(Proto.hex(GlassesCommands.enableWifiAp()).replacingOccurrences(of: " ", with: "").lowercased(), "080210582205ca04020802")
        XCTAssertEqual(Proto.hex(GlassesCommands.enableWifiAp(use5GHz: false)).replacingOccurrences(of: " ", with: "").lowercased(), "080210582205ca04020801")

        let hotspot = GlassesHotspot(ssid: "Glasses AP", password: "pw123456", gateway: "192.168.43.1")
        let off = GlassesCommands.disableWifiAp(hotspot)
        let env = try! Proto.decode(off)
        XCTAssertEqual(Proto.scalar(env, 2), 89)
        let ap = try! Proto.decode(Proto.bytes(try! Proto.decode(Proto.bytes(env, 4)!), 57)!)
        XCTAssertEqual(Proto.string(ap, 1), hotspot.ssid)
        XCTAssertEqual(Proto.string(ap, 2), hotspot.password)
        XCTAssertEqual(Proto.string(ap, 3), hotspot.gateway)

        XCTAssertTrue(GlassesCommands.carriesWifiCredentials(off))
        XCTAssertTrue(GlassesCommands.carriesWifiCredentials(GlassesCommands.addWifi(ssid: "a", password: "b")))
        XCTAssertFalse(GlassesCommands.carriesWifiCredentials(GlassesCommands.deviceStatus()))
    }

    func testWifiApResultParsesHotspotAndSummaryHidesPassword() {
        let reply = GlassesCommands.system(88, payload: Proto.encode { w in
            w.message(56) { r in
                r.uint(1, 0)
                r.message(2) { ap in
                    ap.string(1, "Glasses AP"); ap.string(2, "pw123456"); ap.string(3, "192.168.43.1")
                }
            }
        })
        guard let event = GlassesEvents.parse(reply), case .wifiApResult(let code, let hotspot) = event else {
            return XCTFail("期望解析出 wifiApResult")
        }
        XCTAssertEqual(code, 0)
        XCTAssertEqual(hotspot, GlassesHotspot(ssid: "Glasses AP", password: "pw123456", gateway: "192.168.43.1"))
        XCTAssertTrue(event.summary.contains("Glasses AP"))
        XCTAssertFalse(event.summary.contains("pw123456"))
        XCTAssertTrue(NetworkAddresses.sameSubnet24("192.168.43.168", "192.168.43.1"))
        XCTAssertFalse(NetworkAddresses.sameSubnet24("192.168.4.31", "192.168.43.1"))
    }

    func testSettingsReadWriteRoundTrip() {
        let g = GlassesSettings.groups.first(where: { $0.field == 7 })!
        let item = g.items.first(where: { $0.path == [2] })!
        let initial = Proto.encode { w in
            w.message(7) { $0.uint(2, 60) }
        }
        XCTAssertEqual(GlassesSettings.get(initial, group: g, item: item), 60)
        let updated = GlassesSettings.set(initial, group: g, item: item, value: 300)
        XCTAssertEqual(GlassesSettings.get(updated, group: g, item: item), 300)
    }

    func testXiaomiCloudRc4AndSig() {
        let key = Data("0123456789abcdef".utf8)
        let plain = Data(#"{"code":0,"result":{"list":[]}}"#.utf8)
        let cipher = XiaomiCloud.Rc4(key: key).crypt(plain)
        XCTAssertNotEqual(cipher, plain)
        let decoded = XiaomiCloud.Rc4(key: key).crypt(cipher)
        XCTAssertEqual(decoded, plain)
    }
}
