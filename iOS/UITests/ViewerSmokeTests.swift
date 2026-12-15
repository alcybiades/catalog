import XCTest

/// Opens one generated fixture of each kind (`Samples/`, written by
/// `ViewerFixtures`) in its native viewer, in the simulator.
final class ViewerSmokeTests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-test-mode", "-fixtures", "-theme", "paper", "-section", "files", "-open", "Samples"]
        app.launch()
    }

    private func element(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier] }

    private func open(_ name: String, expecting identifier: String, timeout: TimeInterval = 10) {
        let row = app.buttons["file.\(name)"]
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "\(name) is listed")
        row.tap()
        XCTAssertTrue(element(identifier).waitForExistence(timeout: timeout), "\(name) opens in \(identifier)")
        XCTAssertTrue(element("viewer.share").exists, "\(name) has the share menu")
        current = name
    }

    private var current = ""

    /// Back through the viewer's own bar (an embedded Quick Look preview
    /// has a hidden navigation bar of its own).
    private func back(file: StaticString = #filePath, line: UInt = #line) {
        let bars = app.navigationBars.matching(identifier: current).allElementsBoundByIndex
        let back = bars.map { $0.buttons.element(boundBy: 0) }.first { $0.exists && $0.isHittable }
        XCTAssertNotNil(back, "a back button for \(current)", file: file, line: line)
        back?.tap()
        XCTAssertTrue(app.navigationBars["Samples"].waitForExistence(timeout: 5), "back from \(current)", file: file, line: line)
    }

    func testEachViewerOpens() {
        XCTAssertTrue(app.navigationBars["Samples"].waitForExistence(timeout: 10))
        // Thumbnails show in the list for a PDF and a model.
        XCTAssertTrue(element("thumbnail.Field Guide.pdf").waitForExistence(timeout: 10))

        // PDF: page indicator, contents sheet, search.
        open("Field Guide.pdf", expecting: "pdf.viewer")
        XCTAssertTrue(element("pdf.page").waitForExistence(timeout: 5))
        app.buttons["pdf.contents"].tap()
        XCTAssertTrue(app.navigationBars["Pages"].waitForExistence(timeout: 5))
        app.buttons["Contents"].tap()
        let chapter = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Chapter 3: Lighthouses'")).firstMatch
        XCTAssertTrue(chapter.waitForExistence(timeout: 5))
        chapter.tap()
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Page 4 of 12'"), evaluatedWith: element("pdf.page"))
        waitForExpectations(timeout: 5)
        app.buttons["pdf.search"].tap()
        let field = app.textFields["pdf.searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText("Seals")
        expectation(for: NSPredicate(format: "label CONTAINS '/'"), evaluatedWith: element("pdf.matchCount"))
        waitForExpectations(timeout: 10)
        back()

        // Spreadsheet: a sideways swipe scrolls the grid, it doesn't go back;
        // a tapped cell shows its value.
        open("Inventory.csv", expecting: "spreadsheet.grid")
        let grid = element("spreadsheet.grid")
        grid.swipeLeft()
        XCTAssertTrue(app.navigationBars["Inventory.csv"].exists, "the swipe stayed in the grid")
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(element("spreadsheet.cellValue").waitForExistence(timeout: 3))
        back()

        open("Budget 2026.xlsx", expecting: "spreadsheet.grid")
        let sheets = element("spreadsheet.sheets")
        XCTAssertTrue(sheets.waitForExistence(timeout: 5))
        sheets.tap()
        app.buttons["Summary"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS '6 rows'"), evaluatedWith: element("viewer.metadata"))
        waitForExpectations(timeout: 5)
        back()

        open("Torus.obj", expecting: "model.viewer")
        XCTAssertTrue(element("model.reset").waitForExistence(timeout: 10))
        element("model.viewer").swipeLeft()
        XCTAssertTrue(app.navigationBars["Torus.obj"].exists, "dragging orbits rather than going back")
        back()

        open("Letter.docx", expecting: "document.viewer")
        XCTAssertTrue(element("document.openIn").exists)
        back()

        open("Chime.m4a", expecting: "audio.viewer", timeout: 20)
        let play = app.buttons["audio.play"]
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        play.tap()
        expectation(for: NSPredicate(format: "label == 'Pause'"), evaluatedWith: play)
        waitForExpectations(timeout: 5)
        back()

        open("Harbor Clip.mov", expecting: "video.viewer", timeout: 20)
        expectation(for: NSPredicate(format: "label CONTAINS '320 × 180'"), evaluatedWith: element("viewer.metadata"))
        waitForExpectations(timeout: 10)
        back()
    }
}
