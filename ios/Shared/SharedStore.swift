import AVFoundation
import Foundation
import UIKit

/// The current sound bank as the widget sees it. Written by the app, read by the widget and the intents.
struct BoardSnapshot: Codable, Equatable, Sendable {
  static let padCount = 16
  var bank: String
  var pads: [PadSnapshot]
}

struct PadSnapshot: Codable, Equatable, Sendable {
  var name: String
  var icon: String
  /// Stable sound id; nil when the pad is empty or iOS cannot play its file.
  var sound: String?
}

enum KlangdeckError: LocalizedError, Equatable {
  case invalid(String)
  case unplayable
  case noSound
  case unavailable

  var errorDescription: String? {
    switch self {
    case .invalid(let reason): "Klangdeck rejected the request: \(reason)"
    case .unplayable: "iOS cannot play this sound file."
    case .noSound: "This pad has no sound. Add one in Klangdeck."
    case .unavailable: "Klangdeck storage is unavailable."
    }
  }
}

/// One message from the web board. The body is a JSON string so it is decoded with strict types and size caps.
struct BridgeMessage: Decodable, Sendable {
  var type: String
  var board: BoardSnapshot?
  /// Sound ids and icon names of every bank, kept on disk so switching banks does not upload them again.
  var keep: [String]?
  var kind: String?
  var id: String?
  var data: String?
  /// Sent back with a play request that waited for an upload.
  var ticket: PadAudio.Ticket?
}

enum BridgeOutcome: Equatable, Sendable {
  /// The board references assets that must be uploaded first ("sound:<id>" or "icon:<name>").
  case missing([String])
  case saved
  /// The sound is valid but iOS cannot play it natively; the board may send a WAV instead.
  case unplayable
  case committed
  case stop
  /// Play this stored sound with the native player (iPhone and iPad app taps), continuing `ticket` if set.
  case play(String, PadAudio.Ticket?)
}

/// Owns the App Group files. One actor, so commits and garbage collection never interleave.
actor SharedStore {
  /// Originals are capped at 25 MB by the web board; decoded WAV fallbacks at 32 MiB.
  static let maxSoundBytes = 32 * 1024 * 1024
  static let maxKeptSounds = 4096
  static let maxIconBytes = 256 * 1024
  /// The board's rendered shell and key images for the widget.
  static let artNames: Set<String> = ["shell", "key"]
  static let maxArtBytes = 2 * 1024 * 1024
  /// Base64 grows data by 4/3; the envelope adds a few hundred bytes.
  static let maxMessageBytes = maxSoundBytes / 3 * 4 + 64 * 1024

  static let shared = SharedStore(root: SharedStore.groupRoot)

  nonisolated let root: URL?

  init(root: URL?) {
    self.root = root
  }

  nonisolated static var groupRoot: URL? {
    guard let group = Bundle.main.object(forInfoDictionaryKey: "KlangdeckAppGroup") as? String else { return nil }
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appending(path: "Klangdeck", directoryHint: .isDirectory)
  }

  // MARK: Reading (widget and intents)

  nonisolated func board() -> BoardSnapshot? {
    guard let url = root?.appending(path: "board.json"), let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(BoardSnapshot.self, from: data)
  }

  nonisolated func iconURL(_ name: String) -> URL? {
    file("icon", name)
  }

  nonisolated func artURL(_ name: String) -> URL? {
    file("art", name)
  }

  /// The stored file of one sound. A sound that is gone fails; nothing else is played in its place.
  func soundData(id: String) throws -> Data {
    guard let url = file("sound", id), FileManager.default.fileExists(atPath: url.path) else { throw KlangdeckError.noSound }
    return try Data(contentsOf: url, options: .mappedIfSafe)
  }

  // MARK: Writing (app bridge)

  func receive(_ json: String) throws -> BridgeOutcome {
    guard json.utf8.count <= Self.maxMessageBytes else { throw KlangdeckError.invalid("message too large") }
    let message: BridgeMessage
    do {
      message = try JSONDecoder().decode(BridgeMessage.self, from: Data(json.utf8))
    } catch {
      throw KlangdeckError.invalid("malformed message")
    }
    switch message.type {
    case "stop":
      return .stop
    case "play":
      guard let id = message.id, Self.validID(id) else { throw KlangdeckError.invalid("bad sound id") }
      return .play(id, message.ticket)
    case "board":
      guard let board = message.board else { throw KlangdeckError.invalid("missing board") }
      return try commit(board, keep: message.keep ?? [])
    case "asset":
      guard let kind = message.kind, let id = message.id, let base64 = message.data, let data = Data(base64Encoded: base64) else {
        throw KlangdeckError.invalid("malformed asset")
      }
      do {
        try save(kind: kind, id: id, data: data)
      } catch KlangdeckError.unplayable {
        return .unplayable
      }
      // New artwork changes the widget at once; sounds and icons only count once a board is committed.
      return kind == "art" ? .committed : .saved
    default:
      throw KlangdeckError.invalid("unknown message")
    }
  }

  func save(kind: String, id: String, data: Data) throws {
    guard let url = file(kind, id) else { throw KlangdeckError.invalid("bad asset id") }
    switch kind {
    case "sound":
      guard !data.isEmpty, data.count <= Self.maxSoundBytes else { throw KlangdeckError.invalid("sound size") }
      // Only files iOS can play natively are kept; the web board still plays the rest itself.
      guard let player = try? AVAudioPlayer(data: data), player.prepareToPlay(), player.duration > 0 else { throw KlangdeckError.unplayable }
    case "icon":
      guard data.count <= Self.maxIconBytes, let image = UIImage(data: data), image.size.width <= 256, image.size.height <= 256 else {
        throw KlangdeckError.invalid("bad icon")
      }
    case "art":
      guard data.count <= Self.maxArtBytes, let image = UIImage(data: data), image.size.width <= 1024, image.size.height <= 1024 else {
        throw KlangdeckError.invalid("bad artwork")
      }
      // A capture from a hidden page or a lost WebGL context is fully transparent: keep the last good artwork.
      guard Self.hasVisiblePixel(image) else { throw KlangdeckError.invalid("blank artwork") }
    default:
      throw KlangdeckError.invalid("bad asset kind")
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }

  /// Writes board.json only when every referenced file exists, then deletes files that neither
  /// this board nor `keep` (files of the other banks) references.
  func commit(_ board: BoardSnapshot, keep: [String] = []) throws -> BridgeOutcome {
    guard let root else { throw KlangdeckError.unavailable }
    guard board.pads.count == BoardSnapshot.padCount, board.bank.count <= 64, keep.count <= Self.maxKeptSounds, keep.allSatisfy(Self.validID) else {
      throw KlangdeckError.invalid("bad board")
    }
    var wanted: [String: Set<String>] = ["sound": [], "icon": []]
    for pad in board.pads {
      guard pad.name.count <= 64, Self.validID(pad.icon), pad.sound.map(Self.validID) ?? true else { throw KlangdeckError.invalid("bad pad") }
      wanted["icon"]?.insert(pad.icon)
      if let sound = pad.sound { wanted["sound"]?.insert(sound) }
    }
    let missing = wanted.flatMap { kind, ids in
      ids.filter { id in file(kind, id).map { !FileManager.default.fileExists(atPath: $0.path) } ?? true }.map { "\(kind):\($0)" }
    }
    if !missing.isEmpty { return .missing(missing.sorted()) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try JSONEncoder().encode(board).write(to: root.appending(path: "board.json"), options: .atomic)
    for (kind, ids) in wanted {
      let ids = ids.union(keep)
      let folder = root.appending(path: "\(kind)s", directoryHint: .isDirectory)
      for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !ids.contains(url.deletingPathExtension().lastPathComponent) {
        try? FileManager.default.removeItem(at: url)
      }
    }
    return .committed
  }

  // MARK: Paths

  /// True when any pixel has an alpha above 8 of 255, the threshold the board uses to crop its artwork.
  nonisolated static func hasVisiblePixel(_ image: UIImage) -> Bool {
    guard let cg = image.cgImage, let context = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue), let data = context.data else {
      return false
    }
    context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    let alpha = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: context.bytesPerRow * cg.height)
    return alpha.contains { $0 > 8 }
  }

  /// IDs are Lucide names, UUIDs or "demo-N": letters, digits and dashes only, so no path can escape the folder.
  static func validID(_ id: String) -> Bool {
    (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
  }

  private nonisolated func file(_ kind: String, _ id: String) -> URL? {
    guard let root, Self.validID(id) else { return nil }
    switch kind {
    case "sound": return root.appending(path: "sounds/\(id).audio")
    case "icon": return root.appending(path: "icons/\(id).png")
    case "art" where Self.artNames.contains(id): return root.appending(path: "art/\(id).png")
    default: return nil
    }
  }
}
