import AVFoundation
import UIKit
import XCTest
@testable import Klangdeck

final class SharedStoreTests: XCTestCase {
  private var root: URL!
  private var store: SharedStore!

  override func setUp() {
    root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    store = SharedStore(root: root)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: root)
  }

  private func board(sound: String? = "demo-0", icon: String = "Music") -> BoardSnapshot {
    var pads = Array(repeating: PadSnapshot(name: "", icon: icon, sound: nil), count: 16)
    pads[0] = PadSnapshot(name: "Chime", icon: icon, sound: sound)
    return BoardSnapshot(bank: "My sounds", pads: pads)
  }

  private func json(_ object: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
  }

  /// A 0.1 s silent 16-bit mono WAV, which AVAudioPlayer accepts.
  private func wav(seconds: Double = 0.1) -> Data {
    let sampleRate = 44100, frames = Int(Double(sampleRate) * seconds)
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + frames * 2))
    data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
    append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); append(UInt32(frames * 2))
    data.append(Data(count: frames * 2))
    return data
  }

  private func png() -> Data {
    UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
  }

  /// A capture from a lost or hidden WebGL page is a correctly sized PNG with no visible pixel. It must never replace
  /// the widget's last good artwork; artwork with transparent corners, like the real shell, is still accepted.
  func testBlankArtworkNeverReplacesGoodArtwork() async throws {
    let size = CGSize(width: 300, height: 150)
    let blank = UIGraphicsImageRenderer(size: size).pngData { _ in }
    let corners = UIGraphicsImageRenderer(size: size).pngData { $0.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size)) }
    for id in ["shell", "key"] {
      try await store.save(kind: "art", id: id, data: corners)
      await XCTAssertThrowsAsync(try await self.store.save(kind: "art", id: id, data: blank), "blank \(id) artwork")
      let kept = try XCTUnwrap(store.artURL(id).flatMap { try? Data(contentsOf: $0) })
      XCTAssertEqual(kept, corners, "the last good \(id) artwork was replaced by a blank one")
    }
  }

  func testBoardReportsMissingAssetsThenCommits() async throws {
    let missing = try await store.commit(board())
    XCTAssertEqual(missing, .missing(["icon:Music", "sound:demo-0"]))
    XCTAssertNil(store.board(), "nothing is visible to the widget before all files exist")

    try await store.save(kind: "sound", id: "demo-0", data: wav())
    try await store.save(kind: "icon", id: "Music", data: png())
    let outcome = try await store.commit(board())
    XCTAssertEqual(outcome, .committed)
    XCTAssertEqual(store.board(), board())
    let played = try await store.soundData(id: "demo-0")
    XCTAssertFalse(played.isEmpty)
  }

  func testCommitDeletesUnreferencedFiles() async throws {
    try await store.save(kind: "sound", id: "demo-0", data: wav())
    try await store.save(kind: "sound", id: "old-sound", data: wav())
    try await store.save(kind: "icon", id: "Music", data: png())
    _ = try await store.commit(board())
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "sounds/old-sound.audio").path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "sounds/demo-0.audio").path))
  }

  func testRejectsBadInput() async throws {
    for id in ["../escape", "a/b", "", String(repeating: "a", count: 65), "name.png", "ü"] {
      do {
        try await store.save(kind: "sound", id: id, data: wav())
        XCTFail("accepted id \(id)")
      } catch {}
    }
    await XCTAssertThrowsAsync(try await self.store.save(kind: "sound", id: "noise", data: Data(repeating: 7, count: 100)), "unplayable sound")
    await XCTAssertThrowsAsync(try await self.store.save(kind: "script", id: "x", data: self.png()), "unknown kind")
    await XCTAssertThrowsAsync(try await self.store.save(kind: "icon", id: "Big", data: Data(repeating: 0, count: SharedStore.maxIconBytes + 1)), "large icon")
    var short = board()
    short.pads.removeLast()
    await XCTAssertThrowsAsync(try await self.store.commit(short), "15 pads")
    await XCTAssertThrowsAsync(try await self.store.commit(self.board(sound: "../../etc")), "bad sound id")
    await XCTAssertThrowsAsync(try await self.store.receive("{not json"), "malformed")
    await XCTAssertThrowsAsync(try await self.store.receive(self.json(["type": "eval"])), "unknown type")
    await XCTAssertThrowsAsync(try await self.store.receive(String(repeating: " ", count: SharedStore.maxMessageBytes + 1)), "oversized")
    await XCTAssertThrowsAsync(try await self.store.soundData(id: "never-saved"), "unknown sound")
    await XCTAssertThrowsAsync(try await self.store.soundData(id: "../board"), "traversal sound id")
    await XCTAssertThrowsAsync(try await self.store.receive(self.json(["type": "play", "id": "../x"])), "traversal play id")
    await XCTAssertThrowsAsync(try await self.store.save(kind: "art", id: "logo", data: self.png()), "unknown artwork")
    await XCTAssertThrowsAsync(try await self.store.save(kind: "art", id: "shell", data: Data(repeating: 0, count: SharedStore.maxArtBytes + 1)), "large artwork")
  }

  func testReceiveDecodesMessages() async throws {
    let stop = try await store.receive(json(["type": "stop"]))
    XCTAssertEqual(stop, .stop)
    let play = try await store.receive(json(["type": "play", "id": "demo-2"]))
    XCTAssertEqual(play, .play("demo-2", nil))
    let retry = try await store.receive(json(["type": "play", "id": "demo-2", "ticket": ["generation": 4, "press": 2]]))
    XCTAssertEqual(retry, .play("demo-2", PadAudio.Ticket(generation: 4, press: 2)))
    let art = try await store.receive(json(["type": "asset", "kind": "art", "id": "shell", "data": png().base64EncodedString()]))
    XCTAssertEqual(art, .committed, "new artwork reloads the widget")
    XCTAssertNotNil(store.artURL("shell").flatMap { UIImage(contentsOfFile: $0.path) })
    let noise = Data(repeating: 7, count: 100).base64EncodedString()
    let unplayable = try await store.receive(json(["type": "asset", "kind": "sound", "id": "noise", "data": noise]))
    XCTAssertEqual(unplayable, .unplayable, "codec failures are a reply, not an error, so the board can send a WAV")
    let saved = try await store.receive(json(["type": "asset", "kind": "icon", "id": "Music", "data": png().base64EncodedString()]))
    XCTAssertEqual(saved, .saved)
    let boardJSON = String(decoding: try JSONEncoder().encode(board(sound: nil)), as: UTF8.self)
    let committed = try await store.receive("{\"type\":\"board\",\"board\":\(boardJSON)}")
    XCTAssertEqual(committed, .committed)
  }

  func testBankSwitchKeepsOtherBanksSounds() async throws {
    try await store.save(kind: "icon", id: "Music", data: png())
    try await store.save(kind: "sound", id: "bank-a", data: wav())
    try await store.save(kind: "sound", id: "bank-b", data: wav())
    let keep = ["bank-a", "bank-b"]
    var outcome = try await store.commit(board(sound: "bank-a"), keep: keep)
    XCTAssertEqual(outcome, .committed)
    outcome = try await store.commit(board(sound: "bank-b"), keep: keep)
    XCTAssertEqual(outcome, .committed)
    outcome = try await store.commit(board(sound: "bank-a"), keep: keep)
    XCTAssertEqual(outcome, .committed, "switching back needs no upload")
    await XCTAssertThrowsAsync(try await self.store.commit(self.board(), keep: ["../x"]), "bad keep id")
  }

  @MainActor func testRetriggerAndStopKeepOnePlayerAndCleanupPerSlot() async throws {
    let audio = PadAudio(), long = wav(seconds: 20)
    audio.read = { _ in long }
    for _ in 0..<5 { try await audio.start(sound: "c") }
    XCTAssertEqual(audio.playingCount, 1)
    XCTAssertEqual(audio.cleanupCount, 1, "retriggers cancel the old cleanup instead of piling up sleeping tasks")
    try await audio.start(sound: "h")
    XCTAssertEqual(audio.cleanupCount, 2)
    audio.stopAll()
    XCTAssertEqual(audio.playingCount, 0)
    XCTAssertEqual(audio.cleanupCount, 0, "Stop releases every player and its cleanup")
  }

  @MainActor func testSlowEarlierPressNeverReplacesNewerPress() async throws {
    let audio = PadAudio(), clip = wav()
    var calls = 0
    audio.read = { _ in
      calls += 1
      if calls == 1 {
        try await Task.sleep(for: .milliseconds(300))
        return Data("not audio".utf8) // would throw if it were still used
      }
      return clip
    }
    let first = Task { try await audio.start(sound: "a") }
    try await Task.sleep(for: .milliseconds(50))
    try await audio.start(sound: "a")
    try await first.value
    XCTAssertEqual(audio.playingCount, 1)
    audio.stopAll()
  }

  @MainActor func testStopCancelsPressStillLoading() async throws {
    let audio = PadAudio(), clip = wav()
    audio.read = { _ in
      try await Task.sleep(for: .milliseconds(300))
      return clip
    }
    let press = Task { try await audio.start(sound: "a") }
    try await Task.sleep(for: .milliseconds(50))
    audio.stopAll()
    try await press.value
    XCTAssertEqual(audio.playingCount, 0)

    try await audio.start(sound: "a")
    XCTAssertEqual(audio.playingCount, 1, "a press after Stop plays again")
    audio.stopAll()
  }

  /// The widget shows a rendered board; by the time a pad is pressed the app may have committed a newer one.
  /// The press must play the sound the user saw, or nothing, never whatever sits in that slot now.
  @MainActor func testWidgetPressPlaysTheSoundItShowedNotTheSlotsNewSound() async throws {
    let shown = wav(seconds: 0.1), newer = wav(seconds: 0.5)
    try await store.save(kind: "icon", id: "Music", data: png())
    try await store.save(kind: "sound", id: "shown", data: shown)
    try await store.save(kind: "sound", id: "newer", data: newer)
    _ = try await store.commit(board(sound: "shown"), keep: ["newer"])
    let rendered = try XCTUnwrap(store.board()).pads[0]
    _ = try await store.commit(board(sound: "newer"), keep: ["shown"])

    let audio = PadAudio(), store = store!
    var played: Data?
    audio.read = { id in
      let data = try await store.soundData(id: id)
      played = data
      return data
    }
    // The widget builds its intent from the pad it rendered.
    try await audio.start(sound: try XCTUnwrap(rendered.sound))
    XCTAssertEqual(played, shown, "the press played a different sound than the widget showed")
    audio.stopAll()

    // Once the shown sound is gone, the press fails instead of playing the slot's new sound.
    _ = try await store.commit(board(sound: "newer"))
    played = nil
    do {
      try await audio.start(sound: "shown")
      XCTFail("a deleted sound must not play")
    } catch {
      XCTAssertNotNil(error as? PadAudio.Missing)
    }
    XCTAssertNil(played)
  }

  /// A tap whose file is not stored yet: the app uploads it and retries with the ticket from `Missing`.
  @MainActor private func missingTicket(_ audio: PadAudio, _ sound: String) async throws -> PadAudio.Ticket {
    do {
      try await audio.start(sound: sound)
    } catch let missing as PadAudio.Missing {
      return missing.ticket
    }
    XCTFail("expected Missing")
    return PadAudio.Ticket(generation: -1, press: -1)
  }

  @MainActor func testStopDuringUploadCancelsTheRetryWithoutTouchingNewerSounds() async throws {
    let audio = PadAudio(), clip = wav(seconds: 20)
    var stored: Set<String> = ["newer"]
    audio.read = { id in
      guard stored.contains(id) else { throw KlangdeckError.noSound }
      return clip
    }
    // Widget Stop while the app uploads "clip", then a newer sound starts; the board has not heard of the Stop yet.
    let ticket = try await missingTicket(audio, "clip")
    audio.stopAll()
    try await audio.start(sound: "newer")
    stored.insert("clip")
    let duration = try await audio.start(sound: "clip", ticket: ticket)
    XCTAssertEqual(duration, 0, "the retry after Stop must not play")
    XCTAssertEqual(audio.playingCount, 1, "the newer sound keeps playing")

    // Without a Stop, the retry plays.
    stored.remove("clip")
    let fresh = try await missingTicket(audio, "clip")
    stored.insert("clip")
    let played = try await audio.start(sound: "clip", ticket: fresh)
    XCTAssertGreaterThan(played, 0)
    XCTAssertEqual(audio.playingCount, 2)
    audio.stopAll()
  }

  @MainActor func testNewerPressOrStopDuringTheMissingReadCancels() async throws {
    let audio = PadAudio(), clip = wav(seconds: 20)
    var stored = false
    audio.read = { _ in
      guard stored else { throw KlangdeckError.noSound }
      return clip
    }
    // A newer press of the same sound makes the waiting ticket obsolete.
    let old = try await missingTicket(audio, "clip")
    stored = true
    try await audio.start(sound: "clip")
    let obsolete = try await audio.start(sound: "clip", ticket: old)
    XCTAssertEqual(obsolete, 0)
    XCTAssertEqual(audio.playingCount, 1)
    audio.stopAll()

    // Stop while the read that finds no file is still running: no ticket comes back, nothing can restart later.
    stored = false
    audio.read = { _ in
      try await Task.sleep(for: .milliseconds(200))
      throw KlangdeckError.noSound
    }
    let press = Task { try await audio.start(sound: "clip") }
    try await Task.sleep(for: .milliseconds(50))
    audio.stopAll()
    let result = try await press.value
    XCTAssertEqual(result, 0, "a missing read that ends after Stop reports cancelled, not Missing")
  }

  /// A first tap waits in the store's queue, which a large upload can hold. A toolbar or widget Stop meanwhile must
  /// cancel it, and the sound started after the Stop keeps playing. Without a Stop the same request plays.
  @MainActor func testStopWhileTheStoreHoldsAPlayRequestCancelsIt() async throws {
    let audio = PadAudio(), clip = wav(seconds: 20)
    var reads: [String] = []
    audio.read = { id in
      reads.append(id)
      return clip
    }
    let held = Gate()
    let request = Task { try await duration(Bridge.reply(to: "{}", audio: audio) { _ in await held.pass(); return .play("old", nil) }) }
    await held.arrived()
    audio.stopAll()
    try await audio.start(sound: "newer")
    held.open()
    let reply = try await request.value
    XCTAssertEqual(reply, 0, "a press asked for before Stop must not start after it")
    XCTAssertEqual(reads, ["newer"], "the cancelled press never reads its file")
    XCTAssertEqual(audio.playingCount, 1, "the newer sound keeps playing")

    // A retry carries its own ticket; one from before the Stop stays cancelled through the same path.
    let stale = PadAudio.Ticket(generation: audio.generation - 1, press: 1)
    let retry = try await duration(Bridge.reply(to: "{}", audio: audio) { _ in .play("old", stale) })
    XCTAssertEqual(retry, 0)
    XCTAssertEqual(reads, ["newer"])

    // No Stop while the store holds the request: it plays.
    let calm = Gate()
    let playing = Task { try await duration(Bridge.reply(to: "{}", audio: audio) { _ in await calm.pass(); return .play("old", nil) }) }
    await calm.arrived()
    calm.open()
    let played = try await playing.value
    XCTAssertGreaterThan(played ?? 0, 0)
    XCTAssertEqual(audio.playingCount, 2)
    audio.stopAll()
  }

  /// The board sends its own Stop (Escape, bank switch, Settings) through the bridge. While a large upload holds the
  /// store's queue, that Stop must still cancel the tap sent before it and leave the tap sent after it playing.
  @MainActor func testBoardStopSkipsTheStoreQueue() async throws {
    let audio = PadAudio(), clip = wav(seconds: 20)
    audio.read = { _ in clip }
    let queue = Gate(), stopQueued = Gate(), laterSent = Gate()
    stopQueued.open()
    laterSent.open()
    let earlier = Task { try await duration(Bridge.reply(to: "{}", audio: audio) { _ in await queue.pass(); return .play("earlier", nil) }) }
    await queue.arrived()
    var stopReturned = false
    let stop = Task {
      _ = try await Bridge.reply(to: #"{"type":"stop"}"#, audio: audio) { _ in await stopQueued.pass(); await queue.pass(); return .stop }
      stopReturned = true
    }
    // Finite either way: the Stop returns at once, or it reaches the store's queue and waits there.
    while !stopReturned && !stopQueued.hasArrived { await Task.yield() }
    let later = Task { try await duration(Bridge.reply(to: "{}", audio: audio) { _ in await laterSent.pass(); await queue.pass(); return .play("later", nil) }) }
    await laterSent.arrived()
    queue.open()
    try await stop.value
    let before = try await earlier.value, after = try await later.value
    XCTAssertEqual(before, 0, "the tap sent before the Stop must not start")
    XCTAssertGreaterThan(after ?? 0, 0, "the tap sent after the Stop must play")
    XCTAssertEqual(audio.playingCount, 1)
    XCTAssertTrue(Bridge.isStop(#"{"type":"stop"}"#))
    XCTAssertFalse(Bridge.isStop(#"{"type":"play","id":"stop"}"#))
    audio.stopAll()
  }

  /// WebKit ends the navigation streams when the web content process dies. A page that loads and then keeps dying
  /// must reach the error screen instead of reloading forever.
  @MainActor func testReloadsStopAfterThreeFailuresEvenWhenEveryReloadLoads() async {
    var loads = 0, shown = 0
    // Test-only bound: a loop that resets its budget on every load would never end, so loads past 4 fail; such a
    // loop then stops on three failed loads in a row with the wrong count and error instead of hanging the suite.
    let error = await BoardView.keepLoaded(load: {
      loads += 1
      if loads > 4 { throw CancellationError() }
    }, loaded: { shown += 1 }, watch: { throw URLError(.networkConnectionLost) }, retryDelay: .zero)
    XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost, "the third failure ends the attempt")
    XCTAssertEqual(loads, 3)
    XCTAssertEqual(shown, 3, "every reload loaded, yet the failures after it still count")

    loads = 0
    let failedLoads = await BoardView.keepLoaded(load: { loads += 1; throw URLError(.cannotFindHost) }, loaded: {}, watch: {}, retryDelay: .zero)
    XCTAssertNotNil(failedLoads)
    XCTAssertEqual(loads, 3)

    // One crash, then the page stays up: recovered, no error screen.
    var crashes = 0
    let recovered = await BoardView.keepLoaded(load: {}, loaded: {}, watch: {
      crashes += 1
      if crashes == 1 { throw URLError(.networkConnectionLost) }
    }, retryDelay: .zero)
    XCTAssertNil(recovered)
  }

  @MainActor func testInterruptionStopsEverySoundAndTellsTheBoardOnce() async throws {
    let audio = PadAudio(), clip = wav(seconds: 20)
    var stored: Set<String> = ["long"], webStops = 0
    audio.read = { id in
      guard stored.contains(id) else { throw KlangdeckError.noSound }
      return clip
    }
    audio.stopWeb = { webStops += 1 }
    let waiting = try await missingTicket(audio, "late")
    try await audio.start(sound: "long")
    XCTAssertEqual(audio.playingCount, 1)
    let interruption = { (type: AVAudioSession.InterruptionType) in
      NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }
    interruption(.began)
    XCTAssertEqual(audio.playingCount, 0)
    XCTAssertEqual(audio.cleanupCount, 0)
    XCTAssertEqual(webStops, 1, "the board stops its own sounds too, once")
    stored.insert("late")
    let late = try await audio.start(sound: "late", ticket: waiting)
    XCTAssertEqual(late, 0, "a press waiting for its upload does not start after the interruption")
    interruption(.ended)
    XCTAssertEqual(webStops, 1, "the end of an interruption tells the board nothing")
    XCTAssertEqual(audio.playingCount, 0, "and restarts nothing")
  }

  /// The widget buttons run these intents; this runs them in the app process the way the system does.
  @MainActor func testWidgetIntentsPlayRetriggerAndStop() async throws {
    let audio = PadAudio.shared, clip = wav(), original = audio.read
    var stoppedWeb = false
    audio.read = { _ in clip }
    audio.stopWeb = { stoppedWeb = true }
    defer {
      audio.read = original
      audio.stopWeb = nil
    }
    _ = try await PlayPadIntent(sound: "a").perform()
    _ = try await PlayPadIntent(sound: "a").perform()
    _ = try await PlayPadIntent(sound: "f").perform()
    XCTAssertEqual(audio.playingCount, 2, "same pad retriggers, other pads play together")
    _ = try await StopSoundsIntent().perform()
    XCTAssertEqual(audio.playingCount, 0)
    XCTAssertTrue(stoppedWeb, "Stop also reaches sounds the web board plays")

    audio.read = { _ in throw KlangdeckError.noSound }
    do {
      _ = try await PlayPadIntent(sound: "d").perform()
      XCTFail("empty pad must report an error")
    } catch {
      XCTAssertEqual(error as? KlangdeckError, .noSound)
    }
  }

  func testImportStagingRefusesLargeFilesAndKeepsOverlappingPicks() async throws {
    let folder = root.appending(path: "staging", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let big = root.appending(path: "big.wav")
    FileManager.default.createFile(atPath: big.path, contents: nil)
    try FileHandle(forWritingTo: big).truncate(atOffset: UInt64(FilePicker.maxBytes + 1))
    do {
      _ = try await FilePicker.stage(big, in: folder)
      XCTFail("a file over 25 MB was staged")
    } catch {
      XCTAssertEqual((error as? CocoaError)?.code, .fileReadTooLarge)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "nothing is copied before the size check")

    // Two picks with the same file name staged at the same time, as when a second pick lands before WebKit read the first.
    let pick = root.appending(path: "pick.wav")
    try wav(seconds: 1).write(to: pick)
    async let first = FilePicker.stage(pick, in: folder)
    async let second = FilePicker.stage(pick, in: folder)
    let staged = try await [first, second]
    XCTAssertNotEqual(staged[0], staged[1])
    for copy in staged { XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: pick), "an overlapping pick removed or changed this copy") }

    // A later pick keeps fresh copies and sweeps only copies older than ten minutes.
    let later = try await FilePicker.stage(pick, in: folder, now: .now.addingTimeInterval(601))
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged[0].path), "stale copies are swept")
    XCTAssertTrue(FileManager.default.fileExists(atPath: later.path))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
  }

  func testSchemeServesBoardAndRefusesTraversal() async throws {
    let scheme = BundleScheme()
    var served = Data()
    for try await part in scheme.reply(for: URLRequest(url: URL(string: "klangdeck://app/index.html")!)) {
      if case .data(let data) = part { served.append(data) }
    }
    XCTAssertTrue(String(decoding: served, as: UTF8.self).contains("<main id=\"app\""))
    for path in ["klangdeck://app/../Info.plist", "klangdeck://app/%2e%2e/Info.plist", "klangdeck://evil/index.html"] {
      do {
        for try await _ in scheme.reply(for: URLRequest(url: URL(string: path)!)) {}
        XCTFail("served \(path)")
      } catch {}
    }
  }

  func testUnavailableContainerFailsClosed() async {
    let missing = SharedStore(root: nil)
    await XCTAssertThrowsAsync(try await missing.commit(self.board()), "no container")
    XCTAssertNil(missing.board())
  }
}

func XCTAssertThrowsAsync<T>(_ body: @autoclosure () async throws -> T, _ message: String, file: StaticString = #filePath, line: UInt = #line) async {
  do {
    _ = try await body()
    XCTFail("expected an error: \(message)", file: file, line: line)
  } catch {}
}

/// The clip length in a bridge reply, nil when the reply has none.
private func duration(_ reply: Any) -> Double? {
  (reply as? [String: Any])?["duration"] as? Double
}

/// Holds a fake store call until the test opens it, and tells the test when the call has arrived.
@MainActor private final class Gate {
  private var isOpen = false
  private(set) var hasArrived = false
  private var waiting: [CheckedContinuation<Void, Never>] = [], watching: CheckedContinuation<Void, Never>?

  func pass() async {
    hasArrived = true
    watching?.resume()
    watching = nil
    if !isOpen { await withCheckedContinuation { waiting.append($0) } }
  }

  func arrived() async {
    if !hasArrived { await withCheckedContinuation { watching = $0 } }
  }

  func open() {
    isOpen = true
    for continuation in waiting { continuation.resume() }
    waiting = []
  }
}
