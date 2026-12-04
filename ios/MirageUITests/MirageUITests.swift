import XCTest

final class MirageUITests: XCTestCase {
    func testPreviewRequiresConnectAndNeverClaimsDeviceOutput() {
        let app = XCUIApplication()
        app.launch()
        openDiagnostics(app)
        XCTAssertTrue(app.staticTexts["Location output"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["set-test-point"].isEnabled)
        app.segmentedControls.buttons["Preview only"].tap()
        app.buttons["connect-output"].tap()
        XCTAssertTrue(app.buttons["Connected"].waitForExistence(timeout: 5))
        app.buttons["set-test-point"].tap()
        XCTAssertTrue(app.staticTexts["Preview only. No device output."].waitForExistence(timeout: 5))
        capture(app, name: "Explicit preview output")
        app.buttons["stop-output"].tap()
        XCTAssertTrue(app.staticTexts["Preview stopped. No device output was changed."].waitForExistence(timeout: 5))
        app.segmentedControls.buttons["iPhone output"].tap()
        app.buttons["connect-output"].tap()
        XCTAssertTrue(app.staticTexts["This build supports preview only. Use a device-enabled build for iPhone output."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["set-test-point"].isEnabled)
        XCTAssertEqual(app.staticTexts["test-point-next-step"].label,
                       "Select Preview only and tap Connect to test the map in this build.")
        app.tabBars.buttons["Saved"].tap()
        XCTAssertTrue(app.buttons["Import backup…"].waitForExistence(timeout: 5))
        capture(app, name: "Saved library and backup controls")
        app.tabBars.buttons["Setup"].tap()
        if app.navigationBars["Output diagnostics"].exists { app.navigationBars.buttons.element(boundBy: 0).tap() }
        XCTAssertTrue(app.buttons["Import Remote Pairing file…"].waitForExistence(timeout: 5))
        capture(app, name: "Remote Pairing setup")
    }

    func testInvalidCoordinatesBlockOutput() {
        let app = XCUIApplication()
        app.launch()
        openDiagnostics(app)
        app.segmentedControls.buttons["Preview only"].tap()
        app.buttons["connect-output"].tap()
        let latitude = app.textFields["latitude"]
        app.buttons["Clear latitude"].tap()
        latitude.tap()
        latitude.typeText("999")
        capture(app, name: "Coordinate entry with keyboard")
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["set-test-point"].isEnabled)
        XCTAssertFalse(app.buttons["play-synthetic-route"].isEnabled)
    }

    func testMapPlannerSavesAndReopensPlaceWithoutStartingPlayback() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.segmentedControls["plan-kind"].waitForExistence(timeout: 5))
        if app.buttons["Start new"].exists {
            show(app.buttons["Start new"], in: app)
            app.buttons["Start new"].tap()
            app.buttons["Clear this draft"].tap()
        }
        app.segmentedControls.buttons["Place"].tap()
        app.buttons["choose-start"].tap()
        let field = app.textFields["stop-address"]
        field.tap()
        field.typeText("33.5,-112")
        let use = app.buttons["use-entered-coordinate"]
        XCTAssertTrue(use.waitForExistence(timeout: 5))
        use.tap()
        let save = app.buttons["save-plan"]
        show(save, in: app); save.tap()
        let name = "Test point " + String(UUID().uuidString.prefix(6))
        let input = app.textFields["plan-name"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText(name)
        app.navigationBars["Save to library"].buttons["Save"].tap()
        app.tabBars.buttons["Saved"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-item-' AND identifier CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.segmentedControls.buttons["Place"].isSelected)
        XCTAssertTrue(app.buttons["start-plan"].exists)
        XCTAssertFalse(app.buttons["Pause"].exists)
        capture(app, name: "Saved place reopened on map before playback")
    }

    func testPlaceMapTapSetsTheDraftAndConfirmsMovesWithoutStartingPlayback() {
        let app = openEmptyPlan("Place")
        let map = app.maps.firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.52)).tap()

        XCTAssertTrue(app.buttons["Start new"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["choose-start"].exists)
        XCTAssertTrue(app.buttons["move-place-pin"].exists)
        XCTAssertTrue(app.buttons["start-plan"].isEnabled)
        let coordinates = app.staticTexts.matching(NSPredicate(
            format: "label MATCHES %@", "-?[0-9]+[.,][0-9]{5}, -?[0-9]+[.,][0-9]{5}"
        )).firstMatch
        XCTAssertTrue(coordinates.waitForExistence(timeout: 5))
        let original = coordinates.label

        let newSpot = map.coordinate(withNormalizedOffset: CGVector(dx: 0.73, dy: 0.34))
        let confirm = app.buttons["Move pin here"]
        newSpot.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertEqual(coordinates.label, original)

        newSpot.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", original),
                                              object: coordinates)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        XCTAssertTrue(coordinates.exists)
        XCTAssertTrue(app.buttons["start-plan"].isEnabled)
        XCTAssertFalse(app.buttons["Stop"].exists)
    }

    func testRoutePinsSupportMapTapCancelAndMapCenter() {
        let app = openEmptyPlan("Route")
        let map = app.maps.firstMatch
        app.buttons["pin-start"].tap()
        XCTAssertTrue(app.buttons["cancel-map-pin"].waitForExistence(timeout: 5))
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.34, dy: 0.46)).tap()

        let destinationPin = app.buttons["pin-next"]
        XCTAssertTrue(destinationPin.waitForExistence(timeout: 5))
        show(destinationPin, in: app)
        destinationPin.tap()
        app.buttons["cancel-map-pin"].tap()
        XCTAssertTrue(destinationPin.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["choose-start"].exists)
        XCTAssertFalse(app.buttons["start-plan"].isEnabled)

        show(destinationPin, in: app)
        destinationPin.tap()
        let useCenter = app.buttons["use-map-center"]
        XCTAssertTrue(useCenter.waitForExistence(timeout: 5))
        map.swipeLeft()
        useCenter.tap()
        XCTAssertTrue(app.buttons["show-trip-schedule"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["start-plan"].isEnabled)
        XCTAssertFalse(app.buttons["Stop"].exists)
    }

    func testPortraitLiveMapHas75PercentClearHeightAndPersistentControlsDuringOfflineFlight() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        openDiagnostics(app)
        app.segmentedControls.buttons["Preview only"].tap()
        app.tabBars.buttons["Map"].tap()
        if app.buttons["Start new"].exists {
            show(app.buttons["Start new"], in: app); app.buttons["Start new"].tap()
            app.buttons["Clear this draft"].tap()
        }
        app.segmentedControls.buttons["Route"].tap()
        app.buttons["planner-travel-mode"].tap()
        app.buttons["Fly"].tap()
        for (field, point) in [("choose-start", "33.9425,-118.4081"), ("choose-next", "37.6213,-122.3790")] {
            show(app.buttons[field], in: app); app.buttons[field].tap()
            let text = app.textFields["stop-address"]
            text.tap(); text.typeText(point)
            app.buttons["use-entered-coordinate"].tap()
        }
        let start = app.buttons["start-plan"]
        show(start, in: app); XCTAssertEqual(start.label, "Start preview"); start.tap()
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        XCTAssertTrue(pause.isHittable)
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.isHittable)
        let nav = app.navigationBars["Mirage"], tabs = app.tabBars.firstMatch, map = app.maps.firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        let height = tabs.frame.minY - nav.frame.maxY
        XCTAssertGreaterThan(height, 0)
        guard height > 0 else { return }
        let viewport = CGRect(x: app.frame.minX, y: nav.frame.maxY, width: app.frame.width, height: height)
        let visibleMap = map.frame.intersection(viewport)
        XCTAssertFalse(visibleMap.isNull)
        XCTAssertGreaterThanOrEqual(visibleMap.width / viewport.width, 0.98)
        let fraction = visibleMap.height / viewport.height
        let measured = String(format: "Visible map %.1f pt / content %.1f pt = %.4f", visibleMap.height, height, fraction)
        let measurement = XCTAttachment(string: measured)
        measurement.name = "Collapsed portrait live map measurement"
        measurement.lifetime = .keepAlways
        add(measurement)
        capture(app, name: "Portrait live map, collapsed controls")
        XCTAssertGreaterThanOrEqual(fraction, 0.75, measured)
        XCTAssertGreaterThanOrEqual(min(pause.frame.minY, stop.frame.minY), visibleMap.maxY - 1)
        let more = app.buttons["toggle-live-controls"]
        XCTAssertTrue(more.isHittable)
        XCTAssertFalse(app.buttons["Hold here"].exists)
        more.tap()
        XCTAssertTrue(app.buttons["Hold here"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "Pause").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "Stop").count, 1)
        XCTAssertTrue(pause.isHittable)
        XCTAssertTrue(stop.isHittable)
        pause.tap()
        XCTAssertTrue(app.buttons["Resume"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["sequence-playback-status"].label, "Paused")
        more.tap()
        XCTAssertFalse(app.buttons["Hold here"].exists)
        XCTAssertTrue(app.buttons["Resume"].isHittable)
        capture(app, name: "Native planner pauses a flight preview")
        stop.tap()
        XCTAssertTrue(app.buttons["start-plan"].waitForExistence(timeout: 5))
    }

    func testPreviewZoomUsesSeparateWordingAndStopsWithPlayback() {
        let app = XCUIApplication()
        app.launch()
        openDiagnostics(app)
        app.segmentedControls.buttons["Preview only"].tap()
        app.buttons["connect-output"].tap()
        XCTAssertTrue(app.buttons["Connected"].waitForExistence(timeout: 5))
        app.buttons["set-test-point"].tap()
        XCTAssertTrue(app.staticTexts["Preview only. No device output."].waitForExistence(timeout: 5))
        let zoom = app.buttons["zoom-emulated-location"]
        for _ in 0..<8 where !zoom.isHittable { app.swipeUp() }
        XCTAssertTrue(zoom.isHittable)
        XCTAssertEqual(zoom.label, "Zoom to preview position")
        XCTAssertTrue(zoom.isEnabled)
        zoom.tap()
        capture(app, name: "Zoom centered on separate preview position")
        let stop = app.buttons["stop-output"]
        for _ in 0..<8 where !stop.isHittable { app.swipeDown() }
        stop.tap()
        XCTAssertTrue(app.staticTexts["Preview stopped. No device output was changed."].waitForExistence(timeout: 5))
        for _ in 0..<8 where !zoom.isHittable { app.swipeUp() }
        XCTAssertFalse(zoom.isEnabled)
    }

    private func openEmptyPlan(_ kind: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        let picker = app.segmentedControls["plan-kind"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let reset = app.buttons["Start new"]
        if reset.exists {
            show(reset, in: app)
            reset.tap()
            app.buttons["Clear this draft"].tap()
        }
        for _ in 0..<4 where !picker.isHittable { app.swipeDown() }
        picker.buttons[kind].tap()
        XCTAssertTrue(app.buttons["choose-start"].waitForExistence(timeout: 5))
        return app
    }

    private func openDiagnostics(_ app: XCUIApplication) {
        app.tabBars.buttons["Setup"].tap()
        app.buttons["Output diagnostics"].tap()
    }

    private func show(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<7 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable)
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
