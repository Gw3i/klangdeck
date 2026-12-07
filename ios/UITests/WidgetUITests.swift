import XCTest

/// Adds the large widget to the Home Screen through SpringBoard, then presses its pads with the app not running.
@MainActor final class WidgetUITests: XCTestCase {
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
  private let app = XCUIApplication()

  /// Opens klangdeck in the widget gallery, which shows the small size first.
  private func openGallery() {
    springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 2)
    springboard.buttons["Edit"].tap()
    springboard.buttons["Add Widget"].firstMatch.tap()
    let search = springboard.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    search.tap()
    search.typeText("klangdeck")
    springboard.cells["klangdeck"].tap()
  }

  /// The app launches, syncs the board and sends the rendered artwork before it is closed.
  private func syncBoardAndArt() {
    app.launch()
    let probe = app.staticTexts["qa-probe"]
    XCTAssertTrue(probe.waitForExistence(timeout: 20))
    let synced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '\"native\":\"synced\",\"art\":true'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [synced], timeout: 15), .completed, "board or artwork not synced: \(probe.label)")
    app.terminate()
    XCUIDevice.shared.press(.home)
  }

  /// Screenshots of every size, drawn from the app's real board, for comparison with the board itself.
  func testWidgetGalleryShowsEverySize() {
    syncBoardAndArt()
    openGallery()
    for size in ["Small", "Medium", "Large"] {
      let preview = springboard.buttons.matching(NSPredicate(format: "label == 'klangdeck, Sound Pads' AND value CONTAINS %@", size)).firstMatch
      for _ in 0..<3 where !preview.isHittable { springboard.swipeLeft() }
      XCTAssertTrue(preview.isHittable, "\(size) preview not shown")
      snapshot("gallery \(size.lowercased())")
    }
    XCUIDevice.shared.press(.home)
    XCUIDevice.shared.press(.home)
  }

  /// Home Screen widget styles: Clear and Tinted remove the rendered shell and let the system draw glass.
  /// In every style a key press must play natively in the background, never open the app, and Stop must cut it.
  /// Uses the 4.8 s klangdeck-qa pad from testImportFromFilesPicker, so Stop clearly cuts a playing clip.
  func testWidgetInClearAndTintedStyles() {
    syncBoardAndArt()
    let pads = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play '"))
    if !pads.firstMatch.waitForExistence(timeout: 3) { addLargeWidget() }
    let long = springboard.buttons["Play klangdeck-qa"].firstMatch
    XCTAssertTrue(long.waitForExistence(timeout: 5), "run testImportFromFilesPicker first")
    let probe = app.staticTexts["qa-probe"]
    for style in ["Clear", "Tinted", "Default"] {
      setWidgetStyle(style)
      XCTAssertTrue(pads.firstMatch.isHittable, "\(style): pads not pressable")
      XCTAssertTrue(springboard.buttons["Stop all sounds"].isHittable, "\(style): Stop not pressable")
      snapshot("widget \(style.lowercased())")
      // A fresh app process per style, so the probe's counters below belong to this style's press and Stop only.
      app.terminate()
      // A key press plays in the background; the app must not open (a broken button falls back to opening it).
      long.tap()
      XCTAssertTrue(app.wait(for: .runningBackground, timeout: 15), "\(style): the intent did not launch the app in the background")
      pause(1.5)
      XCTAssertNotEqual(app.state, .runningForeground, "\(style): a key press opened the app")
      if app.state == .runningForeground { XCUIDevice.shared.press(.home) }
      springboard.buttons["Stop all sounds"].tap()
      pause(1)
      app.activate()
      XCTAssertTrue(probe.waitForExistence(timeout: 10))
      let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'plays=1 playing=0 stops=1 stopped=1 last='"), object: probe)
      XCTAssertEqual(XCTWaiter.wait(for: [counted], timeout: 5), .completed, "\(style): expected one native widget play that one Stop cut off, got: \(probe.label)")
      XCUIDevice.shared.press(.home)
    }
  }

  /// Switches the Home Screen widget style (Default, Clear or Tinted) through Edit > Customize.
  private func setWidgetStyle(_ style: String) {
    springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 2)
    springboard.buttons["Edit"].tap()
    springboard.buttons["Customize"].firstMatch.tap()
    let option = springboard.buttons[style].firstMatch
    XCTAssertTrue(option.waitForExistence(timeout: 5), "\(style) not offered: \(springboard.buttons.allElementsBoundByIndex.map(\.label))")
    option.tap()
    // Home closes the sheet, then leaves edit mode. The iPad sometimes keeps the sheet open after that; a tap on
    // empty wallpaper beside the sheet closes it there.
    XCUIDevice.shared.press(.home)
    XCUIDevice.shared.press(.home)
    pause(1)
    for _ in 0..<3 where springboard.buttons["Tinted"].exists {
      springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.45)).tap()
      pause(1)
      XCUIDevice.shared.press(.home)
      pause(1)
    }
    XCTAssertFalse(springboard.buttons["Tinted"].exists, "\(style): the Customize sheet stayed open")
    pause(1)
  }

  // Lighting probes, simulator only: each saves one shell light in the app's Settings, lets the app send fresh
  // widget art, then captures the app and the widget in Default and Clear. Run one at a time and copy the App Group
  // art files after each (see .context/appearance-probe.sh); the last one run leaves its lighting saved.
  func testLightingProbeOceanFull() { lightingProbe(hex: nil, fill: 1.3, name: "ocean 100") }
  func testLightingProbeOceanOff() { lightingProbe(hex: nil, fill: -0.3, name: "ocean 0") }
  func testLightingProbeCoralFull() { lightingProbe(hex: "E9503A", fill: 1.3, name: "coral 100") }

  private func lightingProbe(hex: String?, fill: CGFloat, name: String) {
    continueAfterFailure = false
    app.launch()
    let probe = app.staticTexts["qa-probe"]
    let synced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '\"native\":\"synced\",\"art\":true'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [synced], timeout: 20), .completed, "board or artwork not synced: \(probe.label)")
    app.buttons["Settings"].tap()
    let slider = app.webViews.sliders.firstMatch
    XCTAssertTrue(slider.waitForExistence(timeout: 5), "settings did not open")
    for _ in 0..<4 where !app.windows.firstMatch.frame.contains(slider.frame) { app.webViews.firstMatch.swipeUp() }
    if let hex {
      app.webViews.descendants(matching: .any)["Shell light color"].firstMatch.tap()
      let picker = app.otherElements["UIColorPicker"]
      XCTAssertTrue(picker.waitForExistence(timeout: 5), "color picker did not open")
      picker.buttons["Sliders"].tap()
      // Red, green, blue, then the sRGB hex field.
      let field = picker.textFields.element(boundBy: 3)
      field.tap()
      field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + hex + "\n")
      // The iPad shows the picker as a popover whose close button the keyboard can cover; a tap outside closes it.
      let close = picker.buttons["close"]
      if close.isHittable { close.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap() }
      XCTAssertTrue(picker.waitForNonExistence(timeout: 5), "color picker did not close")
    } else {
      app.webViews.buttons["Ocean blue"].tap()
    }
    // Drag from the thumb, which sits at the saved fill: a press elsewhere on a web slider does not move it.
    // The thumb's centre stays about 4 % inside each end of the track.
    let saved = CGFloat(Double((slider.value as? String ?? "50").filter(\.isNumber)) ?? 50) / 100
    snapshot("app settings before \(name)")
    slider.coordinate(withNormalizedOffset: CGVector(dx: 0.04 + saved * 0.92, dy: 0.5)).press(forDuration: 0.2, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: fill, dy: 0.5)))
    XCTAssertEqual(slider.value as? String, fill > 0.5 ? "100%" : "0%", "fill not set")
    pause(5) // the board sends widget art 1.5 s after the last lighting change
    snapshot("app settings \(name)")
    let close = app.webViews.buttons["Close settings"]
    for _ in 0..<4 where !app.windows.firstMatch.frame.contains(close.frame) { app.webViews.firstMatch.swipeDown() }
    close.tap()
    pause(1)
    snapshot("app \(name)")
    XCUIDevice.shared.press(.home)
    if !springboard.buttons["Stop all sounds"].waitForExistence(timeout: 10) { addLargeWidget() }
    XCTAssertTrue(springboard.buttons["Stop all sounds"].waitForExistence(timeout: 10), "widget not on the Home Screen")
    for style in ["Default", "Clear"] {
      setWidgetStyle(style)
      snapshot("widget \(style.lowercased()) \(name)")
    }
    setWidgetStyle("Default")
  }

  private func addLargeWidget() {
    openGallery()
    let large = springboard.buttons.matching(NSPredicate(format: "label == 'klangdeck, Sound Pads' AND value CONTAINS 'Large'")).firstMatch
    for _ in 0..<3 where !large.isHittable { springboard.swipeLeft() }
    snapshot("widget gallery")
    springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).firstMatch.tap()
    springboard.buttons["Done"].firstMatch.tap()
  }

  /// Two fresh imports used from the widget the way a person does: the short sound plays to its natural end, then the
  /// long one starts, restarts, plays alongside the short one, Stop ends both and the long one plays again. Then the
  /// same from a cold start. Needs qa-seq-short.wav (2.5 s) and qa-seq-long.wav (25 s) in the On My iPhone/iPad folder.
  func testTwoNewImportsKeepPlayingFromTheWidget() {
    continueAfterFailure = false
    let short = "qa-seq-short", long = "qa-seq-long"
    app.launch()
    XCTAssertTrue(app.pads.firstMatch.waitForExistence(timeout: 20), "board did not render")
    for name in [short, long] { app.removeImports(named: name) }
    let imported = [short, long].map { app.importSound(named: $0) }
    // Each sound's stored id, read from one app tap: the widget presses below must play exactly these sounds.
    let probe = app.staticTexts["qa-probe"]
    XCTAssertTrue(probe.waitForExistence(timeout: 10), "no QA probe")
    // The probe refreshes every 300 ms, so each read waits for this tap's own play count, and Stop waits for silence.
    let wait = { (state: String, what: String) in
      let seen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", state), object: probe)
      XCTAssertEqual(XCTWaiter.wait(for: [seen], timeout: 5), .completed, "\(what): expected \(state), got: \(probe.label)")
    }
    let ids = imported.map { pad -> String in
      let before = Int(probe.label.components(separatedBy: "plays=").last?.prefix { $0.isNumber } ?? "") ?? -1
      XCTAssertGreaterThanOrEqual(before, 0, "no play count on the probe: \(probe.label)")
      pad.tap()
      wait("plays=\(before + 1) playing=1 ", "\(pad.label) did not play in the app")
      let id = probe.label.components(separatedBy: " last=").last ?? ""
      app.buttons["Stop all sounds"].tap()
      wait(" playing=0 ", "Stop after \(pad.label)")
      return id
    }
    XCTAssertEqual(Set(ids).count, 2, "the two imports share an id: \(ids)")
    XCTAssertFalse(ids.contains { $0.isEmpty || $0.hasPrefix("demo") }, "unexpected ids: \(ids)")
    pause(3) // the board commits the new pads, then sends the widget its files
    let synced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '\"native\":\"synced\"'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [synced], timeout: 20), .completed, "board not synced: \(probe.label)")
    app.terminate()
    XCUIDevice.shared.press(.home)

    let stop = springboard.buttons["Stop all sounds"]
    if !stop.waitForExistence(timeout: 5) { addLargeWidget() }
    let playShort = springboard.buttons["Play \(short)"].firstMatch, playLong = springboard.buttons["Play \(long)"].firstMatch
    XCTAssertTrue(playShort.waitForExistence(timeout: 10) && playLong.exists, "the widget does not show both new sounds")

    press(playShort, then: 4.5) // 2.5 s clip, so it ends on its own before the next press
    press(playLong, then: 1.5)
    press(playLong, then: 1.5) // restarts the long sound
    press(playShort, then: 1) // plays alongside it
    press(stop, then: 1.5) // ends both
    press(playLong, then: 1.5)
    press(stop, then: 1)
    expectCounts("plays=5 playing=0 stops=2 stopped=3 last=\(ids[1])", "warm sequence")

    // Cold: the first press starts the app in the background, the short clip ends, and the next press still plays.
    app.terminate()
    press(playShort, then: 4.5)
    press(playLong, then: 1.5)
    press(stop, then: 1)
    expectCounts("plays=2 playing=0 stops=1 stopped=1 last=\(ids[1])", "cold sequence")
  }

  /// Presses a widget button from the Home Screen, checks the app stayed in the background, then waits.
  private func press(_ button: XCUIElement, then seconds: TimeInterval) {
    if app.state == .runningForeground { XCUIDevice.shared.press(.home) }
    XCTAssertTrue(button.waitForExistence(timeout: 5), "\(button.label) not on the widget")
    button.tap()
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 15), "\(button.label): the intent did not run the app in the background")
    pause(seconds)
    XCTAssertNotEqual(app.state, .runningForeground, "\(button.label): a widget press opened the app")
  }

  /// Opens the app and checks the native player's counters since this app process started.
  private func expectCounts(_ counts: String, _ context: String) {
    app.activate()
    let probe = app.staticTexts["qa-probe"]
    XCTAssertTrue(probe.waitForExistence(timeout: 10))
    let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label ENDSWITH %@", counts), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [counted], timeout: 5), .completed, "\(context): expected \(counts), got: \(probe.label)")
    XCUIDevice.shared.press(.home)
  }

  /// Uses the 4.8 s klangdeck-qa pad from testImportFromFilesPicker, so Stop clearly cuts a playing clip.
  func testWidgetPadPlaysInBackgroundAndStopEndsIt() {
    syncBoardAndArt()

    // Pads with a sound play; empty pads are buttons that do nothing. Both are found by their labels.
    let pads = springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Play ' OR (label BEGINSWITH 'Pad ' AND label ENDSWITH ', empty')"))
    if !pads.firstMatch.waitForExistence(timeout: 3) { addLargeWidget() }
    XCTAssertTrue(pads.firstMatch.waitForExistence(timeout: 10), "widget pads not on the Home Screen")
    // An empty pad's label can appear on more than one accessibility element, so count those labels once.
    let playable = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play '")).count
    let empty = Set(springboard.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH ', empty'")).allElementsBoundByIndex.map(\.label)).count
    XCTAssertEqual(playable + empty, 16, "large widget shows 16 pads")
    snapshot("home screen widget")
    let stop = springboard.buttons["Stop all sounds"]
    // The iPad Home Screen draws widgets at 87.5 %, so a 44 pt target measures 38.5 pt on screen there.
    let scale = UIDevice.current.userInterfaceIdiom == .pad ? 0.875 : 1
    XCTAssertGreaterThanOrEqual(min(stop.frame.width, stop.frame.height), 44 * scale - 0.5, "widget Stop target is \(stop.frame.size)")

    // The newest import sits on the highest pad; SpringBoard's element order is not grid order.
    let long = springboard.buttons.matching(NSPredicate(format: "label == 'Play klangdeck-qa'")).allElementsBoundByIndex
      .max { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    XCTAssertNotNil(long, "run testImportFromFilesPicker first")
    long?.tap()
    // AudioPlaybackIntent starts the app in the background; it must not come to the foreground.
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 15), "the intent did not launch the app in the background")
    pause(1.5) // the clip is playing; the system may reorder intents tapped back to back
    springboard.buttons["Stop all sounds"].tap()
    pause(1)

    // The Debug-only probe shows the widget player's counters once the app is opened.
    app.activate()
    let probe = app.staticTexts["qa-probe"]
    XCTAssertTrue(probe.waitForExistence(timeout: 10))
    let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'plays=1 playing=0 stops=1 stopped=1'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 5), .completed, "expected one widget play that one Stop cut off, got: \(probe.label)")

    // A sound started in the app keeps playing after the app goes to the background; the widget Stop ends it.
    let appPads = app.webViews.buttons.matching(NSPredicate(format: "label BEGINSWITH 'klangdeck-qa, key '"))
    appPads.element(boundBy: appPads.count - 1).tap()
    let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'plays=2 playing=1'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 3), .completed, "the app tap did not play: \(probe.label)")
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
    springboard.buttons["Stop all sounds"].tap()
    pause(1)
    app.activate()
    let cut = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'plays=2 playing=0 stops=2 stopped=2'"), object: probe)
    XCTAssertEqual(XCTWaiter.wait(for: [cut], timeout: 5), .completed, "widget Stop did not end the app's sound: \(probe.label)")
  }
}
