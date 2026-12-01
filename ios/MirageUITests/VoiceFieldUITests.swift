import XCTest

final class VoiceFieldUITests: XCTestCase {
    func testLibraryKeepsTypedInputAvailableAlongsideOfflineDictation() {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Saved"].tap()
        let search = app.textFields["library-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Dictate library search"].exists)
        search.tap()
        search.typeText("Field test")
        XCTAssertEqual(search.value as? String, "Field test")
        app.buttons["Clear library search"].tap()
        app.buttons["Add place"].tap()
        XCTAssertTrue(app.textFields["saved-place-name"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Dictate place name"].exists)
        XCTAssertTrue(app.buttons["Dictate new alias"].exists)
        XCTAssertFalse(app.buttons["Save"].isEnabled)
    }
}
