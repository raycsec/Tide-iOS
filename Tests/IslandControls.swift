import XCTest
import UIKit

/// Capture SpringBoard itself. Widget component renders are a separate test.
final class IslandControls: XCTestCase {
    @MainActor
    private func capture(_ name: String, _ shot: XCUIScreenshot? = nil) {
        let image = XCTAttachment(screenshot: shot ?? XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    // The first row of Home Screen icons is covered by the expanded Island.
    // Compare a strip below the compact sensor, far from the clock and radio.
    @MainActor
    private func strip(_ screen: XCUIScreenshot) -> Data? {
        guard let pixels = screen.image.cgImage else { return nil }
        let w = CGFloat(pixels.width)
        let rect = CGRect(x: w * 0.1, y: w * 0.19, width: w * 0.8, height: w * 0.12)
        guard let band = pixels.cropping(to: rect.integral) else { return nil }
        return UIImage(cgImage: band).pngData()
    }

    @MainActor
    private func wait(_ app: XCUIApplication, for expected: String) -> Bool {
        let status = app.descendants(matching: .any)["island.status"]
        let deadline = Date(timeIntervalSinceNow: 30)
        var last = ""
        while Date() < deadline {
            if status.exists {
                let label = status.label
                if label != last { print("ISLAND-STATUS", label); last = label }
                if label == expected { return true }
                if label == "unavailable" || label == "invalid" { break }
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        capture("IslandFailure")
        print("ISLAND-STATUS expected", expected, "found", last, app.debugDescription)
        return false
    }

    @MainActor
    func testCompactAndExpanded() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-IslandSystemProbe", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        let start = app.buttons["island.start"]
        guard start.waitForExistence(timeout: 30) else {
            capture("IslandFailure")
            XCTFail("No Start button\n" + app.debugDescription)
            return
        }
        start.tap()
        XCTAssertTrue(wait(app, for: "ready"), "Could not start a Live Activity")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        _ = springboard.wait(for: .runningForeground, timeout: 5)
        Thread.sleep(forTimeInterval: 5)
        let compact = XCUIScreen.main.screenshot()
        capture("SystemCompact", compact)
        // Stay clear of the camera cutout. Target the thumbnail, not the
        // middle of the sensor, on the test phone's portrait Home Screen.
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        top.withOffset(CGVector(dx: -72, dy: 32)).press(forDuration: 1.05)
        Thread.sleep(forTimeInterval: 0.8)
        var expanded = XCUIScreen.main.screenshot()
        let original = try XCTUnwrap(strip(compact))
        if strip(expanded) == original {
            // Some simulator models accept the trailing progress target only.
            top.withOffset(CGVector(dx: 72, dy: 32)).press(forDuration: 1.1)
            Thread.sleep(forTimeInterval: 0.8)
            expanded = XCUIScreen.main.screenshot()
        }
        capture("SystemExpanded", expanded)
        let detail = try XCTUnwrap(strip(expanded))
        XCTAssertNotEqual(original, detail, "A long press left the Home Screen unchanged")

        app.activate()
        XCTAssertTrue(wait(app, for: "updated"), "No update after entering the background")
        app.buttons["island.end"].tap()
        XCTAssertTrue(wait(app, for: "ended"), "Could not retire test activity")
        app.terminate()
    }
}
