import XCTest

final class ViewerControls: XCTestCase {
    @MainActor
    func testAlbumCopyLink() throws {
        continueAfterFailure = false
        let app=XCUIApplication()
        app.launchArguments=["-TideUITest","-GalleryDarkProbe","-AppleLanguages","(zh-Hans)"]
        app.launch()
        let copy=app.buttons["viewer.copy"]
        XCTAssertTrue(copy.waitForExistence(timeout:45),"No link button for the album-only resource")
        print("GALLERY-HIT",copy.identifier,copy.label,copy.frame,copy.isHittable)
        XCTAssertTrue(copy.isHittable)
        XCTAssertGreaterThanOrEqual(copy.frame.width,51)
        XCTAssertGreaterThanOrEqual(copy.frame.height,51)
        XCTAssertFalse(copy.frame.intersects(app.buttons["viewer.quality"].frame))
        copy.coordinate(withNormalizedOffset:CGVector(dx:0.88,dy:0.5)).tap()
        let close=app.buttons["viewer.close"]
        close.coordinate(withNormalizedOffset:CGVector(dx:0.87,dy:0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout:15))
    }

    @MainActor
    func testGalleryControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-CheckVersions", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        var finished = false
        defer {
            if !finished {
                print("Gallery accessibility tree after failure", app.debugDescription)
            }
        }
        let tile = app.descendants(matching: .any)["photo.preview.0"]
        XCTAssertTrue(tile.waitForExistence(timeout: 40), "No photo tile")
        tile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let close = app.buttons["viewer.close"]
        let select = app.buttons["viewer.select"]
        let zoom = app.buttons["viewer.fit"]
        let quality = app.buttons["viewer.quality"]
        let share = app.buttons["viewer.share"]
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        for (button, name) in [(close,"close"), (select,"select"), (zoom,"zoom"), (quality,"specs"), (share,"share")] {
            XCTAssertTrue(button.waitForExistence(timeout: 10),name)
            print("GALLERY-HIT",button.identifier,button.label,button.frame,button.isHittable)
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
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        let png = app.buttons["photo.version.PNG.720"]
        XCTAssertTrue(png.waitForExistence(timeout: 10))
        if !png.isHittable { app.swipeUp() }
        png.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 15))
        XCTAssertTrue(quality.label.contains("PNG"), quality.label)
        XCTAssertTrue(quality.label.contains("720"), quality.label)
        quality.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 15))
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 15))
        finished = true
    }
}
