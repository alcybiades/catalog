import XCTest

/// Dictation in the chat composer with the scripted recognizer (the
/// simulator has no dependable microphone): tap to start, words land in
/// the field, tap to stop; cancel puts the text back; voice mode opens and
/// finishes; press and hold records until release.
final class DictationUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-test-mode", "-fixtures", "-stub-agent", "-theme", "light-glass", "-chat", "first", "-dictation-stub"]
        app.launch()
    }

    private var field: XCUIElement {
        app.textFields["composer.field"].exists ? app.textFields["composer.field"] : app.textViews["composer.field"]
    }

    private func fieldValue() -> String { field.value as? String ?? "" }

    func testTapToDictateCancelAndVoiceMode() {
        let mic = app.descendants(matching: .any)["composer.mic"]
        XCTAssertTrue(mic.waitForExistence(timeout: 10))

        // Tap: starts; the script's first phrase lands in the field.
        mic.tap()
        XCTAssertTrue(app.buttons["dictation.cancel"].waitForExistence(timeout: 5))
        expectation(for: NSPredicate(format: "value CONTAINS 'Krea Bots folder'"), evaluatedWith: field)
        waitForExpectations(timeout: 15)
        // Tap again: stops; the strip goes away and the text stays.
        mic.tap()
        let cancel = app.buttons["dictation.cancel"]
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: cancel)
        waitForExpectations(timeout: 10)
        let dictated = fieldValue()
        XCTAssertTrue(dictated.hasPrefix("Hey Starchild, can you open the DaVinci Resolve notes"), dictated)

        // Start again and cancel: the field goes back to what it was.
        mic.tap()
        XCTAssertTrue(app.buttons["dictation.cancel"].waitForExistence(timeout: 5))
        expectation(for: NSPredicate(format: "value.length > %d", dictated.count + 5), evaluatedWith: field)
        waitForExpectations(timeout: 15)
        app.buttons["dictation.cancel"].tap()
        expectation(for: NSPredicate(format: "value == %@", dictated), evaluatedWith: field)
        waitForExpectations(timeout: 5)

        // Voice mode: opens from the strip, shows the transcript, Done finishes it.
        mic.tap()
        XCTAssertTrue(app.buttons["dictation.expand"].waitForExistence(timeout: 5))
        app.buttons["dictation.expand"].tap()
        let transcript = app.descendants(matching: .any)["voice.transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["voice.done"].exists)
        sleep(2)
        app.buttons["voice.done"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.buttons["voice.done"])
        waitForExpectations(timeout: 10)
        XCTAssertGreaterThan(fieldValue().count, dictated.count)

        // Press and hold: records while held, finishes on release.
        let before = fieldValue()
        mic.press(forDuration: 3)
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.buttons["dictation.cancel"])
        waitForExpectations(timeout: 10)
        XCTAssertGreaterThan(fieldValue().count, before.count)
    }
}
