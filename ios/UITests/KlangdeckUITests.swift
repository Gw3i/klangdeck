import XCTest

/// Drives the real app: the TypeScript board inside the SwiftUI WebView, touch input and the system Files picker.
@MainActor final class KlangdeckUITests: XCTestCase {
  private let app = XCUIApplication()

  private var pads: XCUIElementQuery { app.pads }

  private func launchBoard() {
    continueAfterFailure = false
    XCUIDevice.shared.orientation = .portrait
    app.launch()
    XCTAssertTrue(pads.firstMatch.waitForExistence(timeout: 20), "board did not render")
  }

  /// Waits until the Debug-only probe reports the given fragment, for example `"audio":"running"`.
  private func waitForProbe(_ fragment: String, timeout: TimeInterval = 10) -> Bool {
    let probed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", fragment), object: app.staticTexts["qa-probe"])
    return XCTWaiter.wait(for: [probed], timeout: timeout) == .completed
  }

  private func assertAllPadsVisible(_ context: String) {
    XCTAssertEqual(pads.count, 16, context)
    let screen = app.windows.firstMatch.frame
    for index in 0..<pads.count {
      let pad = pads.element(boundBy: index)
      XCTAssertTrue(screen.contains(pad.frame), "\(context): \(pad.label) is outside the screen")
      XCTAssertGreaterThanOrEqual(min(pad.frame.width, pad.frame.height), 44, "\(context): \(pad.label) is smaller than 44 pt")
    }
    XCTAssertFalse(app.webViews.buttons["Hide"].exists, "\(context): the Mac-only Hide button shows")
    // The native glass Stop and Settings keep 44 pt targets that never cover a pad.
    let padFrames = (0..<pads.count).map { pads.element(boundBy: $0).frame }
    for name in ["Stop all sounds", "Settings"] {
      let tool = app.buttons[name]
      XCTAssertFalse(app.webViews.buttons[name].exists, "\(context): the web \(name) still shows next to the native one")
      XCTAssertTrue(tool.isHittable, "\(context): \(name) is not tappable")
      XCTAssertGreaterThanOrEqual(min(tool.frame.width, tool.frame.height), 44, "\(context): \(name) is smaller than 44 pt")
      XCTAssertFalse(padFrames.contains { $0.intersects(tool.frame) }, "\(context): \(name) covers a pad")
    }
  }

  func testAllPadsFitPortraitAndLandscape() {
    launchBoard()
    assertAllPadsVisible("portrait")
    snapshot("portrait")
    XCUIDevice.shared.orientation = .landscapeLeft
    pause(2) // the board re-lays out on resize
    assertAllPadsVisible("landscape")
    snapshot("landscape")
  }

  func testFirstTapAfterColdLaunchPlaysAndWidgetFilesSync() {
    launchBoard() // launch() always starts a fresh process
    XCTAssertTrue(waitForProbe("\"native\":\"synced\""), "widget files were not committed by the app")
    let demo = app.webViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Demo · Gong'")).firstMatch
    XCTAssertTrue(demo.exists)
    demo.tap()
    // Web Audio follows the silent switch on iPhone, so app taps use the native player the widget uses,
    // with the same stored file: Gong is demo-2. One reading proves it played and which sound it was.
    XCTAssertTrue(waitForProbe("plays=1 playing=1 stops=0 stopped=0 last=demo-2", timeout: 1.2), "first touch did not play natively: \(app.staticTexts["qa-probe"].label)")
    // Failures surface as an alert-role notice reading "Sound could not be played".
    XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'could not be played'")).firstMatch.waitForExistence(timeout: 2))
  }

  func testRenameInSettingsPersistsAfterRelaunch() {
    launchBoard()
    let name = "QA \(Int.random(in: 100...999))"
    app.buttons["Settings"].tap()
    let field = app.webViews.textFields["Sound name"]
    XCTAssertTrue(field.waitForExistence(timeout: 5), "settings did not open")
    snapshot("settings")
    // Tap the right end so the cursor sits after the existing text, then delete it.
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40) + name)
    app.webViews.buttons["Save"].tap()
    let renamed = NSPredicate(format: "label BEGINSWITH %@", "\(name), key ")
    XCTAssertTrue(pads.matching(renamed).firstMatch.waitForExistence(timeout: 5))

    app.terminate()
    launchBoard()
    XCTAssertTrue(pads.matching(renamed).firstMatch.exists, "rename was not saved")
  }

  /// Settings with an unsaved name: more taps on the native gear keep the one dialog and the typed text. The icon
  /// picker shows every match of a search as a full-size target, the chosen icon returns to the editor, and Save
  /// stores name and icon across a relaunch. Cancelling the Files picker leaves Settings usable.
  func testSettingsKeepEditsThroughGearIconPickerAndFilesCancel() {
    launchBoard()
    let gear = app.buttons["Settings"], field = app.webViews.textFields["Sound name"]
    gear.tap()
    XCTAssertTrue(field.waitForExistence(timeout: 5), "settings did not open")
    let name = "Edit \(Int.random(in: 100...999))"
    field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40) + name)
    for _ in 0..<2 where gear.isHittable {
      gear.tap()
      pause(0.5)
    }
    XCTAssertEqual(app.webViews.textFields.matching(identifier: "Sound name").count, 1, "a second Settings opened")
    XCTAssertEqual(field.value as? String, name, "the gear reset the unsaved name")

    app.webViews.buttons["Choose icon"].tap()
    let search = app.webViews.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 5), "icon picker did not open")
    search.tap()
    search.typeText("star")
    XCTAssertTrue(app.webViews.staticTexts["27 Icons"].waitForExistence(timeout: 5), "unexpected search result")
    // Icon buttons carry aria-pressed, so WebKit exposes them as switches.
    // Every match appears once while scrolling, as a target of at least 44 pt that fits the picker's width.
    let results = app.webViews.otherElements["Available icons"]
    var seen = Set<String>(), unchanged = 0
    while unchanged < 2 {
      let before = seen.count
      for icon in results.switches.allElementsBoundByIndex where icon.isHittable {
        seen.insert(icon.label)
        XCTAssertGreaterThanOrEqual(min(icon.frame.width, icon.frame.height), 44, "\(icon.label) is \(icon.frame.size)")
        XCTAssertTrue(results.frame.insetBy(dx: -1, dy: -1).minX <= icon.frame.minX && icon.frame.maxX <= results.frame.maxX + 1, "\(icon.label) is cut off")
      }
      unchanged = seen.count == before ? unchanged + 1 : 0
      results.swipeUp(velocity: .slow)
    }
    XCTAssertEqual(seen.count, 27, "icons lost or repeated: \(seen.sorted())")
    snapshot("icon picker")
    search.doubleTap()
    search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 10) + "rocket")
    let rocket = results.switches["Rocket"]
    XCTAssertTrue(rocket.waitForExistence(timeout: 5))
    rocket.tap()
    app.webViews.buttons["Use icon"].tap()
    XCTAssertTrue(search.waitForNonExistence(timeout: 5), "icon picker did not close")
    XCTAssertEqual(field.value as? String, name, "the icon picker reset the unsaved name")
    app.webViews.buttons["Save"].tap()
    let renamed = pads.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name), key "))
    XCTAssertTrue(renamed.firstMatch.waitForExistence(timeout: 5), "name not saved")

    app.terminate()
    launchBoard()
    XCTAssertTrue(renamed.firstMatch.exists, "name lost after relaunch")
    gear.tap()
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    XCTAssertEqual(field.value as? String, name)
    app.webViews.buttons["Choose icon"].tap()
    XCTAssertTrue(app.webViews.staticTexts["Rocket"].waitForExistence(timeout: 5), "icon not saved")
    app.webViews.buttons["Cancel"].tap()

    // Files picker opened from Settings and cancelled: Settings stays open and closes normally.
    app.webViews.buttons["Choose sound"].tap()
    let cancel = app.buttons["Cancel"].firstMatch
    XCTAssertTrue(cancel.waitForExistence(timeout: 10), "Files picker did not open")
    cancel.tap()
    XCTAssertTrue(field.waitForExistence(timeout: 5), "Settings gone after cancelling Files")
    app.webViews.buttons["Close settings"].tap()
    XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Settings did not close")
    XCTAssertTrue(pads.firstMatch.isHittable, "board not usable after Settings")
  }

  /// Needs "klangdeck-qa.wav" in the simulator's On My iPhone/iPad folder (see README, iPhone and iPad).
  /// Earlier imports of it are removed first, so every run imports into the same free pad and the board never fills up.
  func testImportFromFilesPicker() {
    launchBoard()
    app.removeImports(named: "klangdeck-qa")
    let imported = app.importSound(named: "klangdeck-qa")
    // Tapped before the widget sync has uploaded it: the app must fetch the file and play it natively,
    // not fall back to Web Audio, which is silent in silent mode on a real iPhone.
    imported.tap()
    XCTAssertTrue(waitForProbe("plays=1 playing=1", timeout: 5), "a fresh import did not play natively: \(app.staticTexts["qa-probe"].label)")
    XCTAssertFalse(app.staticTexts["qa-probe"].label.contains("last=demo"), "another sound played")
  }

  /// Needs the 4.8 s klangdeck-qa sound imported by testImportFromFilesPicker, so Stop clearly cuts a playing clip.
  func testStopButtonStopsPlayingSound() {
    launchBoard()
    let long = pads.matching(NSPredicate(format: "label BEGINSWITH 'klangdeck-qa'"))
    XCTAssertGreaterThan(long.count, 0, "run testImportFromFilesPicker first")
    long.element(boundBy: long.count - 1).tap()
    XCTAssertTrue(waitForProbe("playing=1", timeout: 2), "the sound did not start")
    let stop = app.buttons["Stop all sounds"]
    XCTAssertTrue(stop.isHittable, "Stop is visible without a keyboard")
    stop.tap()
    // One native Stop: the board's echo clears only its own state, so it cannot cut a sound started meanwhile.
    XCTAssertTrue(waitForProbe("playing=0 stops=1 stopped=1", timeout: 1.5), "Stop did not end the clip once: \(app.staticTexts["qa-probe"].label)")
    pause(1)
    let probe = app.staticTexts["qa-probe"].label
    XCTAssertTrue(probe.contains("stops=1 "), "a second native Stop followed: \(probe)")
    snapshot("after stop")
  }
}

/// Board fixtures shared by the app and widget tests.
@MainActor extension XCUIApplication {
  /// Pad buttons carry "<name or Add sound>, key <K>" as their accessible label.
  var pads: XCUIElementQuery {
    webViews.buttons.matching(NSPredicate(format: "label CONTAINS ', key '"))
  }

  /// Removes every pad holding the sound `name` in Settings, so a fixture import always finds a free pad.
  func removeImports(named name: String) {
    let earlier = pads.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name), key ")).count
    guard earlier > 0 else { return }
    buttons["Settings"].tap()
    let picker = webViews.otherElements["Pad"]
    XCTAssertTrue(picker.waitForExistence(timeout: 5), "settings did not open")
    for _ in 0..<earlier {
      picker.tap()
      // The pad picker lists "<key> · <name>" for every pad.
      let option = buttons.matching(NSPredicate(format: "label ENDSWITH %@", " · \(name)")).firstMatch
      XCTAssertTrue(option.waitForExistence(timeout: 5), "pad picker did not open")
      option.tap()
      webViews.buttons["Remove sound"].tap()
      let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value ENDSWITH ' · Empty'"), object: picker)
      XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed, "earlier import of \(name) not removed")
    }
    webViews.buttons["Close settings"].tap()
  }

  /// Imports `<name>.wav` from the On My iPhone/iPad folder into the first empty pad through the real Files picker,
  /// keeps the suggested icon and returns the new pad.
  @discardableResult func importSound(named name: String) -> XCUIElement {
    let empty = pads.matching(NSPredicate(format: "label BEGINSWITH 'Add sound'")).firstMatch
    XCTAssertTrue(empty.waitForExistence(timeout: 5), "no empty pad for \(name)")
    let key = String(empty.label.suffix(1))
    empty.tap()
    let file = cells.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name)).firstMatch
    if !file.waitForExistence(timeout: 8) {
      // iPad opens the picker in Recents with a sidebar; pick the local folder.
      cells.matching(NSPredicate(format: "identifier BEGINSWITH 'DOC.sidebar.item.On My'")).firstMatch.tap()
    }
    XCTAssertTrue(file.waitForExistence(timeout: 10), "\(name) not shown in the Files picker")
    file.tap()
    let keep = webViews.buttons["Keep icon"]
    XCTAssertTrue(keep.waitForExistence(timeout: 10), "import of \(name) did not finish")
    keep.tap()
    let imported = pads.matching(NSPredicate(format: "label == %@", "\(name), key \(key)")).firstMatch
    XCTAssertTrue(imported.waitForExistence(timeout: 5), "\(name) not on pad \(key)")
    return imported
  }
}

extension XCTestCase {
  @MainActor func snapshot(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func pause(_ seconds: TimeInterval) {
    let elapsed = expectation(description: "pause")
    elapsed.isInverted = true
    wait(for: [elapsed], timeout: seconds)
  }
}

/// Read-only diagnostic for a real device with the user's own board: no reset, import, rename, bank or settings change.
/// It launches the installed board as it is, presses one assigned pad, backgrounds and resumes once, and attaches
/// a screenshot plus the Debug probe (renderer and native player state, no sound names) at each step.
/// Run only this method on a physical device; see .context/ios-black-progress.md.
@MainActor final class PhysicalDiagnosticUITests: XCTestCase {
  private let app = XCUIApplication()

  func testExistingBoardSurvivesPadPress() {
    continueAfterFailure = true // capture every step, then report
    app.launch()
    let pads = app.webViews.buttons.matching(NSPredicate(format: "label CONTAINS ', key ' AND NOT (label BEGINSWITH 'Add sound')"))
    let rendered = pads.firstMatch.waitForExistence(timeout: 20)
    record("1 launched")
    guard rendered else { return XCTFail("no assigned pad appeared") }

    pads.firstMatch.tap()
    pause(3)
    record("2 after pad press")

    XCUIDevice.shared.press(.home)
    pause(2)
    app.activate()
    pause(3)
    record("3 after resume")

    let probe = app.staticTexts["qa-probe"].label
    XCTAssertTrue(probe.contains("\"isLost\":false"), "WebGL context lost: \(probe)")
    XCTAssertTrue(probe.contains("\"lost\":0"), "WebGL context was lost at some point: \(probe)")
    XCTAssertTrue(probe.contains("\"error\":\"\""), "the board reported an error: \(probe)")
  }

  /// Screenshots only: the app as it opens, then the Home Screen page with the klangdeck widget. It only swipes
  /// between pages: no taps on pads, widgets or icons, no rearranging, no settings. Other pages are never captured.
  func testCaptureAppAndHomeScreen() {
    app.launch()
    pause(4)
    snapshot("app")
    guard showWidget() else { return XCTFail("klangdeck widget not found on the Home Screen pages") }
    snapshot("home screen widget")
  }

  /// Widget presses must not bring the app forward. Works with the installed Release app and the user's own board:
  /// it starts on the Home Screen without launching the app, presses only an assigned pad, Stop and one empty pad,
  /// and quits the app once for a cold press. Sound names are never recorded.
  func testWidgetStaysOnHomeScreen() {
    continueAfterFailure = true // collect every press, then report
    guard showWidget() else { return XCTFail("klangdeck widget not found on the Home Screen pages") }
    note("0 before")

    press(springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play '")).firstMatch, "1 assigned pad, warm")
    press(springboard.buttons["Stop all sounds"], "2 Stop, warm")
    let empty = springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Pad ' AND label ENDSWITH ', empty'")).firstMatch
    if empty.exists { press(empty, "3 empty pad") } else { note("3 no empty pad on the widget") }

    app.terminate()
    press(springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play '")).firstMatch, "4 assigned pad, cold")
    press(springboard.buttons["Stop all sounds"], "5 Stop, cold")
  }

  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  /// Shows the Home Screen page with the klangdeck widget. Presses Home only when the widget is not already in view,
  /// because Home on the Home Screen jumps to another page. Then swipes up to 5 pages right, then up to 10 back left.
  private func showWidget() -> Bool {
    let stop = springboard.buttons["Stop all sounds"]
    let visible = { stop.exists && stop.isHittable }
    if visible() { return true }
    XCUIDevice.shared.press(.home)
    pause(2)
    for page in 0..<15 {
      if visible() { return true }
      if page < 5 { springboard.swipeRight() } else { springboard.swipeLeft() }
      pause(1)
    }
    return visible()
  }

  /// Taps the element's centre, then checks the app stayed out of the foreground. Empty pads are buttons that do nothing.
  private func press(_ element: XCUIElement, _ step: String) {
    if app.state == .runningForeground && !showWidget() { return XCTFail("\(step): widget not found") }
    guard element.exists else { return XCTFail("\(step): not on the widget") }
    snapshot("\(step) before")
    let frame = element.frame
    element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    pause(2)
    // Where the tap landed, and in Debug builds the native player's counters (no sound names).
    let probe = app.state == .runningForeground ? app.staticTexts["qa-probe"] : nil
    note("\(step) frame \(frame) tap \(CGPoint(x: frame.midX, y: frame.midY)) \((probe?.exists ?? false) ? probe!.label.components(separatedBy: " plays=").last.map { "plays=" + $0 } ?? "" : "")")
    snapshot(step)
    XCTAssertNotEqual(app.state, .runningForeground, "\(step): the app opened")
  }

  private func note(_ step: String) {
    let names: [XCUIApplication.State: String] = [.unknown: "unknown", .notRunning: "not running", .runningBackgroundSuspended: "background suspended", .runningBackground: "background", .runningForeground: "foreground"]
    let state = XCTAttachment(string: "\(step): app \(names[app.state] ?? "?")")
    state.name = "\(step) state"
    state.lifetime = .keepAlways
    add(state)
  }

  private func record(_ step: String) {
    snapshot(step)
    let probe = XCTAttachment(string: app.staticTexts["qa-probe"].label)
    probe.name = "\(step) probe"
    probe.lifetime = .keepAlways
    add(probe)
  }
}
