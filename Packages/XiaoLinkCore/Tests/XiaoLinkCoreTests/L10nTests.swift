import XCTest
@testable import XiaoLinkCore

final class L10nTests: XCTestCase {
    override func tearDown() {
        L10n.language = .system
        super.tearDown()
    }

    func testChineseAndEnglishSwitching() {
        L10n.language = .zhHans
        XCTAssertTrue(L10n.isChinese)
        XCTAssertEqual(L("连接眼镜", "Connect Glasses"), "连接眼镜")

        L10n.language = .en
        XCTAssertFalse(L10n.isChinese)
        XCTAssertEqual(L("连接眼镜", "Connect Glasses"), "Connect Glasses")
    }
}
