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
    @MainActor private func showPicker(_ app: XCUIApplication, buttonID: String = "records.import") {
        let button = app.buttons[buttonID]
        XCTAssertTrue(button.waitForExistence(timeout: 10), app.debugDescription)
        if !button.isHittable { app.swipeUp() }
        button.tap()
        // Wait for the system sheet before looking for the Chinese filename;
        // the settings screen also contains a noninteractive example label.
        let close = app.buttons.matching(NSPredicate(format: "label IN %@",
                            ["Close", "Cancel", "关闭", "取消", "關閉"])).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 20), "No system Files picker\n" + app.debugDescription)
    }

    @MainActor private func select(_ stem: String, app: XCUIApplication, buttonID: String = "records.import") {
        showPicker(app, buttonID: buttonID)
        let predicate = NSPredicate(format: "label BEGINSWITH[c] %@ OR identifier BEGINSWITH[c] %@", stem, stem)
        let files = app.descendants(matching: .any).matching(predicate)
        let item = files.firstMatch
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
        let prioritized = [app.cells.matching(predicate), app.icons.matching(predicate), app.buttons.matching(predicate), files]
        let candidates = prioritized.compactMap { group in
            group.allElementsBoundByIndex.first(where: { $0.exists && $0.isEnabled && $0.isHittable })
        }
        guard let target = candidates.first else {
            XCTFail("System Files did not enable \(stem)\n" + app.debugDescription)
            return
        }
        // Capture the pre-tap system state as well as the later successful preview.
        if stem == "拾流记录" {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "ActualExportInSystemFiles"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        target.tap()
        // Certain versions select first, then expose an explicit Open button.
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "開啟"])).firstMatch
        if confirm.waitForExistence(timeout: 2), confirm.isHittable { confirm.tap() }
    }

    @MainActor private func shelfFile(_ name: String, app: XCUIApplication) -> XCUIElement {
        let browse = app.buttons["records.localBrowse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10), app.debugDescription)
        if !browse.isHittable { app.swipeUp() }
        browse.tap()
        let row = app.buttons.matching(identifier: "records.local.file")
            .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(name) missing from the app's real shelf\n" + app.debugDescription)
        XCTAssertTrue(row.isEnabled && row.isHittable, row.debugDescription)
        return row
    }

    @MainActor private func assertHistory(_ count: Int, app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let history = app.descendants(matching: .any)["records.history"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10), app.debugDescription, file: file, line: line)
        let expected = String(count)
        let values = [history.label, history.value as? String].compactMap { $0 }
        let matches = values.contains { $0.range(of: "(?:^|[^0-9])" + expected + "(?:$|[^0-9])",
                                                  options: .regularExpression) != nil } || history.staticTexts[expected].exists
        XCTAssertTrue(matches, history.debugDescription, file: file, line: line)
    }

    /// Runs in a fresh, disposable Tide data container. The only seeded files have
    /// TidePicker* names. The production export button, not the host or test,
    /// creates the exact Chinese filename in Documents/记录备份.
    @MainActor private func makeGenuineExport() -> XCUIApplication {
        let app = openSettings()
        let merge = app.buttons["records.merge"]
        let result = app.descendants(matching: .any)["records.result"].firstMatch
        shelfFile("TidePickerValid.tidebackup", app: app).tap()
        XCTAssertTrue(merge.waitForExistence(timeout: 15), app.debugDescription)
        merge.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 15), app.debugDescription)
        assertHistory(2, app: app)

        let export = app.buttons["records.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 8), app.debugDescription)
        if !export.isHittable { app.swipeUp() }
        export.tap()
        // The share-file button only becomes available on a successful export.
        // Leave it untouched: selecting the file must be a new, real operation.
        XCTAssertTrue(app.buttons["records.exportShare"].waitForExistence(timeout: 20), app.debugDescription)
        assertHistory(2, app: app)
        return app
    }

    @MainActor func testActualExportThenSystemFilesSelectionAndMerge() {
        makeGenuineExport().terminate()
        let reopened = openSettings()
        select("拾流记录", app: reopened)
        let newMerge = reopened.buttons["records.merge"]
        XCTAssertTrue(newMerge.waitForExistence(timeout: 20), "Export wasn't selectable from system Files\n" + reopened.debugDescription)
        assertHistory(2, app: reopened)
        let shot = XCTAttachment(screenshot: reopened.screenshot())
        shot.name = "ActualExportSelectedInFiles"
        shot.lifetime = .keepAlways
        add(shot)
        reopened.buttons["records.discard"].tap()
        XCTAssertFalse(newMerge.exists)

        // Reopen the actual picker after cancelling the preview; select that
        // exact export again and explicitly merge. All rows are duplicates.
        select("拾流记录", app: reopened)
        XCTAssertTrue(newMerge.waitForExistence(timeout: 15), reopened.debugDescription)
        newMerge.tap()
        XCTAssertTrue(reopened.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
        assertHistory(0, app: reopened)

    }

    @MainActor func testActualExportThenLocalShelfCancelAndRelaunch() {
        // A separate new data container ensures this path can be verified even
        // if a particular Files provider or the other test is unavailable.
        makeGenuineExport().terminate()
        let reopened = openSettings()
        let newMerge = reopened.buttons["records.merge"]
        _ = shelfFile("拾流记录.tidebackup", app: reopened)
        let cancel = reopened.navigationBars.buttons["取消"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8), reopened.debugDescription)
        cancel.tap()
        XCTAssertFalse(newMerge.exists)
        shelfFile("拾流记录.tidebackup", app: reopened).tap()
        XCTAssertTrue(newMerge.waitForExistence(timeout: 15), reopened.debugDescription)
        assertHistory(2, app: reopened)
        reopened.buttons["records.discard"].tap()
        reopened.terminate()
        let relaunched = openSettings()
        shelfFile("拾流记录.tidebackup", app: relaunched).tap()
        let finalMerge = relaunched.buttons["records.merge"]
        XCTAssertTrue(finalMerge.waitForExistence(timeout: 15), relaunched.debugDescription)
        assertHistory(2, app: relaunched)
        finalMerge.tap()
        XCTAssertTrue(relaunched.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
        assertHistory(0, app: relaunched)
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

    // A different public UIKit mode: real Files, real open-in-place URL, same
    // verifier, and discarding this preview may not insert any records.
    @MainActor func testOriginalPickerDiscardsPreviewWithoutWriting() {
        let app = openSettings()
        select("TidePickerValid", app: app, buttonID: "records.importOriginal")
        let merge = app.buttons["records.merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 15), app.debugDescription)
        assertHistory(2, app: app)
        app.buttons["records.discard"].tap()
        XCTAssertFalse(merge.exists)
        XCTAssertFalse(app.descendants(matching: .any)["records.result"].firstMatch.exists)
        app.terminate()
        // This group started with no app records. If choosing or discarding
        // the ORIGINAL wrote anything, merging it now would add fewer than two.
        let restarted = openSettings()
        select("TidePickerValid", app: restarted, buttonID: "records.importOriginal")
        let actualMerge = restarted.buttons["records.merge"]
        XCTAssertTrue(actualMerge.waitForExistence(timeout: 15), restarted.debugDescription)
        actualMerge.tap()
        XCTAssertTrue(restarted.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
        assertHistory(2, app: restarted)
    }

    // The two files exist ONLY in a second app's Files-exposed Documents.
    // No delegate injection, delivered URL, app-local shelf or symlink.
    @MainActor func testCrossContainerCopyAndOpenInPlace() {
        let app = openSettings()
        let sourceName = "Tide Import Source"
        for (button, stem) in [("records.import", "TideExternalCopy"),
                               ("records.importOriginal", "TideExternalOriginal")] {
            showPicker(app, buttonID: button)
            func node(_ labels: [String]) -> XCUIElement? {
                let group = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", labels))
                return group.allElementsBoundByIndex.first { $0.exists && $0.isEnabled && $0.isHittable }
            }
            func file() -> XCUIElement? {
                let match = NSPredicate(format: "label BEGINSWITH[c] %@", stem)
                for group in [app.cells.matching(match), app.icons.matching(match), app.buttons.matching(match)] {
                    if let hit = group.allElementsBoundByIndex.first(where: { $0.exists && $0.isEnabled && $0.isHittable }) { return hit }
                }
                return node([stem + ".tidebackup", stem])
            }
            // Providers can restore Recents, a folder, or the previous location.
            for _ in 0..<8 {
                if file() != nil { break }
                if let source = node([sourceName]) { source.tap(); continue }
                if let local = node(["On My iPhone", "我的 iPhone", "在我的 iPhone 上", "我的 iPhone 上"]) { local.tap(); continue }
                let back = app.navigationBars.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label IN %@",
                    ["Back", "返回", "Browse", "浏览", "瀏覽", "Locations", "位置", "拾流", "Tide"])).firstMatch
                if back.exists && back.isHittable { back.tap(); continue }
                if let browse = node(["Browse", "浏览", "瀏覽"]) { browse.tap(); continue }
                break
            }
            guard let hit = file() else {
                XCTFail("External fixture was not selectable in system Files: " + app.debugDescription)
                return
            }
            hit.tap()
            let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "開啟"])).firstMatch
            if confirm.waitForExistence(timeout: 2), confirm.isHittable { confirm.tap() }
            let merge = app.buttons["records.merge"]
            XCTAssertTrue(merge.waitForExistence(timeout: 20), app.debugDescription)
            assertHistory(2, app: app)
            if button == "records.import" {
                app.buttons["records.discard"].tap()
                XCTAssertFalse(merge.exists)
            } else {
                merge.tap()
                XCTAssertTrue(app.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
                assertHistory(2, app: app)
            }
        }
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
