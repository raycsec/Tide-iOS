import XCTest

final class RecordImportControls: XCTestCase {
    @MainActor private func openSettings() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-ConfigProbe", "-AppleLanguages", "(zh-Hans)", "-autoClip", "NO"]
        app.launch()
        let link = app.descendants(matching: .any)["settings.records"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 40), app.debugDescription)
        link.tap()
        XCTAssertTrue(app.buttons["records.import"].waitForExistence(timeout: 10))
        return app
    }

    // A real UIDocumentPicker selects a real file from the clean simulator's
    // Files-exposed Documents. The test never calls Tide's delegate or loader.
    @MainActor private func showPicker(_ app: XCUIApplication) {
        app.buttons["records.import"].tap()
    }

    @MainActor private func select(_ stem: String, app: XCUIApplication) {
        showPicker(app)
        let item = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH[c] %@ OR identifier BEGINSWITH[c] %@", stem, stem)).firstMatch
        if !item.waitForExistence(timeout: 8) {
            // Files may ignore directoryURL (a suggestion) on its first launch.
            // Navigate only known Files locations; never select the first file.
            let browse = app.buttons.matching(NSPredicate(format: "label IN %@", ["Browse", "浏览", "瀏覽"])).firstMatch
            if browse.exists && browse.isHittable { browse.tap() }
            for labels in [["On My iPhone", "我的 iPhone", "在我的 iPhone 上"], ["拾流", "Tide"], ["记录备份"]] {
                if item.exists { break }
                let node = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", labels)).firstMatch
                if node.waitForExistence(timeout: 3), node.isHittable { node.tap() }
            }
        }
        XCTAssertTrue(item.waitForExistence(timeout: 12), "Could not find fixture in system Files picker\n" + app.debugDescription)
        XCTAssertTrue(item.isHittable, "Files did not enable \(stem)")
        item.tap()
        // Certain versions select first, then expose an explicit Open button.
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "開啟"])).firstMatch
        if confirm.waitForExistence(timeout: 2), confirm.isHittable { confirm.tap() }
    }

    @MainActor func testSelectValidatePreviewCancelMergeAndRepeat() {
        let app = openSettings()
        select("TidePickerValid", app: app)
        let merge = app.buttons["records.merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 15), app.debugDescription)
        app.buttons["records.discard"].tap()
        XCTAssertTrue(app.buttons["records.import"].waitForExistence(timeout: 5))
        select("TidePickerValid", app: app)
        XCTAssertTrue(merge.waitForExistence(timeout: 15))
        merge.tap()
        let result = app.descendants(matching: .any)["records.result"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 15), app.debugDescription)
        let history = app.descendants(matching: .any)["records.history"].firstMatch
        func hasCount(_ n: String) -> Bool {
            let values = [history.label, history.value as? String].compactMap { $0 }
            return values.contains { $0.range(of: "(?:^|[^0-9])" + n + "(?:$|[^0-9])", options: .regularExpression) != nil } ||
                history.staticTexts[n].exists
        }
        XCTAssertTrue(hasCount("2"), "Discard must not have inserted either record: " + history.debugDescription)
        select("TidePickerValid", app: app)
        XCTAssertTrue(merge.waitForExistence(timeout: 15))
        merge.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertTrue(hasCount("0"), "Duplicate import must not overwrite existing history")
    }

    @MainActor func testPickerCancelAndRejectInvalidFiles() {
        let app = openSettings()
        showPicker(app)
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Cancel", "关闭", "取消", "關閉"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 20), app.debugDescription)
        cancel.tap()
        XCTAssertTrue(app.buttons["records.import"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["records.merge"].exists)
        for stem in ["TidePickerBad", "TidePickerWrong", "TidePickerEmpty"] {
            select(stem, app: app)
            let error = app.descendants(matching: .any)["records.error"].firstMatch
            XCTAssertTrue(error.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.buttons["records.import"].isHittable)
            XCTAssertFalse(app.buttons["records.merge"].exists)
        }
    }
}
