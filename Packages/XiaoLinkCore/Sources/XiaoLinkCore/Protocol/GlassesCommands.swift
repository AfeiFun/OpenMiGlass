import Foundation

/// 小米 AI 眼镜（O95 / 662D）Protobuf 指令构造器（对齐 Android xiaolink GlassesCommands.kt）
public enum GlassesCommands {
    public struct Command: Identifiable {
        public let key: String
        private let zhTitle: String
        private let enTitle: String
        public let type: Int
        public let commandId: Int
        private let zhExplanation: String
        private let enExplanation: String
        public let changesDevice: Bool
        public let payload: () -> Data

        public var title: String { L(zhTitle, enTitle) }
        public var explanation: String { L(zhExplanation, enExplanation) }
        public var id: String { key }

        public init(
            key: String,
            zhTitle: String,
            enTitle: String,
            type: Int,
            commandId: Int,
            zhExplanation: String,
            enExplanation: String,
            changesDevice: Bool,
            payload: @escaping () -> Data
        ) {
            self.key = key
            self.zhTitle = zhTitle
            self.enTitle = enTitle
            self.type = type
            self.commandId = commandId
            self.zhExplanation = zhExplanation
            self.enExplanation = enExplanation
            self.changesDevice = changesDevice
            self.payload = payload
        }
    }

    private static let lock = NSLock()
    private static var _misDid: String = ""
    private static var _misPacketId: Int = 0
    private static var _multiModalId: String = ""

    public static var misDid: String {
        get { lock.withLock { _misDid } }
        set { lock.withLock { _misDid = newValue } }
    }

    public static func packet(type: Int, id: Int, payloadField: Int, payload: Data = Data()) -> Data {
        Proto.encode { w in
            w.uint(1, type)
            w.uint(2, id)
            w.bytes(payloadField, payload)
        }
    }

    public static func system(_ id: Int, payload: Data = Data()) -> Data {
        packet(type: 2, id: id, payloadField: 4, payload: payload)
    }

    public static func aivs(_ id: Int, payload: Data = Data()) -> Data {
        packet(type: 14, id: id, payloadField: 16, payload: payload)
    }

    public static func media(_ id: Int, payload: Data = Data()) -> Data {
        packet(type: 18, id: id, payloadField: 20, payload: payload)
    }

    public static func interconnection(_ id: Int, payload: Data = Data()) -> Data {
        packet(type: 23, id: id, payloadField: 25, payload: payload)
    }

    /// MIoT Action：siid=2 photography-video，aiid=1 录像开关、2 特殊录像、3 拍照
    public static func misAction(siid: Int, aiid: Int, did: String? = nil, miid: Int = 1, emptyIn: Bool = true) -> Data {
        let (pktId, resolvedDid) = lock.withLock { () -> (Int, String) in
            _misPacketId += 1
            return (_misPacketId, did ?? _misDid)
        }
        let mip = Proto.encode { w in
            w.uint(1, pktId)
            w.uint(2, 17)
            w.uint(3, 2)
            w.message(6) { spec in
                spec.uint(1, 9)
                spec.message(10) { req in
                    if !resolvedDid.isEmpty { req.string(1, resolvedDid) }
                    req.uint(2, miid)
                    req.uint(3, siid)
                    req.uint(4, aiid)
                    if emptyIn { req.bytes(5, Data()) }
                }
            }
        }
        return interconnection(33, payload: Proto.encode { w in
            w.message(22) { m in
                m.string(1, "")
                m.bytes(2, mip)
            }
        })
    }

    public static func takePhoto() -> Data { misAction(siid: 2, aiid: 3) }
    public static func toggleVideo() -> Data { misAction(siid: 2, aiid: 1) }

    /// Media id 14：查询眼镜媒体统计汇总（不下载、不删除）
    public static func mediaSummary() -> Data { media(14) }
    /// Media id 15：请求眼镜通过 id 16 上报全部待同步媒体列表（不下载、不删除）
    public static func mediaSyncList() -> Data { media(15) }

    /// Media id 18 RequestMediaFileList：经蓝牙 Mass 通道 (L2 ch2) 请求指定 ID 的缩略图
    public static func requestThumbnails(_ ids: [String]) -> Data {
        media(18, payload: Proto.encode { w in
            w.message(16) { list in
                for id in ids {
                    list.message(1) { ident in
                        ident.string(1, id)
                        ident.uint(2, 1)
                    }
                }
            }
        })
    }

    /// Media id 19 ConfirmMediaFile：缩略图落盘后确认
    public static func confirmThumbnail(_ id: String) -> Data {
        media(19, payload: Proto.encode { w in
            w.message(15) { ident in
                ident.string(1, id)
                ident.uint(2, 1)
            }
        })
    }

    /// System id 88 ENABLE_WIFI_AP：让眼镜自建热点并在网关启动 HTTP :8080 媒体服务（官方 App 的 AP 通道，O95 真机验证）。
    /// System f73 WiFiAP.Request {frequency f1: 1 = 2.4 GHz，2 = 5 GHz}；应答同 id，f56 {code f1, wifiAp f2 {ssid, password, gateway}}。
    /// 不要改用 System id 99 (EnableWiFiP2PGC)：它要求手机充当 Wi-Fi Direct 群主，Apple 平台没有此 API；
    /// 传普通路由器 SSID 时眼镜搜不到 P2P 群组，会一直不回包。
    public static func enableWifiAp(use5GHz: Bool = true) -> Data {
        system(88, payload: Proto.encode { w in
            w.message(73) { $0.uint(1, use5GHz ? 2 : 1) }
        })
    }

    /// System id 89 DISABLE_WIFI_AP：传输结束后关闭眼镜热点（无应答），f57 WiFiAP {ssid f1, password f2, gateway f3}
    public static func disableWifiAp(_ hotspot: GlassesHotspot) -> Data {
        system(89, payload: Proto.encode { w in
            w.message(57) { ap in
                ap.string(1, hotspot.ssid)
                ap.string(2, hotspot.password)
                ap.string(3, hotspot.gateway)
            }
        })
    }

    /// System id 56 ADD_WIFI_CONFIG：让眼镜连接普通局域网 Wi-Fi 或手机热点（仅供 RTMP 推流；此模式下眼镜不会开放 :8080 媒体服务）
    public static func addWifi(ssid: String, password: String) -> Data {
        system(56, payload: Proto.encode { w in
            w.message(32) { cfg in
                cfg.message(1) { basic in
                    basic.string(1, ssid)
                    basic.uint(2, password.isEmpty ? 1 : 2)
                    basic.uint(3, 2)
                }
                if password.isEmpty {
                    cfg.message(4) { _ in }
                } else {
                    cfg.message(2) { $0.string(1, password) }
                }
            }
        })
    }

    public static func wifiList() -> Data { system(86) }
    public static func liveQuery() -> Data { interconnection(45) }

    /// Interconnection id 46 REQUEST_LIVE_STREAMING（resolution: 1=480p, 2=720p, 3=1080p）
    public static func liveStart(
        url: String,
        resolution: Int = 1,
        fps: Int = 15,
        streamMode: Int = 1,
        liveMode: Int = 1,
        livePlatform: Int = 0
    ) -> Data {
        interconnection(46, payload: Proto.encode { w in
            w.message(34) { req in
                req.uint(1, 1)
                req.message(2) { p in
                    p.uint(1, resolution)
                    p.uint(2, fps)
                    p.uint(3, streamMode)
                    p.uint(4, livePlatform)
                    p.uint(5, liveMode)
                    p.string(6, url)
                }
            }
        })
    }

    public static func liveStop() -> Data {
        interconnection(46, payload: Proto.encode { w in
            w.message(34) { $0.uint(1, 2) }
        })
    }

    /// AivsStatus (voice: 0 idle / 1 wake / 2 recording / 3 standby; tts: 0 idle / 1 playing / 2 thinking)
    public static func aivsStatus(voice: Int, tts: Int = 0, device: Int = 0) -> Data {
        aivs(5, payload: Proto.encode { w in
            w.message(5) { m in
                m.uint(1, voice)
                m.uint(2, tts)
                m.uint(3, 0)
                m.uint(4, 0)
                m.uint(5, 0)
                m.uint(6, device)
            }
        })
    }

    public static func aivsStopCapture() -> Data {
        aivs(0, payload: Proto.encode { w in
            w.message(1) { list in
                list.message(1) { item in
                    item.uint(1, 3)
                    item.uint(13, 0)
                }
            }
        })
    }

    public static func aivsWake() -> Data {
        aivs(10, payload: Proto.encode { w in
            w.message(11) { m in
                let reqId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                m.message(1) { info in
                    info.string(1, reqId)
                    info.string(2, reqId)
                }
                m.uint(2, 5)
            }
        })
    }

    /// cmd: 1 START_MM_IMG (576x432 JPEG), 2 STOP_MM_IMG, 3 START_ORI_IMG (960x720), 4 STOP_ORI_IMG
    public static func aivsMultiModal(cmd: Int) -> Data {
        let reqId = lock.withLock { () -> String in
            if cmd == 1 || _multiModalId.isEmpty {
                _multiModalId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            }
            return _multiModalId
        }
        return aivs(4, payload: Proto.encode { w in
            w.message(4) { m in
                m.message(1) { info in
                    info.string(1, reqId)
                    info.string(2, reqId)
                }
                m.uint(2, cmd)
            }
        })
    }

    /// System id 3 SetSystemTime
    public static func setSystemTime(date: Date = Date(), timeZone: TimeZone = .current, is12Hours: Bool = false) -> Data {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let ms = (comps.nanosecond ?? 0) / 1_000_000
        let offsetQuarters = Int32(timeZone.secondsFromGMT(for: date) / 60 / 15)
        return system(3, payload: Proto.encode { w in
            w.message(4) { st in
                st.message(1) { d in
                    d.uint(1, comps.year ?? 2026)
                    d.uint(2, comps.month ?? 1)
                    d.uint(3, comps.day ?? 1)
                }
                st.message(2) { t in
                    t.uint(1, comps.hour ?? 0)
                    t.uint(2, comps.minute ?? 0)
                    t.uint(3, comps.second ?? 0)
                    t.uint(4, ms)
                }
                st.message(3) { tz in
                    tz.sint(1, offsetQuarters)
                    tz.sint(2, 0)
                    tz.string(3, timeZone.identifier)
                }
                st.uint(4, is12Hours ? 1 : 0)
            }
        })
    }

    public static func deviceStatus() -> Data { system(1) }
    public static func deviceInfo() -> Data { system(2) }
    public static func settings() -> Data { GlassesSettings.request() }
    public static func recordStatus() -> Data { media(21) }
    public static func record(start: Bool, type: Int = 0) -> Data {
        media(20, payload: Proto.encode { w in
            w.message(17) { m in
                m.uint(1, type)
                m.uint(2, start ? 0 : 1)
            }
        })
    }
    public static func translateRecord(start: Bool) -> Data { record(start: start, type: 3) }

    public static func batteryCapacity(from packet: Data) -> Int? {
        guard let envelope = try? Proto.decode(packet),
              Proto.scalar(envelope, 1) == 2,
              let sysBytes = Proto.bytes(envelope, 4),
              let system = try? Proto.decode(sysBytes) else { return nil }
        let batteryBytes: Data?
        if Proto.scalar(envelope, 2) == 97 {
            batteryBytes = Proto.bytes(system, 63)
        } else if let statusBytes = Proto.bytes(system, 2),
                  let status = try? Proto.decode(statusBytes) {
            batteryBytes = Proto.bytes(status, 1)
        } else {
            batteryBytes = nil
        }
        guard let bBytes = batteryBytes,
              let bFields = try? Proto.decode(bBytes),
              let cap = Proto.scalar(bFields, 1),
              (0...100).contains(cap) else { return nil }
        return Int(cap)
    }

    /// 携带 Wi-Fi 明文密码的 System 指令：55/56/57 配网、86 已存网络列表、88/89 眼镜热点
    public static func carriesWifiCredentials(_ packet: Data) -> Bool {
        guard let envelope = try? Proto.decode(packet), Proto.scalar(envelope, 1) == 2,
              let id = Proto.scalar(envelope, 2) else { return false }
        return [55, 56, 57, 86, 88, 89].contains(id)
    }

    public static func dump(_ packet: Data, indent: String = "") -> String {
        guard let fields = try? Proto.decode(packet) else {
            return "\(indent)\(Proto.hex(packet))\n"
        }
        var out = ""
        for f in fields {
            switch f.wireType {
            case 0:
                out += "\(indent)\(f.number): \(f.value)\n"
            case 2:
                let str = String(data: f.data, encoding: .utf8)
                let printable = str.map { s in
                    !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
                } ?? false
                let looksAsciiIdent = str.map { s in
                    s.allSatisfy { $0.isLetter || $0.isNumber || " .-_:/".contains($0) }
                } ?? false
                if !f.data.isEmpty, indent.count < 24, !looksAsciiIdent, (try? Proto.decode(f.data)) != nil {
                    out += "\(indent)\(f.number) {\n"
                    out += dump(f.data, indent: indent + "  ")
                    out += "\(indent)}\n"
                } else if printable, let s = str {
                    out += "\(indent)\(f.number): \"\(s)\"\n"
                } else {
                    out += "\(indent)\(f.number): \(Proto.hex(f.data))\n"
                }
            default:
                out += "\(indent)\(f.number): \(Proto.hex(f.data))\n"
            }
        }
        return out
    }

    public static let catalog: [Command] = [
        Command(key: "status", zhTitle: "查询电量与设备状态", enTitle: "Battery & Device Status", type: 2, commandId: 1, zhExplanation: "读取眼镜当前电量、存储与运行状态", enExplanation: "Queries battery, storage and device state", changesDevice: false, payload: { deviceStatus() }),
        Command(key: "info", zhTitle: "查询设备信息", enTitle: "Device Info", type: 2, commandId: 2, zhExplanation: "查询固件版本与设备标识", enExplanation: "Queries firmware version and device identity", changesDevice: false, payload: { deviceInfo() }),
        Command(key: "set_time", zhTitle: "同步系统时间", enTitle: "Sync System Time", type: 2, commandId: 3, zhExplanation: "将眼镜时钟与时区校准为本机时间", enExplanation: "Sets glasses clock and time zone to host time", changesDevice: true, payload: { setSystemTime() }),
        Command(key: "settings", zhTitle: "读取全部设置", enTitle: "Read All Settings", type: 2, commandId: 14, zhExplanation: "读取相机、AI、音频与指示灯设置", enExplanation: "Reads camera, AI, audio and LED settings", changesDevice: false, payload: { settings() }),
        Command(key: "wear", zhTitle: "查询佩戴状态", enTitle: "Wear Status", type: 2, commandId: 93, zhExplanation: "查询眼镜当前是否佩戴", enExplanation: "Queries whether the glasses are worn", changesDevice: false, payload: { system(93) }),
        Command(key: "media_summary", zhTitle: "查询媒体统计", enTitle: "Media Summary", type: 18, commandId: 14, zhExplanation: "查询眼镜内照片、视频与录音数量", enExplanation: "Queries glasses media count summary", changesDevice: false, payload: { mediaSummary() }),
        Command(key: "media_sync", zhTitle: "拉取待同步媒体列表", enTitle: "Sync Media List", type: 18, commandId: 15, zhExplanation: "请求眼镜上报已拍摄的照片与视频列表", enExplanation: "Requests captured media list from glasses", changesDevice: false, payload: { mediaSyncList() }),
        Command(key: "record_status", zhTitle: "查询录音状态", enTitle: "Record Status", type: 18, commandId: 21, zhExplanation: "查询眼镜当前是否在录音", enExplanation: "Queries glasses audio recording status", changesDevice: false, payload: { recordStatus() }),
        Command(key: "record_start", zhTitle: "开始眼镜录音", enTitle: "Start Audio Record", type: 18, commandId: 20, zhExplanation: "启动眼镜本地 Ogg 录音", enExplanation: "Starts local Ogg audio recording on glasses", changesDevice: true, payload: { record(start: true) }),
        Command(key: "record_stop", zhTitle: "停止眼镜录音", enTitle: "Stop Audio Record", type: 18, commandId: 20, zhExplanation: "停止眼镜本地录音", enExplanation: "Stops local audio recording on glasses", changesDevice: true, payload: { record(start: false) }),
        Command(key: "wifi_list", zhTitle: "查询已存 Wi-Fi", enTitle: "Saved Wi-Fi List", type: 2, commandId: 86, zhExplanation: "查询眼镜已保存的 Wi-Fi 网络", enExplanation: "Queries saved Wi-Fi networks on glasses", changesDevice: false, payload: { wifiList() }),
        Command(key: "live_query", zhTitle: "查询推流模式", enTitle: "Query Live Modes", type: 23, commandId: 45, zhExplanation: "查询眼镜支持的实时推流通道", enExplanation: "Queries supported RTMP live stream modes", changesDevice: false, payload: { liveQuery() }),
        Command(key: "ai_wake", zhTitle: "主动唤醒 AI 语音", enTitle: "Wake AI Assistant", type: 14, commandId: 10, zhExplanation: "触发眼镜打开麦克风回传 mSBC 音频", enExplanation: "Starts glasses mic streaming (mSBC)", changesDevice: true, payload: { aivsWake() }),
        Command(key: "ai_stop", zhTitle: "停止 AI 录音", enTitle: "Stop AI Capture", type: 14, commandId: 0, zhExplanation: "通知眼镜结束当前麦克风采集", enExplanation: "Stops active microphone streaming", changesDevice: true, payload: { aivsStopCapture() }),
        Command(key: "ai_img", zhTitle: "抓取 AI 小图 (576×432)", enTitle: "Capture AI Image (576×432)", type: 14, commandId: 4, zhExplanation: "经蓝牙语音通道回传一张 JPEG 抓拍图", enExplanation: "Captures a 576×432 JPEG over voice channel", changesDevice: true, payload: { aivsMultiModal(cmd: 1) }),
        Command(key: "take_photo", zhTitle: "远程拍照", enTitle: "Take Photo", type: 23, commandId: 33, zhExplanation: "MIoT Action 2.3 拍摄全尺寸照片", enExplanation: "MIoT action 2.3 full-res photo capture", changesDevice: true, payload: { takePhoto() }),
        Command(key: "toggle_record", zhTitle: "开始 / 停止录像", enTitle: "Start / Stop Video", type: 23, commandId: 33, zhExplanation: "MIoT Action 2.1 切换录像状态", enExplanation: "MIoT action 2.1 toggles video recording", changesDevice: true, payload: { toggleVideo() }),
    ]
}
