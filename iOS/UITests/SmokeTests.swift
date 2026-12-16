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
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Reading List.md'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 15))
        // Quiet chat: no tool rows inline; the work is behind the agent's avatar.
        XCTAssertFalse(app.buttons["chat.tool"].exists)
        app.buttons.matching(identifier: "chat.avatar.Lorekeeper").firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["details.step"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
    }

    /// A group chat where one agent hands work to another and the result
    /// comes back, an approval card, and an agent made on the phone.
    func testGroupChatHandoffApprovalAndAgentEditor() {
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))

        // A group with both fixture agents.
        app.buttons["chats.new"].tap()
        XCTAssertTrue(app.buttons["newChat.group"].waitForExistence(timeout: 5))
        app.buttons["newChat.group"].tap()
        app.buttons["newChat.start"].tap()
        let field = app.textFields["composer.field"].exists ? app.textFields["composer.field"] : app.textViews["composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("@Lorekeeper make a short video of the Kyoto plan")
        app.buttons["composer.send"].tap()
        // Lorekeeper asks @Storyboard, Storyboard writes the outline and hands back.
        XCTAssertTrue(app.descendants(matching: .any)["chat.author.Storyboard"].waitForExistence(timeout: 15))
        let back = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS \"Storyboard's outline\"")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 15))
        // What Storyboard changed is listed behind its avatar.
        app.buttons.matching(identifier: "chat.avatar.Storyboard").firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["details.file"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()

        // Deleting asks first.
        field.tap()
        field.typeText("@Lorekeeper please tidy up")
        app.buttons["composer.send"].tap()
        let allow = app.buttons["permission.allow"]
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["permission.deny"].exists)
        allow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["permission.outcome"].waitForExistence(timeout: 5))
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'if you want it back'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))

        // A new agent from the phone joins the folder's agents.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 5))
        app.buttons["chats.more"].tap()
        app.buttons["chats.agents"].tap()
        XCTAssertTrue(app.buttons["agents.new"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["agent.row.Storyboard"].exists)
        app.buttons["agents.new"].tap()
        let name = app.textFields["agent.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Scout")
        app.buttons["agent.save"].tap()
        XCTAssertTrue(app.buttons["agent.row.Scout"].waitForExistence(timeout: 5))
    }
}
