import XCTest
import UIKit

#if targetEnvironment(simulator)
/// Run against the isolated simulator fixtures only. No clearing of user
/// caches, clipboard access, or Photos writes is needed for these gestures.
final class RecordInteractionControls: XCTestCase {
    @MainActor private func launch(_ flag: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", flag, "-AppleLanguages", "(zh-Hans)", "-autoClip", "NO"]
        app.launch()
        return app
    }

    @MainActor private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor func testCenteredCleanup() {
        let app = launch("-StorageProbe")
        let web = app.buttons["storage.cache.web"]
        let clear = app.buttons["storage.clearSelection"]
        XCTAssertTrue(web.waitForExistence(timeout: 40), app.debugDescription)
        web.tap()
        XCTAssertTrue(clear.isEnabled)
        app.swipeUp()
        clear.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8), app.debugDescription)
        let cancel = alert.buttons["取消"]
        XCTAssertTrue(cancel.isHittable && alert.buttons["清理所选"].isHittable)
        capture("TideCleanup")
        let frame = alert.frame, window = app.frame
        print("TIDE-UI cleanup", frame, window)
        XCTAssertEqual(frame.midX, window.midX, accuracy: 8)
        XCTAssertEqual(frame.midY, window.midY, accuracy: window.height * 0.08)
        cancel.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(clear.isEnabled)
    }

    @MainActor private func swipe(_ app: XCUIApplication, at y: CGFloat, right: Bool) {
        let mid = (y - app.frame.minY) / app.frame.height
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.11 : 0.88, dy: mid))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.95 : 0.12, dy: mid))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.06)
    }

    @MainActor private func checkRemoval(fixture: String, title: String, right: Bool) {
        let app = launch(fixture)
        let record = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 45), app.debugDescription)
        let y = record.frame.midY
        swipe(app, at: y, right: false)
        let delete = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "record.delete", "删除"
        )).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 6), app.debugDescription)
        let share = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "分享")).firstMatch
        XCTAssertTrue(delete.isHittable && share.isHittable, app.debugDescription)
        let name = right ? "TideHistory" : "TideDownload"
        capture(name + "Actions")
        delete.tap()
        let capsule = app.buttons["record.confirmDelete"]
        XCTAssertTrue(capsule.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(capsule.isHittable && !app.alerts.firstMatch.exists)
        XCTAssertGreaterThan(capsule.frame.width, capsule.frame.height * 1.6)
        capture(name + "Capsule")
        print("TIDE-UI", name, capsule.frame)
        if right { swipe(app, at: capsule.frame.midY, right: true) }
        else { capsule.tap() }
        XCTAssertTrue(capsule.waitForNonExistence(timeout: 6))
        XCTAssertTrue(record.waitForNonExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor func testDownloadTap() {
        checkRemoval(fixture: "-RecordSwipeProbe", title: "海边的日落", right: false)
    }

    @MainActor func testHistorySwipe() {
        checkRemoval(fixture: "-FavoritesProbe", title: "Sunset · 01", right: true)
    }
}

#endif

final class ViewerControls: XCTestCase {
    @MainActor
    private func open(_ fixture: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", fixture, "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        let tile = app.descendants(matching: .any)["photo.preview.0"]
        XCTAssertTrue(tile.waitForExistence(timeout: 45), "No photo tile\n" + app.debugDescription)
        tile.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["viewer.close"].waitForExistence(timeout: 30), app.debugDescription)
        return app
    }

    @MainActor @discardableResult
    private func target(_ name: String, in app: XCUIApplication) throws -> CGRect {
        let button = app.buttons["viewer." + name]
        XCTAssertTrue(button.waitForExistence(timeout: 10), name + "\n" + app.debugDescription)
        let snapshot = try button.snapshot()
        let frame = snapshot.frame
        let hittable = button.isHittable
        print("GALLERY-HIT", snapshot.identifier, snapshot.label, frame, hittable)
        XCTAssertTrue(hittable, name)
        XCTAssertGreaterThanOrEqual(frame.width, 51.95, name)
        XCTAssertGreaterThanOrEqual(frame.height, 51.95, name)
        return frame
    }

    @MainActor
    func testBatchSelectionAndReturn() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-TideUITest","-LinkBatchProbe","-AppleLanguages","(zh-Hans)"]
        app.launch()
        let pick=app.buttons["batch.pick.0"]
        let all=app.buttons["batch.selectAll"]
        let confirm=app.buttons["batch.download"]
        let failed=app.buttons["batch.failedOnly"]
        XCTAssertTrue(pick.waitForExistence(timeout:45),app.debugDescription)
        XCTAssertTrue(confirm.isEnabled)
        let initial=confirm.label
        pick.tap()
        XCTAssertNotEqual(confirm.label,initial)
        pick.tap()
        XCTAssertEqual(confirm.label,initial)
        all.tap()
        XCTAssertFalse(confirm.isEnabled)
        all.tap()
        XCTAssertTrue(confirm.isEnabled)
        failed.tap()
        XCTAssertTrue(app.buttons["batch.preview.3"].waitForExistence(timeout:6))
        XCTAssertTrue(pick.waitForNonExistence(timeout:5))
        failed.tap()
        XCTAssertTrue(pick.waitForExistence(timeout:5))
        pick.tap()
        let saved=confirm.label
        app.buttons["batch.close"].tap()
        let recent=app.buttons["home.recentBatch"]
        XCTAssertTrue(recent.waitForExistence(timeout:8))
        recent.tap()
        XCTAssertTrue(pick.waitForExistence(timeout:8))
        XCTAssertEqual(confirm.label,saved)
        print("BATCH-HIT",initial,saved)
        checkCaptionSelection(in:app)
    }

    @MainActor
    private func checkCaptionSelection(in app:XCUIApplication) {
        // The first sample contains a real body and two local media choices.
        // Exercise the text branch without invoking Files or the pasteboard.
        let picker=app.descendants(matching:.any)["batch.media"]
        XCTAssertTrue(picker.waitForExistence(timeout:8),app.debugDescription)
        picker.tap()
        // Native inline picker menus can expose just the localized title.
        let option=app.descendants(matching:.any).matching(NSPredicate(
            format:"identifier == %@ OR label == %@ OR label == %@","batch.captionMode","文案","Caption"
        )).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout:8),app.debugDescription)
        option.tap()
        let save=app.buttons["batch.saveCaptions"]
        XCTAssertTrue(save.waitForExistence(timeout:8),app.debugDescription)
        XCTAssertTrue(app.buttons["batch.download"].waitForNonExistence(timeout:5))
        let all=app.buttons["batch.selectAll"]
        all.tap() // The previous check left the first post unchecked.
        XCTAssertTrue(save.isEnabled)
        let full=save.label
        all.tap()
        XCTAssertFalse(save.isEnabled)
        app.buttons["batch.pick.0"].tap()
        XCTAssertTrue(save.isEnabled && save.isHittable)
        XCTAssertNotEqual(save.label,full)
        let single=save.label
        app.buttons["batch.preview.0"].tap()
        let detail=app.buttons["detail.saveCaption"]
        if !detail.waitForExistence(timeout:6) || !detail.isHittable {app.swipeUp()}
        XCTAssertTrue(detail.waitForExistence(timeout:8),app.debugDescription)
        XCTAssertTrue(detail.isEnabled && detail.isHittable,app.debugDescription)
        let copy=app.descendants(matching:.any).matching(identifier:"detail.copyCaption").firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout:5),app.debugDescription)
        for control in [copy,detail] {
            let frame=control.frame
            XCTAssertTrue(control.isEnabled && control.isHittable,app.debugDescription)
            XCTAssertGreaterThanOrEqual(frame.width,43.95,control.label)
            XCTAssertGreaterThanOrEqual(frame.height,43.95,control.label)
            print("BATCH-HIT caption-control",control.identifier,control.label,frame)
        }
        XCTAssertFalse(copy.frame.intersects(detail.frame))
        print("BATCH-HIT caption",full,single,detail.label)
    }

    @MainActor
    func testGalleryControls() throws {
        let app = open("-CheckVersions")
        let close = app.buttons["viewer.close"]
        let select = app.buttons["viewer.select"]
        let zoom = app.buttons["viewer.fit"]
        let quality = app.buttons["viewer.quality"]
        let closeRect = try target("close", in: app)
        let selectRect = try target("select", in: app)
        let zoomRect = try target("fit", in: app)
        let specsRect = try target("quality", in: app)
        let shareRect = try target("share", in: app)
        XCTAssertFalse(closeRect.intersects(selectRect))
        XCTAssertFalse(zoomRect.intersects(specsRect))
        XCTAssertFalse(specsRect.intersects(shareRect))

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
        XCTAssertTrue(done.waitForExistence(timeout: 15), app.debugDescription)
        let png = app.buttons["photo.version.PNG.720"]
        // In a medium sheet a List only creates its on-screen rows.
        if !png.waitForExistence(timeout: 5) || !png.isHittable { app.swipeUp() }
        XCTAssertTrue(png.waitForExistence(timeout: 15), "No PNG option\n" + app.debugDescription)
        XCTAssertTrue(png.isHittable, app.debugDescription)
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
    }

    @MainActor
    func testGalleryPagingAndVisibility() throws {
        let app = open("-CheckPaging")
        let close = app.buttons["viewer.close"]
        let select = app.buttons["viewer.select"]
        let description = app.buttons["viewer.quality"]
        let original = select.label
        select.tap()
        let picked = select.label
        XCTAssertNotEqual(original, picked)
        // The transparent area between the control rows must pass through
        // to the underlying photo, even after a control was pressed.
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        middle.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertEqual(select.label, picked)

        func waitForDimension(_ dimension: String) {
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS %@", dimension), object: description
            )
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 12), .completed, description.label)
        }
        app.swipeLeft()
        waitForDimension("810")
        XCTAssertEqual(select.label, original)
        app.swipeRight()
        waitForDimension("1080")
        XCTAssertEqual(select.label, picked)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 12))

        let second = app.descendants(matching: .any)["photo.preview.1"]
        XCTAssertTrue(second.waitForExistence(timeout: 12))
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForExistence(timeout: 12))
        waitForDimension("810")
        XCTAssertEqual(select.label, original)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 12))
    }

    @MainActor
    func testSourceCopyLink() throws {
        // Navigate via the actual tile, independently of screenshot timing.
        let app = open("-CheckAlbumLink")
        let copyRect = try target("copy", in: app)
        let quality = app.buttons["viewer.quality"]
        XCTAssertFalse(copyRect.intersects(quality.frame))
        quality.tap()
        // The URL cannot load. A successful row requires Photos metadata.
        let jpeg = app.buttons["photo.version.JPEG.1440"]
        XCTAssertTrue(jpeg.waitForExistence(timeout: 15), app.debugDescription)
        let done = app.buttons["photo.options.done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 15))
        app.buttons["viewer.copy"].coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
        let close = app.buttons["viewer.close"]
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.87, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 15))
    }
}

#if targetEnvironment(simulator)
final class FirstInputControls: XCTestCase {
    @MainActor
    func testHomeInputWhileInventoryWaits() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-FirstInputProbe", "-autoClip", "NO", "-AppleLanguages", "(en)"]
        app.launch()
        defer { app.terminate() }

        let waiting = app.buttons["firstInput.waiting"]
        XCTAssertTrue(waiting.waitForExistence(timeout: 40), "The initial inventory read did not reach the gate")
        let field = app.descendants(matching: .any).matching(identifier: "home.input").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertTrue(field.isEnabled && field.isHittable)
        field.tap()
        field.typeText("6204")
        XCTAssertEqual(field.value as? String, "6204")
        XCTAssertTrue(waiting.exists, "The queue finished before the test released the gate")

        field.typeText("7")
        XCTAssertTrue(app.buttons["firstInput.ready"].waitForExistence(timeout: 40),
                      "The foreground did not finish the original scan automatically")
        XCTAssertEqual(field.value as? String, "62047")
        print("FIRST-INPUT-HIT: input accepted before the scan and retained after activation")
    }
}
#endif

/// The first frame can still be the extraction tab. Only accept an actual
/// History title and a persisted fixture row after the app has restarted.
final class HistoryControls: XCTestCase {
    @MainActor
    func testHistoryAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let fixture = pad ? "-PadHistoryProbe" : "-FavoritesProbe"
        let name = pad ? "PadHistory" : "PhoneHistory"
        func start(_ argument: String) {
            app.launchArguments = ["-TideUITest", argument, "-AppleLanguages", "(zh-Hans)", "-autoClip", "NO"]
            app.launch()
        }
        func snapshot(_ label: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = label
            shot.lifetime = .keepAlways
            add(shot)
        }
        func requireHistory() -> Bool {
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Sunset · 01")).firstMatch
            guard row.waitForExistence(timeout: 70) else { return false }
            let title = app.navigationBars.matching(identifier: "历史").firstMatch
            return title.exists || app.navigationBars.staticTexts.matching(identifier: "历史").firstMatch.exists ||
                app.staticTexts.matching(identifier: "历史").firstMatch.waitForExistence(timeout: 8)
        }
        start(fixture)
        guard requireHistory() else {
            snapshot(name + "SeedFailure")
            XCTFail("History did not display the saved fixture\n" + app.debugDescription)
            return
        }
        if pad { snapshot(name + "Detail") }
        app.terminate()
        start("-HistoryProbe")
        guard requireHistory() else {
            snapshot(name + "ReadFailure")
            XCTFail("History did not restore the saved fixture after relaunch\n" + app.debugDescription)
            return
        }
        snapshot(name)
        print("HISTORY-READY", name, "title and persisted record after relaunch")
    }
}
