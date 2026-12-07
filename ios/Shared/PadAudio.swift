import AVFoundation

/// Native playback for widget presses and app taps on iPhone and iPad. Players exist only while a clip plays.
/// Keyed by sound id, so pressing the same sound again restarts it and different sounds play together.
@MainActor final class PadAudio {
  static let shared = PadAudio()

  /// Set by the app so a widget Stop or an audio interruption also silences sounds the web board is playing.
  var stopWeb: (() -> Void)?
  /// Reads a sound file by id. Replaceable in tests.
  var read: @MainActor (String) async throws -> Data = { try await SharedStore.shared.soundData(id: $0) }
  private var players: [String: AVAudioPlayer] = [:]
  /// One cancellable task per playing sound drops the player when its clip ends.
  private var cleanups: [String: Task<Void, Never>] = [:]
  /// Latest press per sound, so a slow earlier read never replaces a newer press.
  private var presses: [String: Int] = [:]
  /// Bumped by Stop so a press whose file is still loading does not start afterwards.
  private(set) var generation = 0
  #if DEBUG
  /// Read by the Debug-only UI test probe: clips started, Stop calls, clips cut off by Stop and the last sound, since launch.
  private(set) var plays = 0, stops = 0, stopped = 0, last = ""
  #endif

  /// One press of one sound. Stop (generation) or a newer press of the same sound makes it obsolete.
  struct Ticket: Codable, Equatable, Sendable {
    var generation: Int
    var press: Int
  }

  /// The sound's file is not stored yet. The app uploads it and calls `start` again with this ticket,
  /// so a Stop or newer press during the upload still cancels this press.
  struct Missing: Error {
    let ticket: Ticket
  }

  init() {
    NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
      MainActor.assumeIsolated {
        // A call or alarm ends every sound, and the board hears of it like a widget Stop. The end of it restarts nothing.
        if began {
          self?.stopAll()
          self?.stopWeb?()
        }
      }
    }
  }

  static func configureSession() throws {
    // Plays with the silent switch on and mixes with other audio instead of pausing it.
    try AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
  }

  var playingCount: Int { players.count }
  var cleanupCount: Int { cleanups.count }

  /// Returns the clip length in seconds once it is playing, or 0 when Stop or a newer press of the same sound came first.
  /// A retry passes the ticket from `Missing` and keeps it: it never counts as a new press.
  /// `generationAtRequest` is `generation` when the request arrived; a new press asked for before a Stop never starts.
  /// The player is dropped when it finishes, is replaced or is stopped.
  @discardableResult func start(sound: String, ticket: Ticket? = nil, generationAtRequest: Int? = nil) async throws -> Double {
    if ticket == nil, let generationAtRequest, generationAtRequest != generation { return 0 }
    let ticket = ticket ?? newPress(sound)
    let current = { self.generation == ticket.generation && self.presses[sound] == ticket.press }
    guard current() else { return 0 }
    let data: Data
    do {
      data = try await read(sound)
    } catch KlangdeckError.noSound {
      guard current() else { return 0 }
      throw Missing(ticket: ticket)
    }
    guard current() else { return 0 }
    let player = try AVAudioPlayer(data: data)
    try Self.configureSession()
    // ponytail: the session stays active after the last clip; mixWithOthers means it never blocks other audio.
    try AVAudioSession.sharedInstance().setActive(true)
    release(sound)
    guard player.play() else { throw KlangdeckError.noSound }
    players[sound] = player
    let duration = player.duration
    cleanups[sound] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(duration + 0.25))
      if !Task.isCancelled { self?.release(sound) }
    }
    #if DEBUG
    plays += 1
    last = sound
    #endif
    return duration
  }

  private func newPress(_ sound: String) -> Ticket {
    presses[sound, default: 0] += 1
    return Ticket(generation: generation, press: presses[sound]!)
  }

  func stopAll() {
    generation += 1
    #if DEBUG
    stops += 1
    stopped += players.count
    #endif
    for sound in Array(players.keys) { release(sound) }
  }

  private func release(_ sound: String) {
    players.removeValue(forKey: sound)?.stop()
    cleanups.removeValue(forKey: sound)?.cancel()
  }
}
