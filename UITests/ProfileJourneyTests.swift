import XCTest

final class ProfileJourneyTests: XCTestCase {
    @MainActor
    func testManualAddressCheckWithoutVPNOrSavedProfile() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let tab = app.tabBars.buttons["Diagnostics"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        app.buttons["Resolve server address"].firstMatch.tap()
        let field = app.textFields["lookupServer"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("2001:db8::12")
        app.buttons["resolveServer"].tap()
        let result = app.descendants(matching: .any)["resolvedServer"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertEqual(result.value as? String, "2001:db8::12")
        app.swipeUp()
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
        app.tabBars.buttons["Settings"].tap()
        tab.tap()
        XCTAssertTrue(result.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testHTTPSCheckRequiresConfirmationAndKeepsExpectedTextLocal() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let tab = app.tabBars.buttons["Diagnostics"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        app.buttons["Check HTTPS response"].firstMatch.tap()
        let address = app.textFields["checkURL"]
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.tap()
        address.typeText("https://example.invalid/test")
        let expected = app.descendants(matching: .any)["expectedBody"]
        expected.tap()
        expected.typeText("local comparison")
        app.swipeUp()
        app.buttons["checkDownload"].tap()
        let alert = app.alerts.firstMatch
        let confirm = alert.buttons["Download"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        let notice = alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "example.invalid")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertFalse(notice.label.contains("local comparison"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["checkDownload"].isEnabled)
    }

    @MainActor
    func testRussianPrivacyAndLicenseScreens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()
        let settings = app.tabBars.buttons["Настройки"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let privacy = app.buttons["privacyLink"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 5))
        if !privacy.isHittable { app.swipeUp() }
        privacy.tap()
        XCTAssertTrue(app.navigationBars["Политика конфиденциальности"].waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
        app.navigationBars.buttons.firstMatch.tap()
        let license = app.buttons["licenseLink"]
        XCTAssertTrue(license.waitForExistence(timeout: 5))
        if !license.isHittable { app.swipeUp() }
        license.tap()
        XCTAssertTrue(app.navigationBars["Лицензии"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "GNU AFFERO")).firstMatch
            .waitForExistence(timeout: 5))
    }

    @MainActor
    func testSubscriptionReviewHidesTokenAndCancelDoesNotImport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.buttons["addMenu"].tap()
        app.buttons["Import profiles"].firstMatch.tap()
        let link = app.secureTextFields["importLink"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        let intake = XCTAttachment(screenshot: app.screenshot())
        intake.lifetime = .keepAlways
        add(intake)
        link.tap()
        link.typeText("https://example.invalid/list?token=not-for-display")
        app.buttons["useLink"].tap()
        let dns = app.textFields["dns"]
        XCTAssertTrue(dns.waitForExistence(timeout: 5))
        dns.tap()
        dns.typeText("192.0.2.53")
        app.buttons["saveProfile"].tap()
        XCTAssertTrue(app.buttons["Download"].waitForExistence(timeout: 5))
        let source = app.descendants(matching: .any)["subscriptionHost"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.value as? String, "example.invalid")
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        XCTAssertFalse(app.debugDescription.contains("not-for-display"))
        XCTAssertFalse(app.buttons["confirmProfile"].exists)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(profiles.waitForExistence(timeout: 5))
        XCTAssertTrue(source.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No profiles"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testTrojanLinkPreviewHidesCredentialsAndCancelsWithoutSaving() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.buttons["addMenu"].tap()
        app.buttons["Import profiles"].firstMatch.tap()
        let link = app.secureTextFields["importLink"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        link.typeText("trojan://Private42@relay.example:443?sni=edge.example#Lab")
        app.buttons["useLink"].tap()
        let dns = app.textFields["dns"]
        XCTAssertTrue(dns.waitForExistence(timeout: 5))
        dns.tap()
        dns.typeText("192.0.2.53")
        app.buttons["saveProfile"].tap()
        let confirm = app.buttons["confirmProfile"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        XCTAssertTrue(confirm.isEnabled)
        XCTAssertFalse(app.buttons["Download"].exists)
        let transport = app.descendants(matching: .any)["reviewTransport"]
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        XCTAssertEqual(transport.value as? String, "Trojan")
        XCTAssertTrue(app.staticTexts["Lab"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Trojan VPN has not been verified on an iPhone. Use it only for testing."].exists)
        let hierarchy = app.debugDescription
        XCTAssertTrue(hierarchy.contains("relay.example:443"))
        for text in ["Private42", "edge.example", "trojan://"] {
            XCTAssertFalse(hierarchy.contains(text))
        }
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No profiles"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testTrojanPreviewHidesPasswordAndDoesNotSaveOnCancel() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.buttons["addMenu"].tap()
        app.buttons["Add profile"].firstMatch.tap()
        let transport = app.segmentedControls.buttons["Trojan"]
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        transport.tap()
        let save = app.buttons["saveProfile"]
        XCTAssertFalse(save.isEnabled)
        for (id, value) in [("profileName", "Lab session"), ("server", "2001:db8::8"),
                            ("trojanServerName", "edge.example"), ("dns", "192.0.2.53")] {
            let field = app.textFields[id]
            field.tap()
            field.typeText(value)
        }
        XCTAssertFalse(save.isEnabled)
        let password = app.secureTextFields["trojanPassword"]
        password.tap()
        password.typeText("private-test-value")
        save.tap()
        XCTAssertTrue(app.buttons["confirmProfile"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.debugDescription.contains("[2001:db8::8]:443"))
        XCTAssertFalse(app.debugDescription.contains("private-test-value"))
        let selected = app.descendants(matching: .any)["reviewTransport"]
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        XCTAssertEqual(selected.value as? String, "Trojan")
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(profiles.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No profiles"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testDirectDNSRequiresConsentAfterEachReview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.buttons["addMenu"].tap()
        app.buttons["Add profile"].firstMatch.tap()
        let transport = app.descendants(matching: .any)["dnsTransport"].firstMatch
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        transport.tap()
        app.buttons["DoQ"].firstMatch.tap()
        for (id, value) in [("profileName", "Lab"), ("server", "proxy.example"),
                            ("dnsHost", "dns.example"), ("dns", "192.0.2.53")] {
            let field = app.textFields[id]
            field.tap()
            field.typeText(value)
        }
        app.buttons["saveProfile"].tap()
        let confirm = app.buttons["confirmProfile"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertTrue(app.debugDescription.contains("DoQ · Direct · dns.example"))
        let consent = app.switches["allowDirectDNS"].firstMatch
        XCTAssertTrue(consent.waitForExistence(timeout: 5))
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(confirm.isEnabled)
        app.buttons["Edit input"].firstMatch.tap()
        app.buttons["saveProfile"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["No profiles"].waitForExistence(timeout: 5))
    }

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
        app.textFields["server"].typeText("proxy.example")
        app.buttons["saveProfile"].tap()
        XCTAssertTrue(app.staticTexts["editorError"].waitForExistence(timeout: 5))
        app.textFields["dns"].tap()
        app.textFields["dns"].typeText("2001:db8::53,192.0.2.53")
        app.buttons["saveProfile"].tap()
        let confirm = app.buttons["confirmProfile"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        XCTAssertTrue(app.navigationBars["Review changes"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "2001:db8::53, 192.0.2.53")).firstMatch.exists)
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        add(preview)
        confirm.tap()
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
