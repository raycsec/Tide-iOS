import XCTest

// This is test-only navigation of Apple's real document browser. In the
// Beta 74 xcresult the app's *underlying* form still exposed an example
// "拾流记录.tidebackup". Only a Cell in the system File View is a document.
// Folder cell examples from that result: "Tide, Container" / "Tide, 3项".
@MainActor struct TideFilesNavigator {
    let test: XCTestCase
    let app: XCUIApplication

    private let localNames = ["On My iPhone", "On My iPad", "我的iPhone", "我的 iPhone",
                              "我的iPad", "我的 iPad", "在我的 iPhone 上", "我的 iPhone 上"]
    private var sidebar: XCUIElement { app.collectionViews["Browse View"].firstMatch }
    private var grid: XCUIElement { app.collectionViews["File View"].firstMatch }
    private var nav: XCUIElementQuery {
        // Files as a standalone app can have a different bar identifier.
        let documentBar = app.navigationBars.matching(identifier: "FullDocumentManagerViewControllerNavigationBar")
        return documentBar.count > 0 ? documentBar : app.navigationBars
    }

    // A file or folder name, followed only by the standard Files metadata
    // separator (date, size, item count, or a menu role), never a fuzzy prefix.
    private func namePredicate(_ names: [String]) -> NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: names.flatMap { name in
            [NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", name, name),
             NSPredicate(format: "label BEGINSWITH[c] %@ OR identifier BEGINSWITH[c] %@", name + ",", name + ","),
             NSPredicate(format: "label BEGINSWITH[c] %@ OR identifier BEGINSWITH[c] %@", name + "，", name + "，")]
        })
    }

    /// The first matching accessibility object is not proof of identity: a
    /// provider may retain previous or offscreen cells during transitions.
    /// Count only actionable rows within the actual system file grid.
    private func visibleRows(_ names: [String]) -> [XCUIElement] {
        grid.cells.matching(namePredicate(names)).allElementsBoundByIndex.filter {
            $0.exists && $0.isHittable
        }
    }

    private func titleMatches(_ names: [String]) -> Bool {
        nav.descendants(matching: .any).matching(namePredicate(names)).firstMatch.exists
    }

    private func wait(_ seconds: TimeInterval, for condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < end
        return false
    }

    private func evidence(_ stage: String, failure: Bool = false) {
        // Named stage and a short, scoped UI inventory. Only the clean
        // simulator's synthetic fixture names are used by this harness.
        var info = "TIDEFILES " + stage
        if failure {
            // Take a few snapshots, not remote queries for every attribute of
            // every descendant while XCTest is timing the interaction.
            // The Save picker may expose no "Browse View" at all. Include
            // only the system bar, exact current provider and its visible rows;
            // capture the screen separately so no further navigation is needed.
            info += "\nbar: " + String(nav.firstMatch.debugDescription.prefix(3200))
            let roots = app.descendants(matching: .other)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.browsingRoot Source: "))
            info += "\nprovider: " + roots.allElementsBoundByIndex.prefix(6)
                .map { $0.identifier }.joined(separator: " | ")
            for list in [sidebar, grid] where list.exists {
                info += "\n" + String(list.debugDescription.prefix(7500))
            }
        }
        print(info)
        let note = XCTAttachment(string: info)
        note.name = stage
        note.lifetime = .keepAlways
        test.add(note)
        if failure {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Failed Files state: " + stage
            shot.lifetime = .keepAlways
            test.add(shot)
            XCTFail(info)
        }
    }

    /// The folder-grant browser can omit the title completely on a compact phone.
    /// Only a system File View containing the clean test source's *container*
    /// row (not a similarly named ordinary folder or Tide's form) proves root.
    private var isLocalProviderRoot: Bool {
        for id in ["Tide Import Source, Container", "Tide, Container", "拾流, Container"] {
            let container = grid.cells.matching(identifier: id).firstMatch
            if container.exists && container.isHittable { return true }
        }
        // The Save presentation can report ordinary folder cells instead of
        // Container IDs. Require BOTH independently installed app folders at
        // the location plus the visible native title, not a lone parent label.
        guard titleMatches(localNames) else { return false }
        let receiver = grid.cells.matching(namePredicate(["Tide", "拾流"])).firstMatch
        let sender = grid.cells.matching(namePredicate(["Tide Import Source"])).firstMatch
        return receiver.exists && receiver.isHittable && sender.exists && sender.isHittable
    }

    func openLocalRoot() -> Bool {
        // Save and Open use different system navigation presentations.
        // The sixth run’s Save screenshot and AX tree showed a real
        // “BackButton / On My iPhone” inside an empty app folder. Save was
        // never tapped. Wait for actual navigation, not just an empty bar.
        func saveParent() -> XCUIElement {
            let parents = nav.buttons.matching(identifier: "BackButton")
            // On 24C64 the Save picker in the publisher's own folder labels
            // its unique native parent action simply "Back". Only allow the
            // generic label in that exact Save context; require the verified
            // local root after the single tap and before ever pressing Save.
            let fixtureTitle = nav.buttons.matching(
                NSPredicate(format: "label == %@", "Tide Import Source, Actions Menu"))
            let save = nav.buttons.matching(identifier: "DOCPicker.actionButton")
            if fixtureTitle.count == 1 && save.count == 1 &&
                save.firstMatch.label == "Save" && parents.count == 1 {
                return parents.matching(namePredicate(localNames + ["Back"])).firstMatch
            }
            return parents.matching(namePredicate(localNames)).firstMatch
        }
        for _ in 0..<5 {
            if isLocalProviderRoot { return true }
            let location = sidebar.cells.matching(namePredicate(localNames)).firstMatch
            if location.exists && location.isHittable && location.isEnabled {
                location.tap()
                // Do not back out of a successful transition just because
                // the folder picker hides the current location's heading.
                if wait(20, for: { self.isLocalProviderRoot }) { return true }
                evidence("provider-row-tapped-no-container", failure: true)
                return false
            }
            let parent = saveParent()
            if parent.exists && parent.isHittable && parent.isEnabled {
                parent.tap()
                guard wait(20, for: { self.isLocalProviderRoot }) else {
                    evidence("save-parent-no-verified-local-root", failure: true)
                    return false
                }
                return true
            }
            let back = nav.buttons.matching(identifier: "DOC.navBarButton.backInHistory").firstMatch
            let browse = NSPredicate(format: "label IN %@", ["Browse", "浏览", "瀏覽"])
            let tab = app.tabBars.buttons.matching(browse).firstMatch
            if back.exists && back.isEnabled && back.isHittable { back.tap() }
            else if tab.exists && tab.isHittable { tab.tap() }
            else {
                guard wait(8, for: { self.isLocalProviderRoot || self.sidebar.exists ||
                    saveParent().exists || back.exists || tab.exists }) else { break }
                continue
            }
            _ = wait(4, for: { self.isLocalProviderRoot || self.sidebar.exists || saveParent().exists })
        }
        evidence("missing-local-provider-root", failure: true)
        return false
    }

    /// In icon mode Files' AX cells include thumbnail, title, metadata *and*
    /// blank space. The reported 122x190 cell's centre was outside its 84x84
    /// thumbnail. Use the real visible thumbnail, located inside that exact
    /// named row, rather than an absolute screen coordinate or title tap.
    func touchPoint(in row: XCUIElement) -> XCUICoordinate {
        let centre = CGVector(dx: 0.5, dy: 0.5)
        if let icon = row.images.allElementsBoundByIndex.first(where: {
            let frame = $0.frame
            return frame.width >= 24 && frame.height >= 24 && row.frame.contains(frame)
        }) {
            return icon.coordinate(withNormalizedOffset: centre)
        }
        // List view may expose no thumbnail. Prefer its actual text instead
        // of tapping whitespace at the centre of an arbitrarily wide cell.
        let name = row.staticTexts.firstMatch
        return (name.exists && name.isHittable ? name : row).coordinate(withNormalizedOffset: centre)
    }

    /// Prove each transition by seeing the *specified next child* in Files'
    /// grid after tapping its parent. A localized/absent navigation title is
    /// not the assertion. A disabled final file is reported separately.
    func openFolder(_ path: [[String]], finalChildren: [String],
                    grantedLast: (() -> Bool)? = nil) -> Bool {
        guard !path.isEmpty && !finalChildren.isEmpty && openLocalRoot() else { return false }
        for (index, names) in path.enumerated() {
            let folder = grid.cells.matching(namePredicate(names)).firstMatch
            guard folder.waitForExistence(timeout: 12), folder.isEnabled && folder.isHittable else {
                evidence("missing-folder-" + (names.first ?? "?"), failure: true)
                return false
            }
            let next = index + 1 < path.count ? path[index + 1] : finalChildren
            let child = grid.cells.matching(namePredicate(next)).firstMatch
            let granted = { index == path.count - 1 && grantedLast?() == true }
            touchPoint(in: folder).tap()
            guard wait(20, for: {
                if granted() { return true }
                // In a folder-grant UI the child files may be hidden by the
                // .folder filter. There the real folder title also witnesses
                // entry; exact child rows are still required after the grant.
                if index == path.count - 1 && grantedLast != nil && !folder.exists {
                    let open = self.nav.buttons.matching(NSPredicate(format: "label IN %@",
                        ["Open", "打开", "開啟", "Choose", "选择", "選擇", "Done", "完成"])).firstMatch
                    if self.titleMatches(names) || (open.exists && open.isEnabled && open.isHittable) { return true }
                }
                return child.exists && !folder.exists
            }) else {
                evidence("folder-did-not-open-" + (names.first ?? "?"), failure: true)
                return false
            }
        }
        return true
    }

    /// Return this file's own enabled, hittable cell. No injected URL, app
    /// shelf or delegate call is part of this path.
    func entry(stem: String, path: [[String]]) -> XCUIElement? {
        let extensionName = stem == "TidePickerWrong" ? "txt" : "tidebackup"
        let names = [stem, stem + "." + extensionName]
        let file = grid.cells.matching(namePredicate(names)).firstMatch
        // Apple's directoryURL may open the exact local folder immediately;
        // do not deliberately navigate back out of it. A matched file alone
        // (e.g. Recents or Search) is never a folder witness. External paths
        // still have to navigate the independent ordinary provider location.
        let own = path == [["Tide", "拾流"], ["记录备份"]]
        let alreadyAtTarget = own && wait(4, for: {
            self.titleMatches(["记录备份"]) && self.grid.exists && file.exists
        })
        if own {
            // Distinguish a provider that opened the hinted/remembered folder
            // from one showing the verified local root. Don't cancel/reopen,
            // search another location or inject a URL to make a first pick pass.
            if alreadyAtTarget { evidence("local-start-verified-backup-folder") }
            else if isLocalProviderRoot { evidence("local-start-provider-root") }
            else { evidence("local-start-other-system-location") }
        }
        if !alreadyAtTarget {
            guard openFolder(path, finalChildren: names) else { return nil }
        }
        guard file.waitForExistence(timeout: 12) else {
            evidence("file-absent-in-verified-folder-" + stem, failure: true)
            return nil
        }
        guard file.isEnabled else {
            evidence("file-present-disabled-" + stem, failure: true)
            return nil
        }
        guard file.isHittable else {
            evidence("file-present-not-hittable-" + stem, failure: true)
            return nil
        }
        let live = visibleRows(names)
        guard live.count == 1, live[0].isEnabled else {
            evidence("ambiguous-file-in-verified-folder-" + stem, failure: true)
            return nil
        }
        let breadcrumb = path.compactMap { $0.first }.joined(separator: "/")
        print("TIDEFILES first-verified-row " + breadcrumb + " | " + stem)
        evidence("file-enabled-in-verified-folder " + path.compactMap { $0.first }.joined(separator: "/") + " | " + file.identifier + " | " + file.label)
        return live[0]
    }
}

final class RecordImportControls: XCTestCase {
    /// Fixture preparation only. The sender uses the genuine Save to Files UI
    /// to create an ordinary provider folder, not an app-container alias.
    /// The host audits the external destination before ANY import test starts.
    @MainActor func testPublishFixtureThroughSystemFiles() {
        continueAfterFailure = false
        let source = XCUIApplication(bundleIdentifier: "app.raysec.tide.test-import-source")
        source.launchArguments = ["-AppleLanguages", "(en)"]
        source.launch()
        let export = source.buttons["qa.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 30) && export.isHittable)
        export.tap()
        let files = TideFilesNavigator(test: self, app: source)
        let nativeBar = source.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let browser = source.collectionViews["File View"]
        let locations = source.collectionViews["Browse View"]
        let limit = Date().addingTimeInterval(50)
        while !nativeBar.exists && !browser.exists && !locations.exists && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertTrue(nativeBar.exists || browser.exists || locations.exists, source.debugDescription)
        guard files.openLocalRoot() else { return }
        // Keep the default name and do not enter either app's own container.
        let accept = source.buttons.matching(NSPredicate(format: "label IN %@",
            ["Save", "存储", "儲存", "保存"])).firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 12) && accept.isHittable && accept.isEnabled,
                      "Native export action missing at the verified local storage root: " + source.debugDescription)
        accept.tap()
        let result = source.staticTexts["qa.status"]
        let published = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Published'"), object: result)
        XCTAssertEqual(XCTWaiter.wait(for: [published], timeout: 40), .completed, source.debugDescription)
        source.terminate()
    }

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
        // Do not require a localized dismiss button for readiness. The
        // prior result's failure tree contained the system browser *and*
        // its close button after the first, slow provider launch.
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 45), "No native document browser after presentation\n" + app.debugDescription)
    }

    @MainActor private func select(_ stem: String, app: XCUIApplication,
                                   buttonID: String = "records.import",
                                   path: [[String]] = [["Tide", "拾流"], ["记录备份"]]) {
        showPicker(app, buttonID: buttonID)
        let files = TideFilesNavigator(test: self, app: app)
        guard let target = files.entry(stem: stem, path: path) else { return }
        if stem == "拾流记录" {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "ActualExportInSystemFiles"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        files.touchPoint(in: target).tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开", "開啟"])).firstMatch
        if confirm.waitForExistence(timeout: 2), confirm.isEnabled && confirm.isHittable { confirm.tap() }
        print("TIDEFILES tapped-" + stem + " via " + buttonID)
    }

    @MainActor private func requireInteractivePreview(_ app: XCUIApplication, source: String) {
        let merge = app.buttons["records.merge"]
        guard merge.waitForExistence(timeout: 20) else {
            XCTFail("File row tapped but no preview: " + source + "\n" + app.debugDescription)
            return
        }
        let cancel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].buttons
            .matching(NSPredicate(format: "label IN %@", ["Cancel", "Close", "取消", "关闭", "關閉"])).firstMatch
        let end = Date().addingTimeInterval(6)
        while Date() < end && (!merge.isHittable || (cancel.exists && cancel.isHittable)) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertFalse(cancel.exists && cancel.isHittable, "Files did not dismiss after delivery: " + source)
        XCTAssertTrue(merge.isEnabled && merge.isHittable, "Preview exists but is not interactive: " + source)
        assertHistory(2, app: app)
        print("TIDEFILES interactive-verified-preview " + source)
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

    /// Optional cross-process diagnosis on the *same* disposable device,
    /// after retaining the failed own-app picker. No fake URL or import and
    /// no qualifying original acceptance pass; only observes the real row.
    @MainActor func testStandaloneFilesSeesSameOwnedBackup() {
        continueAfterFailure = false
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.activate()
        XCTAssertTrue(files.wait(for: .runningForeground, timeout: 15))
        let navigator = TideFilesNavigator(test: self, app: files)
        guard let row = navigator.entry(stem: "TidePickerValid", path: [["Tide", "拾流"], ["记录备份"]]) else { return }
        XCTAssertTrue(row.exists && row.isHittable && row.isEnabled)
        print("TIDEFILES cross-process-only same-owned-document-visible; not-imported")
        let witness = XCTAttachment(screenshot: files.screenshot())
        witness.name = "IndependentFilesSameDeviceVisibleRow"
        witness.lifetime = .keepAlways
        add(witness)
    }

    /// Diagnostic only. A known sibling *app container* is different from
    /// the ordinary external folder that already passed the original suite.
    /// Observe its publisher-created, immutable marker. Never import or tap it.
    @MainActor func testStandaloneSiblingAppContainerMarker() {
        continueAfterFailure = false
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.activate()
        XCTAssertTrue(files.wait(for: .runningForeground, timeout: 15))
        let navigator = TideFilesNavigator(test: self, app: files)
        let markers = ["Publisher", "Publisher.txt"]
        guard navigator.openFolder([["Tide Import Source"]], finalChildren: markers) else { return }
        let cells = files.collectionViews["File View"].cells.matching(
            NSPredicate(format: "label IN %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
                        markers, "Publisher,", "Publisher.txt,", "Publisher，", "Publisher.txt，"))
        let rows = cells.allElementsBoundByIndex.filter { $0.exists && $0.isHittable && $0.isEnabled }
        XCTAssertEqual(rows.count, 1, "Expected one visible marker in the sibling app's native Files container")
        guard rows.count == 1 else { return }
        print("TIDEFILES diagnostic-only sibling-container-marker-visible; no-open-no-import")
    }

    /// Additional product route, not part of the original eight Files proofs.
    /// Uses the very same genuinely exported file without opening the OS picker.
    @MainActor private func chooseOwned(_ app: XCUIApplication, folders: [String], file: String, records: Int) {
        let local = app.buttons["records.localBrowse"]
        XCTAssertTrue(local.waitForExistence(timeout: 10))
        if !local.isHittable { app.swipeUp() }
        local.tap()
        let browse = app.buttons["records.owned.browse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 12))
        if !browse.isHittable { app.swipeUp() }
        browse.tap()
        for name in folders {
            let matches = app.buttons.matching(identifier: "records.owned.folder")
                .matching(NSPredicate(format: "label == %@", name))
            XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 12))
            XCTAssertEqual(matches.count, 1)
            XCTAssertTrue(matches.firstMatch.isHittable)
            matches.firstMatch.tap()
        }
        let rows = app.buttons.matching(identifier: "records.owned.file")
            .matching(NSPredicate(format: "label BEGINSWITH %@", file))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 12))
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows.firstMatch.isHittable)
        rows.firstMatch.tap()
        let merge = app.buttons["records.merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 15) && merge.isHittable)
        XCTAssertFalse(app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].exists)
        assertHistory(records, app: app)
    }

    /// Reuses the genuine export path plus same-named, different archives
    /// in the root and two levels below. Source bytes are checked by host.
    @MainActor func testOwnedRootBrowseGenuineExport() {
        makeGenuineExport().terminate()
        var app = openSettings()
        let file = "TideOwned.tidebackup", nested = ["QA Documents", "二级目录"]
        chooseOwned(app, folders: ["记录备份"], file: "拾流记录.tidebackup", records: 2)
        app.buttons["records.discard"].tap()
        XCTAssertFalse(app.buttons["records.merge"].exists)
        chooseOwned(app, folders: [], file: file, records: 1)
        app.buttons["records.discard"].tap()
        XCTAssertFalse(app.buttons["records.merge"].exists)
        @MainActor func mergeOwned(_ directory: [String], count: Int, added: Int) {
            chooseOwned(app, folders: directory, file: file, records: count)
            app.buttons["records.merge"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
            assertHistory(added, app: app)
        }
        // Root cancel must not have inserted its record.
        mergeOwned([], count: 1, added: 1)
        mergeOwned(nested, count: 3, added: 3)
        app.terminate()
        app = openSettings()
        mergeOwned(nested, count: 3, added: 0)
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

    // Imported files live in the local provider's ordinary, separately exported QA folder.
    // No delegate injection, delivered URL, app-local shelf or symlink.
    @MainActor func testCrossContainerCopyAndOpenInPlace() {
        let app = openSettings()
        let sourceName = "Tide QA Backups"
        for (button, stem) in [("records.import", "TideExternalCopy"),
                               ("records.importOriginal", "TideExternalOriginal")] {
            select(stem, app: app, buttonID: button, path: [[sourceName]])
            requireInteractivePreview(app, source: button + "/" + stem)
            let merge = app.buttons["records.merge"]
            if button == "records.import" {
                app.buttons["records.discard"].tap()
                XCTAssertFalse(merge.exists)
            } else {
                merge.tap()
                XCTAssertTrue(app.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 15))
                assertHistory(2, app: app)
                print("TIDEFILES confirmed-merge " + stem)
            }
        }
    }

    // Folder-grant fallback is a different native route, not an alternative
    // passing outcome for a direct file pick. No file is copied into Tide.
    @MainActor func testExternalFolderGrantListsAndReadsChild() {
        let app = openSettings()
        showPicker(app, buttonID: "records.pickFolder")
        let files = TideFilesNavigator(test: self, app: app)
        let row = app.buttons.matching(identifier: "records.local.file").matching(
            NSPredicate(format: "label CONTAINS %@", "TideExternalCopy.tidebackup")).firstMatch
        // Folder pickers can grant the selected folder immediately, or enter
        // it first and require an explicit Open. The exact external child
        // must still be listed in the resulting production shelf either way.
        guard files.openFolder([["Tide QA Backups"]], finalChildren: ["TideExternalCopy", "TideExternalCopy.tidebackup"], grantedLast: { row.exists && row.isHittable }) else { return }
        if !row.exists || !row.isHittable {
            let grant = app.buttons.matching(NSPredicate(format: "label IN %@",
                ["Open", "打开", "開啟", "Choose", "选择", "選擇", "Done", "完成"])).firstMatch
            XCTAssertTrue(grant.waitForExistence(timeout: 6) && grant.isEnabled && grant.isHittable,
                          "No enabled folder grant at the verified source: " + app.debugDescription)
            grant.tap()
        }
        // Do not mistake the document picker's file cell for Tide's own child.
        // The inline Cancel exists only after the directory grant was delivered.
        let inlineCancel = app.buttons["records.folder.cancel"]
        XCTAssertTrue(inlineCancel.waitForExistence(timeout: 20) && inlineCancel.isHittable,
                      "Grant did not enter Tide's inline folder browser: " + app.debugDescription)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "No actual external child: " + app.debugDescription)
        XCTAssertTrue(row.isEnabled && row.isHittable, row.debugDescription)
        row.tap()
        requireInteractivePreview(app, source: "external-folder/TideExternalCopy")
        app.buttons["records.discard"].tap()
        XCTAssertFalse(app.buttons["records.merge"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["records.result"].firstMatch.exists)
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

// Separate Beta 75 gate; no replacement for the original eight Files cases.
// Only the host writes the synthetic source file; all reads, previews, export,
// merges, and navigation below are via real production controls.
extension RecordImportControls {
    @MainActor func testUnifiedMixedBackupInOrdinaryDownloadsAfterRelaunch() {
        let id = "5794E465-1DC2-4E90-A602-EF75BA354F6E"
        let title = "Tide75 Synthetic Download"
        let filename = "Tide75Mixed.tidebackup"
        var app = openSettings()

        @MainActor func tally(_ key: String, _ n: Int) {
            let field = app.descendants(matching: .any)["records." + key].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 12), field.debugDescription)
            let values = [field.label, field.value as? String].compactMap { $0 }
            XCTAssertTrue(values.contains { $0.range(of: "(?:^|[^0-9])" + String(n) + "(?:$|[^0-9])",
                                                      options: .regularExpression) != nil } ||
                          field.staticTexts[String(n)].exists, field.debugDescription)
        }
        @MainActor func counts(_ added: Int) {
            for key in ["history", "favorites", "downloads"] { tally(key, added) }
            tally("cookies", 0)
        }
        @MainActor func preview(_ file: String) {
            shelfFile(file, app: app).tap()
            XCTAssertTrue(app.buttons["records.merge"].waitForExistence(timeout: 20))
            counts(1)
        }
        @MainActor func merge(added: Int) {
            let button = app.buttons["records.merge"]
            if !button.isHittable { app.swipeUp() }
            button.tap()
            XCTAssertTrue(app.descendants(matching: .any)["records.result"].firstMatch.waitForExistence(timeout: 20),
                          app.debugDescription)
            counts(added)
        }
        @MainActor func inspectOrdinaryDownloads() {
            // Leave the backup UI; it is never a substitute for QueueView.
            let back = app.navigationBars.buttons.firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 10) && back.isHittable)
            back.tap()
            let downloads = app.tabBars.buttons["下载"]
            XCTAssertTrue(downloads.waitForExistence(timeout: 12) && downloads.isHittable, app.debugDescription)
            downloads.tap()
            XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 12), app.debugDescription)
            let rows = app.staticTexts.matching(identifier: "queue.snapshot.title." + id)
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertEqual(rows.count, 1)
            XCTAssertTrue(rows.firstMatch.isHittable)
            XCTAssertEqual(rows.firstMatch.label, title)
        }

        preview(filename)
        app.buttons["records.discard"].tap()
        preview(filename)
        merge(added: 1)  // cancel didn't insert anything
        inspectOrdinaryDownloads()
        // Reopen the real backup screen from Settings now that QueueView has rendered.
        app.tabBars.buttons["设置"].tap()
        let records = app.descendants(matching: .any)["settings.records"].firstMatch
        XCTAssertTrue(records.waitForExistence(timeout: 10))
        records.tap()
        preview(filename)
        merge(added: 0)  // same-file replay
        let export = app.buttons["records.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        if !export.isHittable { app.swipeUp() }
        export.tap()
        XCTAssertTrue(app.buttons["records.exportShare"].waitForExistence(timeout: 20))
        counts(1)
        app.terminate()
        app = openSettings()
        preview("拾流记录.tidebackup")  // app's own persisted, combined export
        merge(added: 0)
        inspectOrdinaryDownloads()
    }
}
