import XCTest
import UIKit

/// Pixel checks for the blue, white-sun file in ActivityProbe.systemFixture().
/// Input is the upper portion of an unmodified portrait screenshot, in sRGB.
/// The UI test asks for two *different presentations* of that same fixture.
/// Precise text, file percentage and byte matching stay in the archive audit.
private struct IslandPixels {
    enum Phase: String { case compact, expanded }
    struct Match {
        let phase: Phase
        let leading: (Int, Int)
        let trailing: (Int, Int)
    }

    private struct Box {
        var x: Int, y: Int, right: Int, bottom: Int, count: Int
        var w: Int { right - x }
        var h: Int { bottom - y }
        var center: (Int, Int) { ((x + right) / 2, (y + bottom) / 2) }
    }

    let rgba: [UInt8]
    let width: Int
    let height: Int

    // Find connected black backplates and blue subjects in a single pass.
    // Retain candidate bounds only. Reject status text, thin strokes and
    // tiny light-blue details before examining the more expensive features.
    private func regions() -> (plates: [Box], photos: [Box]) {
        var mask = [UInt8](repeating: 0, count: width * height)
        for i in mask.indices {
            let j = i * 4
            let r = Int(rgba[j]), g = Int(rgba[j+1]), b = Int(rgba[j+2])
            if max(r,g,b) < 15 { mask[i] = 1 }
            else if b > 110, b - r > 50, b - g > 12, g + 20 > r { mask[i] = 2 }
        }
        var plates = [Box](), photos = [Box]()
        var queue = [Int]()
        for seed in mask.indices where mask[seed] != 0 {
            let tone = mask[seed]
            queue.removeAll(keepingCapacity: true)
            func enqueue(_ i: Int) {
                if mask[i] == tone { mask[i] = 0; queue.append(i) }
            }
            enqueue(seed)
            var left = width, top = height, right = 0, bottom = 0, head = 0
            while head < queue.count {
                let i = queue[head], x = i % width, y = i / width
                left = min(left, x); right = max(right, x + 1)
                top = min(top, y); bottom = max(bottom, y + 1)
                if x > 0 { enqueue(i-1) }
                if x+1 < width { enqueue(i+1) }
                if y > 0 { enqueue(i-width) }
                if y+1 < height { enqueue(i+width) }
                head += 1
            }
            let box = Box(x: left, y: top, right: right, bottom: bottom, count: head)
            guard 5 * head > 2 * box.w * box.h else { continue }
            if tone == 1 {
                guard box.w > width / 3, box.h > width / 23,
                      abs(box.center.0 - width / 2) < width / 10,
                      top < width / 7, bottom < height else { continue }
                plates.append(box)
            } else if box.w > width / 28, box.w < width / 7,
                      abs(box.w - box.h) < box.w / 4 {
                photos.append(box)
            }
        }
        return (plates, photos)
    }

    // The fixture has a pale sun near the top center. Its lower third is
    // dark blue. The app icon, a plain download arrow and blue wallpaper
    // alone must not be accepted as the active item's thumbnail.
    private func matchesPhoto(_ box: Box) -> Bool {
        var sun = 0, sky = 0, sea = 0
        for y in box.y..<box.bottom {
            for x in (box.x + box.w/5)..<(box.right - box.w/5) {
                let i = 4 * (y * width + x)
                let r = Int(rgba[i]), g = Int(rgba[i+1]), b = Int(rgba[i+2])
                if y < box.center.1 {
                    if min(r,g,b) > 175, abs(r-b) < 65 { sun += 1 }
                    if g > 110, b > 165, b - r > 60 { sky += 1 }
                } else if g < 115, b >= 110, b - g > 50 {
                    sea += 1
                }
            }
        }
        let area = box.w * box.h
        return sun > area / 60 && sun < area / 7 && min(sky,sea) > area / 12
    }

    // Right-hand progress in compact or expanded mode. Use the actual
    // position of the glyphs/ring as the optional second press target.
    private func amount(in box: Box, alongside photo: Box) -> (Int, Int)? {
        var sx = 0, sy = 0, n = 0
        let top = max(box.y, photo.center.1 - photo.h)
        let end = min(box.bottom, photo.center.1 + photo.h)
        for y in top..<end {
            for x in (box.right - box.w/3)..<box.right {
                let i = 4 * (y * width + x)
                if min(rgba[i],rgba[i+1],rgba[i+2]) >= 115 {
                    sx += x; sy += y; n += 1
                }
            }
        }
        guard n > photo.w * photo.h / 22 else { return nil }
        return (sx/n,sy/n)
    }

    // The post-Home state is (2 + 0.375) / 3. A 70% pre-update frame,
    // indeterminate card or all-black menu must fail even when the desktop
    // behind it has also changed. Require neighboring rows with a long,
    // continuous tinted fill and a visible neutral tail.
    private func hasUpdatedTrack(in box: Box, below photo: Box) -> Bool {
        var previous = -2
        for y in max(photo.bottom, box.y + box.h/4)..<(box.bottom - box.h/6) {
            var fill = 0
            for x in box.x..<box.right {
                let i = 4 * (y * width + x)
                let r = Int(rgba[i]), g = Int(rgba[i+1]), b = Int(rgba[i+2])
                if r > 90, b - r >= 10, g >= r, b >= g { fill += 1; continue }
                if fill > box.w/2, x - fill < box.x + box.w/5 {
                    var end = x
                    while end < box.right {
                        let j = 4 * (y * width + end)
                        let a = Int(rgba[j]), c = Int(rgba[j+1]), d = Int(rgba[j+2])
                        if min(a,c,d) < 14 || max(a,c,d) > 135 || abs(d - a) > 21 { break }
                        end += 1
                    }
                    let ratio = Double(fill) / Double(fill + end - x)
                    if end > box.right - box.w/5, end - x > box.w/10,
                       abs(ratio - 0.79167) < 0.025 {
                        if previous == y - 1 { return true }
                        previous = y
                    }
                    break
                }
                fill = 0
            }
        }
        return false
    }

    func identify() -> Match? {
        guard (160...2048).contains(width), (1...width).contains(height),
              rgba.count == width * height * 4 else { return nil }
        let (plates, photos) = regions()
        for plate in plates {
            let compact = plate.h < width/6 && plate.w < width*85/100 && plate.w > plate.h*3
            let expanded = plate.h >= width/6 && plate.h < width/2 && plate.w > width*2/3
            guard compact || expanded else { continue }
            for photo in photos {
                guard photo.x >= plate.x, photo.right <= plate.x + plate.w/3,
                      photo.y >= plate.y, photo.bottom < plate.bottom,
                      compact ? abs(photo.center.1 - plate.center.1) < plate.h/4 :
                                photo.bottom < plate.y + plate.h/2,
                      matchesPhoto(photo),
                      let value = amount(in: plate, alongside: photo) else { continue }
                if expanded && !hasUpdatedTrack(in: plate, below: photo) { continue }
                return Match(phase: compact ? .compact : .expanded, leading: photo.center, trailing: value)
            }
        }
        return nil
    }
}

/// Only the dedicated ActivityKit fixture is launched by this UI test.
final class IslandControls: XCTestCase {
    private struct Observation {
        let screenshot: XCUIScreenshot
        let phase: IslandPixels.Phase?
        let leading: CGVector
        let trailing: CGVector
    }

    @MainActor private func capture(_ name: String, _ shot: XCUIScreenshot) {
        let artifact = XCTAttachment(screenshot: shot)
        artifact.name = name
        artifact.lifetime = .keepAlways
        add(artifact)
    }

    @MainActor private func fail(_ message: String, shot: XCUIScreenshot? = nil) {
        capture("IslandFailure", shot ?? XCUIScreen.main.screenshot())
        print("ISLAND-STATUS unverified", message)
        XCTFail(message)
    }

    @MainActor private func observe() -> Observation {
        let shot = XCUIScreen.main.screenshot()
        let none = Observation(screenshot: shot, phase: nil, leading: .zero, trailing: .zero)
        guard let image = shot.image.cgImage, image.height > image.width,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return none }
        let cropHeight = image.width * 3 / 5
        guard let top = image.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(image.width),
                                                  height: CGFloat(cropHeight))) else { return none }
        let width = min(540, image.width), height = width * 3 / 5
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { bytes -> Bool in
            let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: 4 * width, space: space,
                                          bitmapInfo: bitmap) else { return false }
            context.interpolationQuality = .medium
            context.draw(top, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        guard drawn, let hit = IslandPixels(rgba: data, width: width, height: height).identify() else { return none }
        func offset(_ point: (Int,Int)) -> CGVector {
            CGVector(dx: CGFloat(point.0) / CGFloat(width),
                     dy: CGFloat(point.1) / CGFloat(height) * CGFloat(cropHeight) / CGFloat(image.height))
        }
        return Observation(screenshot: shot, phase: hit.phase,
                           leading: offset(hit.leading), trailing: offset(hit.trailing))
    }

    @MainActor private func sample(_ phase: IslandPixels.Phase, timeout: TimeInterval) -> Observation {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let shot = observe()
            if shot.phase == phase || ProcessInfo.processInfo.systemUptime >= deadline { return shot }
            Thread.sleep(forTimeInterval: 0.35)
        }
    }

    @MainActor private func wait(_ app: XCUIApplication, for expected: String) -> Bool {
        let status = app.descendants(matching: .any)["island.status"]
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var last = ""
        while ProcessInfo.processInfo.systemUptime < deadline {
            if status.exists {
                let label = status.label
                if label != last { print("ISLAND-STATUS", label); last = label }
                if label == expected { return true }
                if label == "unavailable" || label == "invalid" { break }
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        fail("Expected \(expected), saw \(last). \(app.debugDescription)")
        return false
    }

    @MainActor private func canTap(_ button: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if button.exists && button.isHittable { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    @MainActor func testCompactAndExpanded() {
        // Every known failure is followed by an explicit return. Let Swift
        // run the defer below after recording the screenshot and XCTest error.
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-TideUITest", "-IslandSystemProbe", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        var needsEnd = false
        defer {
            if needsEnd, app.state != .notRunning {
                app.activate()
                let end = app.buttons["island.end"]
                if end.waitForExistence(timeout: 3), end.isHittable { end.tap() }
            }
            app.terminate()
        }
        let start = app.buttons["island.start"]
        guard canTap(start, timeout: 30) else {
            fail("The fixture's Start button is unavailable")
            return
        }
        start.tap()
        guard wait(app, for: "ready") else { return }
        needsEnd = true
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        guard home.wait(for: .runningForeground, timeout: 6) else {
            fail("SpringBoard did not become active")
            return
        }
        // Give the background update time to arrive after the Home transition.
        Thread.sleep(forTimeInterval: 4)
        let compact = sample(.compact, timeout: 6)
        guard compact.phase == .compact, home.state == .runningForeground else {
            fail("No verified compact fixture on SpringBoard. No press sent.", shot: compact.screenshot)
            return
        }
        capture("SystemCompact", compact.screenshot)
        print("ISLAND-STATUS compact fixture located", compact.leading, compact.trailing)
        home.coordinate(withNormalizedOffset: compact.leading).press(forDuration: 1.05)
        var expanded = sample(.expanded, timeout: 3)
        // Only retry over an identified compact Island, using its latest
        // measured trailing target. Never press arbitrary Home Screen icons.
        if expanded.phase == .compact, home.state == .runningForeground {
            home.coordinate(withNormalizedOffset: expanded.trailing).press(forDuration: 1.1)
            expanded = sample(.expanded, timeout: 3)
        }
        guard expanded.phase == .expanded, app.state != .runningForeground else {
            fail("No verified expanded fixture with a 79% progress bar.", shot: expanded.screenshot)
            return
        }
        capture("SystemExpanded", expanded.screenshot)
        print("ISLAND-STATUS expanded fixture and updated progress verified")
        app.activate()
        guard wait(app, for: "updated") else { return }
        let end = app.buttons["island.end"]
        guard canTap(end, timeout: 4) else {
            fail("The fixture's End button is unavailable")
            return
        }
        end.tap()
        guard wait(app, for: "ended") else { return }
        needsEnd = false
    }
}
