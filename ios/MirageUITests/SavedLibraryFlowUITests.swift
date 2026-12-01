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

    private func createPlace(_ name: String, in app: XCUIApplication) {
        app.tabBars.buttons["Saved"].tap()
        app.buttons["Add place"].tap()
        type(name, in: app.textFields["saved-place-name"], app: app)
        type("33.5", in: app.textFields["Latitude"], app: app)
        type("-112", in: app.textFields["Longitude"], app: app)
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

    func testCancelingBackupPickersPreservesTheSavedLibrary() {
        let app = launchIsolated()
        createPlace("Canyon", in: app)
        for action in ["Export backup…", "Import backup…"] {
            let button = app.buttons[action]
            reveal(button, in: app)
            button.tap()
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 12), "Files did not open for \(action)")
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.isHittable {
                cancel.tap()
            } else {
                // Files on iOS 26 can omit a Cancel button inside a folder.
                // The native document sheet can still be dismissed by its top edge.
                let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.085))
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                top.press(forDuration: 0.2, thenDragTo: bottom)
            }
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: search)
            XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 8), .completed, "Files stayed open for \(action)")
            XCTAssertTrue(app.buttons["library-item-Canyon"].isHittable)
        }
        app.terminate()
        app.launch()
        app.tabBars.buttons["Saved"].tap()
        XCTAssertTrue(app.buttons["library-item-Canyon"].waitForExistence(timeout: 5))
    }
}
