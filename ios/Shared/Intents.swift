import AppIntents

// Compiled into the app and the widget. AudioPlaybackIntent makes the system run perform() in the app
// process, launching it in the background when needed, so playback continues after the widget returns.

struct PlayPadIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play Sound"
  static let description = IntentDescription("Plays a sound shown on the Klangdeck widget.")
  static let supportedModes: IntentModes = .background
  /// The parameter is an internal sound id, so the intent is not offered in Shortcuts.
  static let isDiscoverable = false

  /// The id of the sound the widget showed, not a pad number: a board changed since then never swaps in another sound.
  @Parameter(title: "Sound")
  var sound: String

  init() {}
  init(sound: String) {
    self.sound = sound
  }

  @MainActor func perform() async throws -> some IntentResult {
    // Returns as soon as the clip starts; it keeps playing in the app's audio session.
    do {
      try await PadAudio.shared.start(sound: sound)
    } catch is PadAudio.Missing {
      throw KlangdeckError.noSound // the widget never uploads; a sound that is gone stays silent
    }
    return .result()
  }
}

struct StopSoundsIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Stop All Sounds"
  static let description = IntentDescription("Stops every Klangdeck sound.")
  static let supportedModes: IntentModes = .background

  @MainActor func perform() async throws -> some IntentResult {
    PadAudio.shared.stopAll()
    PadAudio.shared.stopWeb?()
    return .result()
  }
}
