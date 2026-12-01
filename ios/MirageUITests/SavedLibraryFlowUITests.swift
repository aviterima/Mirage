import XCTest

final class SavedLibraryFlowUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launchIsolated() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["MIRAGE_TEST_WORKSPACE"] = UUID().uuidString
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<6 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, "Expected a visible control: \(element)", file: file, line: line)
    }

    private func type(_ text: String, in field: XCUIElement, app: XCUIApplication) {
        reveal(field, in: app)
        field.tap()
        field.typeText(text)
    }

    private func createPlace(_ name: String, longitude: String = "-112", in app: XCUIApplication) {
        app.tabBars.buttons["Saved"].tap()
        app.buttons["Add place"].tap()
        type(name, in: app.textFields["saved-place-name"], app: app)
        type("33.5", in: app.textFields["Latitude"], app: app)
        type(longitude, in: app.textFields["Longitude"], app: app)
        let save = app.navigationBars.buttons["Save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.buttons["library-item-" + name].waitForExistence(timeout: 5))
    }

    private func openOptions(for name: String, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) {
        let options = app.buttons["library-options-" + name].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5), file: file, line: line)
        // A SwiftUI menu can expose a wrapper and a nested native button to XCTest.
        // Use the center of the visible label, as a person would.
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Edit details"].waitForExistence(timeout: 5), file: file, line: line)
    }

    func testSavedEndpointActionsAndDisconnectedRouteRequireExplicitChoice() {
        let app = launchIsolated()
        createPlace("Depot", in: app)
        createPlace("Museum", longitude: "-113", in: app)
        openOptions(for: "Depot", in: app)
        app.buttons["Use as start"].tap()
        XCTAssertTrue(app.buttons["Depot"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Saved"].tap()
        openOptions(for: "Museum", in: app)
        app.buttons["Use as destination"].tap()
        XCTAssertTrue(app.buttons["Museum"].waitForExistence(timeout: 5))
        let save = app.buttons["save-plan"]
        reveal(save, in: app); save.tap()
        let field = app.textFields["plan-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // The planner can prefill its sequence name. Use a suffix to identify this test's route.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap(); field.typeText(" circuit")
        app.navigationBars["Save to library"].buttons["Save"].tap()
        app.tabBars.buttons["Saved"].tap()
        let options = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-options-' AND identifier ENDSWITH 'circuit'")).firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["Add to itinerary"].tap()
        let connect = app.buttons["Connect to Depot"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["Route"].isSelected)
        app.tabBars.buttons["Saved"].tap()
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["Add to itinerary"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5)); connect.tap()
        XCTAssertTrue(app.segmentedControls.buttons["Itinerary"].isSelected)
        XCTAssertEqual(app.buttons.matching(identifier: "Depot").count, 2)
        XCTAssertEqual(app.buttons.matching(identifier: "Museum").count, 2)
        XCTAssertFalse(app.buttons["Pause"].exists)
    }

    func testEditFavoriteAndAliasOpenInPlannerAndDeleteAfterRelaunch() {
        let app = launchIsolated()
        createPlace("Garden", in: app)
        openOptions(for: "Garden", in: app)
        app.buttons["Add to favorites"].tap()
        openOptions(for: "Garden", in: app)
        XCTAssertTrue(app.buttons["Remove from favorites"].waitForExistence(timeout: 5))
        app.buttons["Edit details"].tap()

        let name = app.textFields["saved-place-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        // Tap past this short name to append without relying on the system edit menu.
        name.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        name.typeText(" Gate")
        let alias = app.descendants(matching: .any).matching(identifier: "saved-place-aliases").firstMatch
        type("Northgate", in: alias, app: app)
        app.navigationBars.buttons["Save"].tap()
        let item = app.buttons["library-item-Garden Gate"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.tabBars.buttons["Saved"].tap()
        app.segmentedControls.buttons["Routes"].tap()
        XCTAssertTrue(app.staticTexts["No matches"].waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Places"].tap()
        type("Northgate\n", in: app.textFields["library-search"], app: app)
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        openOptions(for: "Garden Gate", in: app)
        XCTAssertTrue(app.buttons["Remove from favorites"].waitForExistence(timeout: 5))
        app.buttons["Remove from favorites"].tap()
        item.tap()
        XCTAssertTrue(app.tabBars.buttons["Map"].isSelected)
        XCTAssertTrue(app.segmentedControls.buttons["Place"].isSelected)
        XCTAssertTrue(app.buttons["Garden Gate"].waitForExistence(timeout: 5))
        reveal(app.buttons["start-plan"], in: app)
        XCTAssertTrue(app.buttons["start-plan"].isEnabled)
        XCTAssertFalse(app.buttons["Pause"].exists)

        app.tabBars.buttons["Saved"].tap()
        openOptions(for: "Garden Gate", in: app)
        app.buttons["Delete"].tap()
        app.buttons["Delete Garden Gate"].tap()
        XCTAssertTrue(app.staticTexts["No saved places or plans"].waitForExistence(timeout: 5))
        XCTAssertFalse(item.exists)
        app.terminate(); app.launch()
        app.tabBars.buttons["Saved"].tap()
        let restore = app.buttons["Undo library change"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5)); restore.tap()
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        app.switches["Favorites only"].tap()
        XCTAssertFalse(item.exists)
        app.switches["Favorites only"].tap()
        XCTAssertTrue(item.waitForExistence(timeout: 5))
    }

    func testInterruptedDestinationSearchRestoresDraftWithoutStarting() {
        let app = launchIsolated()
        app.segmentedControls.buttons["Itinerary"].tap()
        let start = app.buttons["choose-start"]
        reveal(start, in: app)
        start.tap()
        type("33.51,-112.11", in: app.textFields["stop-address"], app: app)
        app.buttons["use-entered-coordinate"].tap()
        let next = app.buttons["choose-next"]
        reveal(next, in: app)
        next.tap()
        type("33.62,-112.42", in: app.textFields["stop-address"], app: app)
        XCTAssertTrue(app.buttons["use-entered-coordinate"].waitForExistence(timeout: 5))

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        let resumed = app.textFields["stop-address"]
        XCTAssertTrue(resumed.waitForExistence(timeout: 10))
        XCTAssertEqual(resumed.value as? String, "33.62,-112.42")
        app.buttons["use-entered-coordinate"].tap()
        XCTAssertTrue(app.segmentedControls.buttons["Itinerary"].isSelected)
        let destination = app.staticTexts["33.62,-112.42"]
        reveal(destination, in: app)
        XCTAssertTrue(app.staticTexts["33.51,-112.11"].exists)
        reveal(app.buttons["save-plan"], in: app)
        XCTAssertTrue(app.buttons["save-plan"].isEnabled)
        XCTAssertFalse(app.buttons["Pause"].exists)
        app.tabBars.buttons["Saved"].tap()
        XCTAssertTrue(app.staticTexts["No saved places or plans"].waitForExistence(timeout: 5))
    }

    @discardableResult
    private func exportBackup(in app: XCUIApplication) -> String {
        let export = app.buttons["Export backup…"]
        reveal(export, in: app)
        export.tap()
        // The filename control and Save coexist once Files has opened the destination.
        // Enter a unique suffix so repeat runs can never replace a previous backup.
        let filename = app.textFields["DOCPicker.filenameTextField"]
        XCTAssertTrue(filename.waitForExistence(timeout: 20))
        filename.tap()
        let suffix = "UITest-" + UUID().uuidString.prefix(8)
        filename.typeText(suffix)
        let savedName = filename.value as? String ?? suffix
        XCTAssertTrue(savedName.contains(suffix))
        let save = app.navigationBars.buttons["Save"]
        XCTAssertTrue(save.isHittable)
        save.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: filename)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 15), .completed, "Files did not finish the export")
        return savedName
    }

    func testExportAndInterruptedImportPreserveTheSavedLibrary() {
        let app = launchIsolated()
        createPlace("Canyon", in: app)
        exportBackup(in: app)
        XCTAssertTrue(app.buttons["library-item-Canyon"].isHittable)

        let importBackup = app.buttons["Import backup…"]
        reveal(importBackup, in: app)
        importBackup.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 20), "Files did not open to choose a backup")
        // Leave the import while Files is open, before selecting a replacement.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.terminate()
        app.launch()
        app.tabBars.buttons["Saved"].tap()
        XCTAssertTrue(app.buttons["library-item-Canyon"].waitForExistence(timeout: 5))
    }

    func testCancelReplacingLibraryAfterSelectingExportedBackupKeepsNewerPlace() {
        let app = launchIsolated()
        createPlace("Canyon", in: app)
        let backupName = exportBackup(in: app)
        createPlace("Harbor", in: app)
        app.buttons["Import backup…"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        let filename = NSPredicate(format: "label BEGINSWITH[c] %@", backupName)
        let file = app.descendants(matching: .any).matching(filename).firstMatch
        if !file.waitForExistence(timeout: 4) {
            search.tap()
            search.typeText(backupName + "\n")
        }
        XCTAssertTrue(file.waitForExistence(timeout: 20), "Files did not find the exported backup named \(backupName)")
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let replace = app.buttons["Replace saved library"]
        if !replace.waitForExistence(timeout: 4) {
            let open = app.navigationBars.buttons["Open"]
            XCTAssertTrue(open.waitForExistence(timeout: 5), "Files did not offer to open the selected backup")
            open.tap()
        }
        XCTAssertTrue(replace.waitForExistence(timeout: 8))
        // This Cancel belongs to Mirage's confirmation after selecting the backup.
        app.buttons["Cancel"].tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: replace)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        app.terminate()
        app.launch()
        app.tabBars.buttons["Saved"].tap()
        XCTAssertTrue(app.buttons["library-item-Harbor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["library-item-Canyon"].exists)
    }
}
