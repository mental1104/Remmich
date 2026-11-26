import XCTest

/// Isolated DEBUG presentation fixtures, no credentials, real Photos or production endpoints.
final class PhotoBackupProductUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor func testFiveBackupStates() {
        for state in ["unconfigured", "pending", "running", "paused", "failed"] {
            let app = launch(state)
            let primary = app.buttons["backup-primary"]
            XCTAssertTrue(primary.waitForExistence(timeout: 15))
            XCTAssertEqual(app.buttons.matching(identifier: "backup-primary").count, 1)
            XCTAssertEqual(primary.label, state == "running" ? "暂停备份" : state == "unconfigured" ? "开始备份" : "继续备份")
            XCTAssertFalse(app.buttons["重新读取备份队列"].exists)
            XCTAssertFalse(app.textFields["相簿名"].exists)
            capture(app, name: "backup-\(state)")
            app.terminate()
        }
    }

    @MainActor func testSettingsAndAlbumMappingNavigation() {
        let app = launch("pending")
        XCTAssertTrue(app.buttons["备份设置"].waitForExistence(timeout: 15))
        app.buttons["备份设置"].tap()
        XCTAssertTrue(app.switches["前台自动备份"].exists)
        XCTAssertTrue(app.switches["后台自动备份"].exists)
        XCTAssertTrue(app.switches["下载 iCloud 原片"].exists)
        capture(app, name: "backup-settings")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["相簿同步"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "→", "手机照片")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields.count, 0)
        capture(app, name: "backup-album-mapping")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "最近项目")).firstMatch.tap()
        XCTAssertTrue(app.textFields["相簿名"].waitForExistence(timeout: 5))
        capture(app, name: "backup-album-target")
    }

    @MainActor func testIssueDetailsPresentRetryConfirmation() {
        let app = launch("failed")
        XCTAssertTrue(app.buttons["查看问题（2）"].waitForExistence(timeout: 15))
        app.buttons["查看问题（2）"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "第 1 项")).firstMatch.tap()
        XCTAssertTrue(app.buttons["核查并重试这一项"].waitForExistence(timeout: 5))
        capture(app, name: "backup-issue-detail")
        app.buttons["核查并重试这一项"].tap()
        XCTAssertTrue(app.buttons["核查并重试"].waitForExistence(timeout: 5))
        capture(app, name: "backup-retry-confirmation")
    }

    @MainActor func testAlbumCreationConfirmationStaysOnTargetPage() {
        let app = launch("pending", creationPreview: true)
        XCTAssertTrue(app.buttons["相簿同步"].waitForExistence(timeout: 15))
        app.buttons["相簿同步"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "最近项目")).firstMatch.tap()
        app.buttons["确认新建…"].tap()
        XCTAssertTrue(app.buttons["新建并使用"].waitForExistence(timeout: 5))
        capture(app, name: "backup-album-create-confirmation")
    }

    @MainActor func testLargeTypeScrollsNaturally() {
        let app = launch("pending", largeType: true)
        XCTAssertTrue(app.buttons["backup-primary"].waitForExistence(timeout: 15))
        capture(app, name: "backup-large-type-top")
        app.swipeUp()
        XCTAssertTrue(app.buttons["相簿同步"].isHittable)
        capture(app, name: "backup-large-type-scrolled")
    }

    @MainActor private func launch(_ state: String, largeType: Bool = false, creationPreview _: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-signed-out", "-ui-testing-backup", "-backup-state=\(state)", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if largeType {
            app.launchArguments.append("-ui-testing-backup-large-type")
        }
        app.launch()
        return app
    }

    @MainActor private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
