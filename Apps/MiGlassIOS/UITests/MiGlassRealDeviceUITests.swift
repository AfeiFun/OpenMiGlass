import XCTest

final class MiGlassRealDeviceUITests: XCTestCase {
    private var app: XCUIApplication!
    private var springboard: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
        springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        addUIInterruptionMonitor(withDescription: "System Alerts") { alert in
            for label in ["加入", "Join", "允许", "Allow", "好", "OK", "配对", "Pair"] {
                let btn = alert.buttons[label]
                if btn.exists {
                    btn.tap()
                    return true
                }
            }
            return false
        }
    }

    private func capture(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func dismissSpringboardAlertIfAny() {
        let alert = springboard.alerts.firstMatch
        guard alert.exists else { return }
        for label in ["加入", "Join", "允许", "Allow", "好", "OK", "配对", "Pair"] {
            let btn = alert.buttons[label]
            if btn.exists {
                btn.tap()
                sleep(1)
                return
            }
        }
    }

    private func waitForConnected(timeout: TimeInterval = 25) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            dismissSpringboardAlertIfAny()
            if app.buttons["蓝牙快拍"].exists || app.buttons["BT Snap"].exists || app.buttons["断开"].exists || app.buttons["Disconnect"].exists {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return false
    }

    func testFullRealDeviceFlow() throws {
        app.launch()
        sleep(2)
        dismissSpringboardAlertIfAny()
        capture("00_launch")

        // 1. 确保眼镜已连接
        if !waitForConnected(timeout: 8) {
            let connectBtn = app.buttons["接管眼镜"].exists ? app.buttons["接管眼镜"] : app.buttons["Take Over Glasses"]
            if connectBtn.exists && connectBtn.isHittable {
                connectBtn.tap()
            } else {
                // 尝试点击列表中第一个「连接」按钮
                let rowConnect = app.buttons["连接"].firstMatch
                if rowConnect.exists && rowConnect.isHittable {
                    rowConnect.tap()
                }
            }
        }
        let connected = waitForConnected(timeout: 25)
        capture("01_device_connected")
        XCTAssertTrue(connected, "眼镜未能在 25 秒内通过 BLE 连接成功")
        guard connected else { return }

        // 2. 连续 3 次蓝牙快拍实测
        for round in 1...3 {
            let snapBtn = app.buttons["蓝牙快拍"].exists ? app.buttons["蓝牙快拍"] : app.buttons["BT Snap"]
            XCTAssertTrue(snapBtn.waitForExistence(timeout: 5), "第 \(round) 轮未找到蓝牙快拍按钮")
            if snapBtn.exists && snapBtn.isEnabled {
                snapBtn.tap()
            }
            // 等待进入快拍并结束（最长 22 秒）
            let endDeadline = Date().addingTimeInterval(22)
            sleep(2)
            while Date() < endDeadline {
                let busy = app.buttons["快拍中…"].exists || app.buttons["Snapping…"].exists
                if !busy { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            }
            sleep(1)
            capture("02_bt_snap_round_\(round)")

            // 检查是否出现「蓝牙快拍已保存」且为 960×720 高清图
            let savedPred = NSPredicate(format: "label CONTAINS '蓝牙快拍已保存' OR label CONTAINS 'Saved via Bluetooth'")
            let hdPred = NSPredicate(format: "label CONTAINS '960×720'")
            let timeoutPred = NSPredicate(format: "label CONTAINS '超时' OR label CONTAINS 'timed out'")
            let saved = app.staticTexts.containing(savedPred).firstMatch.exists
            let isHd = app.staticTexts.containing(hdPred).firstMatch.exists
            let timedOut = app.staticTexts.containing(timeoutPred).firstMatch.exists
            XCTAssertTrue(saved && !timedOut, "第 \(round) 次蓝牙快拍失败（saved=\(saved), timedOut=\(timedOut)）")
            XCTAssertTrue(isHd, "第 \(round) 次蓝牙快拍应保存 960×720 高清图")

            if round == 1 {
                let viewBtn = app.buttons["查看"].exists ? app.buttons["查看"] : app.buttons["View"]
                if viewBtn.exists && viewBtn.isHittable {
                    viewBtn.tap()
                    sleep(1)
                    capture("03_bt_snap_viewer")
                    for label in ["完成", "Done", "关闭", "Close"] {
                        let b = app.buttons[label]
                        if b.exists && b.isHittable {
                            b.tap()
                            break
                        }
                    }
                    sleep(1)
                }
            }
            sleep(2)
        }

        // 3. 远程拍照 + 蓝牙缩略图
        let photoBtn = app.buttons["远程拍照"].exists ? app.buttons["远程拍照"] : app.buttons["Photo"]
        if photoBtn.exists && photoBtn.isHittable {
            photoBtn.tap()
            sleep(5)
            capture("04_after_remote_photo")
        }

        // 4. 切到相册页 + 测试一键热点同步
        let galleryTab = app.tabBars.buttons["相册"].exists ? app.tabBars.buttons["相册"] : app.tabBars.buttons["Gallery"]
        galleryTab.tap()
        sleep(1)
        capture("05_gallery_before_sync")

        let syncBtn = app.buttons["一键同步到本地"].exists ? app.buttons["一键同步到本地"] : app.buttons["Sync from Glasses"]
        if syncBtn.exists && syncBtn.isEnabled {
            syncBtn.tap()
            let syncDeadline = Date().addingTimeInterval(45)
            sleep(2)
            while Date() < syncDeadline {
                dismissSpringboardAlertIfAny()
                let cancelBtn = app.buttons["取消同步"].exists ? app.buttons["取消同步"] : app.buttons["Cancel Sync"]
                if !cancelBtn.exists { break }
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
            }
            sleep(1)
            capture("06_gallery_after_sync")
        }

        // 5. 切到视频对话页 -> 仅画面预览实测（自动等待热点切回原 Wi-Fi 拿到局域网 IP）
        let videoTab = app.tabBars.buttons["视频对话"].exists ? app.tabBars.buttons["视频对话"] : app.tabBars.buttons["Video Chat"]
        videoTab.tap()
        sleep(1)

        let previewModeBtn = app.buttons["仅画面预览"].exists ? app.buttons["仅画面预览"] : app.buttons["Preview Only"]
        if previewModeBtn.exists && previewModeBtn.isHittable {
            previewModeBtn.tap()
            sleep(1)
        }
        // 等待自动刷新拿到局域网 IP（最多 10 秒）
        let startPred = NSPredicate(format: "label CONTAINS '开始 RTMP 预览' OR label CONTAINS 'Start RTMP Preview'")
        let startVideoBtn = app.buttons.containing(startPred).firstMatch
        let ipDeadline = Date().addingTimeInterval(10)
        while Date() < ipDeadline {
            if startVideoBtn.exists && startVideoBtn.isEnabled { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        capture("07_video_idle")

        if startVideoBtn.exists && startVideoBtn.isEnabled {
            startVideoBtn.tap()
            sleep(12)
            capture("08_video_preview_live")
            let stopPred = NSPredicate(format: "label CONTAINS '停止' OR label CONTAINS 'Stop'")
            let stopVideoBtn = app.buttons.containing(stopPred).firstMatch
            if stopVideoBtn.exists && stopVideoBtn.isHittable {
                stopVideoBtn.tap()
                sleep(2)
            }
        }

        // 6. 切到 Gemini 页 -> 测试 AI 拍照问答并滚动展示最新回答
        let geminiTab = app.tabBars.buttons["Gemini"]
        if geminiTab.exists {
            geminiTab.tap()
            sleep(1)
            capture("09_gemini_before")
            let askBtn = app.buttons["拍图问 AI"].exists ? app.buttons["拍图问 AI"] : app.buttons["Snap & Ask"]
            if askBtn.exists && askBtn.isEnabled {
                askBtn.tap()
                let askDeadline = Date().addingTimeInterval(20)
                sleep(2)
                while Date() < askDeadline {
                    let busy = app.buttons["识图中…"].exists || app.buttons["Busy…"].exists
                    if !busy { break }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
                }
                sleep(1)
                app.swipeUp()
                sleep(1)
                capture("10_gemini_after_photo_ask")
            }
        }

        // 7. 切到更多页 + 打开运行日志
        let moreTab = app.tabBars.buttons["更多"].exists ? app.tabBars.buttons["更多"] : app.tabBars.buttons["More"]
        moreTab.tap()
        sleep(1)
        capture("11_more")

        let logsCell = app.buttons.containing(NSPredicate(format: "label CONTAINS '运行日志' OR label CONTAINS 'Logs'")).firstMatch
        if logsCell.exists {
            logsCell.tap()
            sleep(1)
            capture("12_logs")
        }
    }

    /// 专项真机验收：冷启动零点击自动连 + 设备页最近照片条 + 唤醒助手聆听态 + 相册 3 列照片墙 + 切后台保活 + 手动断开不偷偷重连
    func testBackgroundKeepAliveAndWakeAssistantAndGallery() throws {
        app.launch()
        // 1. 不做任何手动点击，验证 10 秒内自动无感连上眼镜
        let autoConnected = waitForConnected(timeout: 12)
        capture("bg_01_autoconnected_device_recent_photos")
        XCTAssertTrue(autoConnected, "App 冷启动后应在 12 秒内自动无感连上眼镜")
        guard autoConnected else { return }

        // 2. 验证手机端「唤醒助手」立刻切到「聆听中」并可手动停止
        let wakeBtn = app.buttons["唤醒助手"].exists ? app.buttons["唤醒助手"] : app.buttons["Wake AI"]
        XCTAssertTrue(wakeBtn.waitForExistence(timeout: 5), "应找到唤醒助手按钮")
        wakeBtn.tap()
        let listeningBtn = app.buttons["聆听中"].exists ? app.buttons["聆听中"] : app.buttons["Listening"]
        let enteredListening = listeningBtn.waitForExistence(timeout: 4)
        capture("bg_02_wake_assistant_listening")
        XCTAssertTrue(enteredListening, "点击唤醒助手后磁贴应立刻高亮进入「聆听中」")
        if listeningBtn.exists {
            listeningBtn.tap()
            sleep(1)
        }

        // 3. 验证相册页 3 列照片墙与筛选器（无需点击即可直接看到真实照片列表）
        let galleryTab = app.tabBars.buttons["相册"].exists ? app.tabBars.buttons["相册"] : app.tabBars.buttons["Gallery"]
        galleryTab.tap()
        sleep(2)
        capture("bg_03_gallery_photo_wall")
        let btFilter = app.buttons["蓝牙快拍"].exists ? app.buttons["蓝牙快拍"] : app.buttons["BT Snap"]
        if btFilter.exists && btFilter.isHittable {
            btFilter.tap()
            sleep(1)
            capture("bg_04_gallery_bt_filter")
        }

        // 4. 切到主屏幕后台停留 8 秒，再返回前台验证 BLE 会话全程保活不断线
        let deviceTab = app.tabBars.buttons["设备"].exists ? app.tabBars.buttons["设备"] : app.tabBars.buttons["Device"]
        deviceTab.tap()
        sleep(1)
        XCUIDevice.shared.press(.home)
        sleep(8)
        app.activate()
        sleep(2)
        capture("bg_05_after_background_return")
        let stillConnected = waitForConnected(timeout: 5)
        XCTAssertTrue(stillConnected, "切后台 8 秒返回前台后，BLE 会话应保持在线或立即恢复")

        // 5. 手动点「断开连接」，等待 4 秒验证不会违背用户意愿偷偷自动重连；再点「接管眼镜」恢复
        let disconnectBtn = app.buttons["断开连接"].exists ? app.buttons["断开连接"] : app.buttons["Disconnect"]
        if disconnectBtn.exists && disconnectBtn.isHittable {
            disconnectBtn.tap()
            sleep(4)
            capture("bg_06_manual_disconnect_stays_disconnected")
            let connectBtn = app.buttons["接管眼镜"].exists ? app.buttons["接管眼镜"] : app.buttons["Take Over Glasses"]
            XCTAssertTrue(connectBtn.exists, "手动断开后不应自动重连")
            if connectBtn.exists && connectBtn.isHittable {
                connectBtn.tap()
                let reconnected = waitForConnected(timeout: 12)
                XCTAssertTrue(reconnected, "再次手动点连接后应迅速恢复连接")
            }
        }
    }
}
