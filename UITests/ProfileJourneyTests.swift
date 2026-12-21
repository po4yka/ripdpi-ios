import XCTest

final class ProfileJourneyTests: XCTestCase {
    @MainActor
    func testCreateRestoreAndRemoveProfile() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let name = "Local " + UUID().uuidString.prefix(7)
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.buttons["addMenu"].tap()
        app.buttons["Add profile"].firstMatch.tap()
        let field = app.textFields["profileName"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(String(name))
        app.textFields["server"].tap()
        app.textFields["server"].typeText("127.0.0.1")
        app.buttons["saveProfile"].tap()
        XCTAssertTrue(app.staticTexts["editorError"].waitForExistence(timeout: 5))
        app.textFields["dns"].tap()
        app.textFields["dns"].typeText("192.0.2.53")
        app.buttons["saveProfile"].tap()
        let row = app.buttons.containing(.staticText, identifier: String(name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        row.tap()
        app.terminate()
        app.launch()
        let selected = app.buttons["currentProfile"]
        XCTAssertTrue(selected.waitForExistence(timeout: 10))
        XCTAssertTrue(selected.label.contains(String(name)))
        app.tabBars.buttons["Diagnostics"].tap()
        let diagnostic = app.descendants(matching: .any)["diagnosticProfile"]
        XCTAssertTrue(diagnostic.waitForExistence(timeout: 5))
        XCTAssertEqual(diagnostic.value as? String, String(name))
        profiles.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        let deletes = app.buttons.matching(identifier: "Delete")
        deletes.element(boundBy: max(0, deletes.count - 1)).tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
    }
}
