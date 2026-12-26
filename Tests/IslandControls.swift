import XCTest

/// Capture SpringBoard itself. Widget component renders are a separate test.
final class IslandControls: XCTestCase {
    @MainActor
    func testCompactAndExpanded() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-IslandSystemProbe", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        guard app.staticTexts["island.ready"].waitForExistence(timeout: 45) else {
            if app.staticTexts["island.unavailable"].exists {
                throw XCTSkip("The simulator did not grant a Live Activity")
            }
            XCTFail("Missing fixture or thumbnail")
            return
        }
        defer {
            app.activate()
            if app.buttons["island.end"].waitForExistence(timeout: 5) {
                app.buttons["island.end"].tap()
                _ = app.staticTexts["island.ended"].waitForExistence(timeout: 4)
            }
            app.terminate()
        }
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        _ = springboard.wait(for: .runningForeground, timeout: 4)
        // Wait for the OS transition, not a view in the background process.
        Thread.sleep(forTimeInterval: 3)
        let compact = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        compact.name = "SystemCompact"
        compact.lifetime = .keepAlways
        add(compact)
        let island = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: 32))
        island.press(forDuration: 1.1)
        Thread.sleep(forTimeInterval: 0.7)
        let expanded = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expanded.name = "SystemExpanded"
        expanded.lifetime = .keepAlways
        add(expanded)
        app.activate()
        XCTAssertTrue(app.staticTexts["island.updated"].waitForExistence(timeout: 8),
                      "No ActivityKit update after entering the background")
    }
}
