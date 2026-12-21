import XCTest

final class ViewerControls: XCTestCase {
    @MainActor
    func testGalleryControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-GalleryProbe", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        let close = app.buttons["viewer.close"]
        let select = app.buttons["viewer.select"]
        let zoom = app.buttons["viewer.fit"]
        let quality = app.buttons["viewer.quality"]
        let share = app.buttons["viewer.share"]
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        for button in [close, select, zoom, quality, share] {
            XCTAssertTrue(button.waitForExistence(timeout: 5), button.identifier)
            XCTAssertTrue(button.isHittable, button.identifier)
            XCTAssertGreaterThanOrEqual(button.frame.size.width, 51, button.identifier)
            XCTAssertGreaterThanOrEqual(button.frame.size.height, 51, button.identifier)
        }
        XCTAssertFalse(zoom.frame.intersects(quality.frame))
        XCTAssertFalse(quality.frame.intersects(share.frame))
        let initial = select.label
        select.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        XCTAssertNotEqual(select.label, initial)
        select.tap()
        XCTAssertEqual(select.label, initial)
        let fitLabel = zoom.label
        zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        XCTAssertNotEqual(zoom.label, fitLabel)
        zoom.tap()
        XCTAssertEqual(zoom.label, fitLabel)
        quality.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        let done = app.buttons["photo.options.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
    }
}
