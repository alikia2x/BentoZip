import XCTest

final class BentoZipUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testWelcomeScreenDisplaysMainWindowAndControls() throws {
        let app = XCUIApplication()
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 5))

        XCTAssertTrue(app.staticTexts["BentoZip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Drop files or archives anywhere to start"].exists)
        XCTAssertTrue(app.staticTexts["Recents"].exists)

        let newArchiveButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "New Archive")
        ).firstMatch
        XCTAssertTrue(newArchiveButton.waitForExistence(timeout: 5))
        XCTAssertTrue(newArchiveButton.isEnabled)

        let openArchiveButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Open Archive")
        ).firstMatch
        XCTAssertTrue(openArchiveButton.exists)
        XCTAssertTrue(openArchiveButton.isEnabled)

        let setupButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Setup")
        ).firstMatch
        XCTAssertTrue(setupButton.exists)
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
