import XCTest

#if targetEnvironment(simulator)
/// This group runs on the disposable acceptance simulator, not on a user's
/// device. The only copy named TideExternalHandoff lives under an ordinary folder exported by the separate fixture app
/// through the native Save to Files UI. Open With is a document handoff, NOT a test of a
/// share extension, the in-app picker, iCloud, or a third-party cloud provider.
final class RecordDocumentHandoffTests: XCTestCase {
    @MainActor private func evidence(_ app: XCUIApplication, _ stage: String) {
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "DocumentOpen-\(stage)-AX"
        tree.lifetime = .keepAlways
        add(tree)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "DocumentOpen-\(stage)-Screen"
        image.lifetime = .keepAlways
        add(image)
    }

    @MainActor private func tapChoice(_ app: XCUIApplication, labels: [String], stage: String) -> Bool {
        // Only choose the named document handler or the system's Open With
        // action. In particular, never match the unrelated “用拾流下载” share
        // extension, the test-source app, a default-app change, or Quick Look.
        let match = NSPredicate(format: "label IN %@", labels)
        let visibleTitle = app.descendants(matching: .any).matching(match).firstMatch
        guard visibleTitle.waitForExistence(timeout: 8) else {
            evidence(app, stage + "-Missing")
            XCTFail("System Files did not expose the expected \(stage) control: \(labels). See attached AX and screenshot.")
            return false
        }
        for group in [app.menuItems, app.buttons, app.cells, app.staticTexts] {
            if let control = group.matching(match).allElementsBoundByIndex.first(where: { $0.isEnabled && $0.isHittable }) {
                control.tap()
                return true
            }
        }
        evidence(app, stage + "-Vanished")
        XCTFail("The \(stage) control vanished before it could be tapped")
        return false
    }

    @MainActor private func openFromFiles(_ files: XCUIApplication, tide: XCUIApplication, stage: String) {
        files.activate()
        XCTAssertTrue(files.wait(for: .runningForeground, timeout: 18), "System Files is not in the foreground")
        let navigator = TideFilesNavigator(test: self, app: files)
        guard let row = navigator.entry(
            stem: "TideExternalHandoff", path: [["Tide QA Backups"]]
        ) else { return } // navigator retains its failure evidence
        XCTAssertTrue(row.exists && row.isHittable && row.isEnabled)
        navigator.touchPoint(in: row).press(forDuration: 1)
        guard tapChoice(files, labels: ["打开方式", "打開方式", "開啟方式", "Open With", "Open With…"], stage: stage + "-OpenWith") else { return }
        // On iOS 27.2 Files shows the app name over a "Default" subtitle.
        // VoiceOver combines them as exactly "Tide, Default" (A/B run 7).
        // Keep exact title matches and still require a genuine OS handoff,
        // verified preview, and both cold/warm paths; don't pick Quick Look.
        guard tapChoice(files, labels: ["拾流", "Tide", "拾流（默认）", "拾流（預設）", "Tide (Default)", "Tide, Default", "在拾流中打开", "在“拾流”中打开", "Open in Tide", "Open in “Tide”"], stage: stage + "-TideHandler") else { return }
        // Do NOT manually launch or activate Tide here. Only the OS's chosen
        // document handler can bring the product to the foreground.
        guard tide.wait(for: .runningForeground, timeout: 20) else {
            evidence(files, stage + "-NoHandoff")
            XCTFail("Files did not activate Tide after selecting its document handler")
            return
        }
        // The harness pre-revokes Photos in this disposable container. No
        // notification/photo permission, sign-in, or generic system consent
        // dialog is accepted by this test to make it pass.
        let merge = tide.buttons["records.merge"]
        guard merge.waitForExistence(timeout: 20), merge.isHittable else {
            evidence(tide, stage + "-NoPreview")
            XCTFail("Tide was activated by Files but did not show its verified backup preview")
            return
        }
        print("TIDEFILES document-open " + stage + " route=OpenWith state=target-foreground verified-preview")
        evidence(tide, stage + "-OpenWith-VerifiedPreview")
    }

    @MainActor private func assertCount(_ count: Int, app: XCUIApplication,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let history = app.descendants(matching: .any)["records.history"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 8), file: file, line: line)
        let number = String(count)
        let tokens = [history.label, history.value as? String].compactMap { $0 }
        XCTAssertTrue(tokens.contains { $0.range(of: "(?:^|[^0-9])" + number + "(?:$|[^0-9])", options: .regularExpression) != nil }
                      || history.staticTexts[number].exists, history.debugDescription, file: file, line: line)
    }

    @MainActor func testFilesOpensExternalBackupForPreviewAndMerge() {
        continueAfterFailure = false
        let tide = XCUIApplication()
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        // Cold entry first, followed by another Open With when the previous
        // (now-discarded) review is still presented in the warm process.
        if tide.state != .notRunning { tide.terminate() }
        openFromFiles(files, tide: tide, stage: "Cold")
        assertCount(2, app: tide)
        let merge = tide.buttons["records.merge"]
        tide.buttons["records.discard"].tap()
        XCTAssertTrue(merge.waitForNonExistence(timeout: 5), "Discarded preview remained visible")
        openFromFiles(files, tide: tide, stage: "Warm")
        assertCount(2, app: tide)
        merge.tap()
        XCTAssertTrue(tide.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 12))
        // The first preview/discard cannot have imported anything.
        assertCount(2, app: tide)
        evidence(tide, "Merged")
    }
}
#endif
