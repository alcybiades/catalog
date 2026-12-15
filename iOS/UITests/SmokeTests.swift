import XCTest

/// End to end in the simulator, on generated fixtures with the scripted
/// agent (no network): swipe and tap between sections, open a note, tick a
/// task, open an image, chat with an agent and see its tool run.
final class SmokeTests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-test-mode", "-fixtures", "-stub-agent", "-theme", "dark-glass"]
        app.launch()
    }

    func testSectionsFilesAndChat() {
        // Agents first, with the staged chats.
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(app.buttons.matching(identifier: "chat.row").count, 2)

        // Swipe to Files.
        app.swipeLeft()
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5))
        // And back with the indicator.
        app.buttons["section.agents"].tap()
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 5))
        app.buttons["section.files"].tap()
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5))

        // A note: rendered, with its table; a task toggles.
        app.buttons["file.Welcome.md"].tap()
        XCTAssertTrue(app.scrollViews["markdown.reader"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.scrollViews["markdown.table"].exists || app.otherElements["markdown.table"].exists)
        let task = app.buttons["task.7"]
        XCTAssertTrue(task.waitForExistence(timeout: 3))
        XCTAssertEqual(task.label, "Not done")
        task.tap()
        XCTAssertTrue(app.buttons["task.7"].waitForExistence(timeout: 3))
        expectation(for: NSPredicate(format: "label == 'Done'"), evaluatedWith: app.buttons["task.7"])
        waitForExpectations(timeout: 5)
        // Deep in a section the indicator is hidden and a swipe right goes
        // back (the system gesture), not to the other section.
        XCTAssertFalse(app.buttons["section.agents"].exists)
        app.scrollViews["markdown.reader"].swipeRight()
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Agents"].exists)

        // An image opens in the zoomable viewer.
        app.buttons["file.Harbor.png"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["image.viewer"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // A new note opens in the editor.
        app.buttons["files.add"].tap()
        app.buttons["files.newNote"].tap()
        let alert = app.alerts["New Note"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertEqual(alert.textFields.firstMatch.value as? String, "Untitled")
        alert.buttons["Create"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["markdown.editor"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["file.Untitled.md"].waitForExistence(timeout: 5))

        // Chat with the folder's agent through the scripted transport.
        app.buttons["section.agents"].tap()
        app.buttons["chats.new"].tap()
        app.buttons["newChat.Lorekeeper"].tap()
        let field = app.textFields["composer.field"].exists ? app.textFields["composer.field"] : app.textViews["composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["composer.mic"].exists)
        field.tap()
        field.typeText("What's in my folder?")
        app.buttons["composer.send"].tap()
        XCTAssertTrue(app.buttons["chat.tool"].waitForExistence(timeout: 10))
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Reading List.md'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 15))
    }
}
