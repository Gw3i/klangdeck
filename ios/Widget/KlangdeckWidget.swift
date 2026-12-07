import AppIntents
import SwiftUI
import WidgetKit

struct BoardEntry: TimelineEntry {
  let date: Date
  let board: BoardSnapshot?
}

/// The app reloads timelines after each committed board, so one entry with no refresh schedule is enough.
struct BoardProvider: TimelineProvider {
  func placeholder(in context: Context) -> BoardEntry {
    BoardEntry(date: .now, board: BoardSnapshot(bank: "My sounds", pads: Array(repeating: PadSnapshot(name: "", icon: "Music", sound: nil), count: BoardSnapshot.padCount)))
  }

  func getSnapshot(in context: Context, completion: @escaping (BoardEntry) -> Void) {
    completion(BoardEntry(date: .now, board: SharedStore.shared.board()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<BoardEntry>) -> Void) {
    completion(Timeline(entries: [BoardEntry(date: .now, board: SharedStore.shared.board())], policy: .never))
  }
}

struct BoardWidgetView: View {
  @Environment(\.widgetFamily) private var family
  @Environment(\.widgetRenderingMode) private var renderingMode
  let entry: BoardEntry

  private var columns: Int { family == .systemSmall ? 2 : 4 }
  private var count: Int {
    switch family {
    case .systemSmall: 4
    case .systemMedium: 8
    default: BoardSnapshot.padCount
    }
  }

  var body: some View {
    if let board = entry.board {
      GeometryReader { geometry in
        let side = min(geometry.size.width, geometry.size.height)
        content(board, side: side)
          // ponytail: the plate's place in the shell art, as parts of the widget's short side (the front edge is thicker).
          // Measured from the rendered shell; re-measure if the shell geometry in src/scene.ts changes.
          .padding(.top, side * 0.06)
          .padding(.horizontal, side * 0.07)
          .padding(.bottom, side * 0.1)
          // On the system glass (Clear, Tinted) a faint milky rim and plate, tinted by alpha like the keys.
          .background { if renderingMode != .fullColor, let shell = art("shell")?.cgImage { ShellImage(shell: shell).luminanceToAlpha().opacity(0.3) } }
      }
    } else {
      VStack(spacing: 6) {
        Image(systemName: "square.grid.4x3.fill")
          .font(.title2)
          .foregroundStyle(.tint)
          .widgetAccentable()
        Text("Open Klangdeck once to show your sounds here.")
          .font(.caption)
          .multilineTextAlignment(.center)
          .foregroundStyle(.secondary)
      }
      .padding()
    }
  }

  private func content(_ board: BoardSnapshot, side: CGFloat) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        Text(board.bank)
          .font(.caption.weight(.semibold))
          .foregroundStyle(renderingMode == .fullColor ? AnyShapeStyle(Color(red: 0.33, green: 0.37, blue: 0.42)) : AnyShapeStyle(.secondary))
          .lineLimit(1)
          .padding(.leading, side * 0.1) // clear of the corner screw
        Spacer(minLength: 0)
        Button(intent: StopSoundsIntent()) {
          Image(systemName: "stop.fill")
            .font(.footnote)
            .foregroundStyle(renderingMode == .fullColor ? AnyShapeStyle(Color(red: 0.35, green: 0.4, blue: 0.46)) : AnyShapeStyle(.primary))
            .widgetAccentable()
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop all sounds")
        // Far enough in that the whole 44 pt target stays inside the system's rounded corner on small and medium too.
        .padding(.trailing, side * 0.08)
      }
      .frame(height: 44) // the Stop target's full height, so it never reaches past the widget's top edge
      // Keys stay clear of the corner screws and keep the board's pitch: equal, tight gaps at every size.
      GeometryReader { grid in
        let rows = count / columns
        let cell = min(grid.size.width / CGFloat(columns), grid.size.height / CGFloat(rows))
        let keyArt = art("key") // one decode per render, shared by every key
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
          ForEach(0..<rows, id: \.self) { row in
            GridRow {
              ForEach(0..<columns, id: \.self) { column in
                let slot = row * columns + column
                PadButton(slot: slot, pad: board.pads[slot], cell: cell, keyArt: keyArt)
              }
            }
          }
        }
        .frame(width: grid.size.width, height: grid.size.height)
      }
      .padding(.horizontal, side * 0.05)
      .padding(.bottom, side * 0.06) // bottom keys end above the bottom screws
    }
  }
}

/// The board's own artwork, rendered by the app's 3D scene. Nil until the app has sent it.
private func art(_ name: String) -> UIImage? {
  image(SharedStore.shared.artURL(name))
}

private func image(_ url: URL?) -> UIImage? {
  url.flatMap { UIImage(contentsOfFile: $0.path) }
}

/// The milky shell art, edge to edge, so its lit outer rim (where the shell light's colour sits) stays visible.
/// Cap insets keep the corners and screws round at every widget size; only the middle stretches.
struct ShellImage: View {
  let shell: CGImage

  var body: some View {
    GeometryReader { geometry in
      let side = min(geometry.size.width, geometry.size.height)
      let image = UIImage(cgImage: shell, scale: CGFloat(min(shell.width, shell.height)) / side, orientation: .up)
      let inset = min(image.size.width, image.size.height) * 0.3
      Image(uiImage: image)
        .resizable(capInsets: EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset))
    }
  }
}

/// Full color: the rendered shell. Clear and Tinted remove the container background and draw the system's glass.
struct ShellBackground: View {
  @Environment(\.widgetRenderingMode) private var renderingMode

  var body: some View {
    if renderingMode == .fullColor, let shell = art("shell")?.cgImage {
      // The art's corners are rounder than the system's widget corner. A milky backing in the shell's own tone fills
      // the see-through wedges between them (black in dark mode otherwise); the system's clip shapes the outline.
      ZStack {
        Color(red: 0.87, green: 0.88, blue: 0.9)
        ShellImage(shell: shell)
      }
    } else {
      Color(.secondarySystemBackground)
    }
  }
}

/// One pad: the board's real keycap with the pad's icon centred on it. Names stay in the accessibility label.
struct PadButton: View {
  @Environment(\.widgetRenderingMode) private var renderingMode
  let slot: Int
  let pad: PadSnapshot
  /// The key's square cell: one board pitch, so the cap inside leaves the board's gap around it.
  let cell: CGFloat
  /// The board's rendered keycap, or nil until the app has sent it.
  let keyArt: UIImage?

  var body: some View {
    if let sound = pad.sound {
      // Carries the sound the widget shows, so a board changed since then never plays another sound.
      Button(intent: PlayPadIntent(sound: sound)) { key }
        .buttonStyle(.plain)
        .accessibilityLabel("Play \(pad.name.isEmpty ? "pad \(slot + 1)" : pad.name)")
    } else {
      // A press anywhere on a widget that is not a button opens the app, so empty keys are buttons that do nothing.
      Button(intent: EmptyPadIntent()) { key }
        .buttonStyle(.plain)
        .accessibilityLabel("Pad \(slot + 1), empty")
    }
  }

  private var key: some View {
    // ponytail: on the board a cap is 1/1.076 of the key pitch and fills 69 % of the rendered key image
    // (KEY_ART_SPAN 1.7 decal widths), so the image is 1.35 cells and its soft shadow overlaps the neighbours.
    let image = cell * 1.35
    return ZStack {
      if let art = keyArt {
        // Clear and Tinted tint everything by its alpha, so the cap's grey shading moves into the alpha and the keys stay
        // 3D on the glass; half see-through, so the system's white icons keep contrast. Not .widgetAccentedRenderingMode:
        // its .desaturated look stops the key's button from running (Apple forum thread 763804; reproduced here).
        Group {
          if renderingMode == .fullColor {
            Image(uiImage: art).resizable()
          } else {
            Image(uiImage: art).resizable().luminanceToAlpha().opacity(0.5)
          }
        }
        .frame(width: image, height: image)
      } else {
        RoundedRectangle(cornerRadius: cell * 0.2, style: .continuous)
          .fill(renderingMode == .fullColor ? AnyShapeStyle(Color.white) : AnyShapeStyle(.fill.secondary))
          .padding(cell * 0.05)
      }
      icon
        // The board draws icons at 40 % of the decal; the key image spans 1.7 decals.
        .frame(width: image * 0.4 / 1.7, height: image * 0.4 / 1.7)
        .opacity(pad.sound == nil ? 0.35 : 1) // empty keys keep their white cap; only the icon fades
    }
    .frame(width: cell, height: cell)
    .contentShape(Rectangle())
  }

  private var icon: some View {
    let file = image(SharedStore.shared.iconURL(pad.icon))
    return (file.map { Image(uiImage: $0).renderingMode(.template) } ?? Image(systemName: "music.note"))
      .resizable()
      .scaledToFit()
      .foregroundStyle(renderingMode == .fullColor ? AnyShapeStyle(Color(white: 0.1)) : AnyShapeStyle(.primary))
      .widgetAccentable()
  }
}

/// Runs in the widget for presses on empty keys, so they neither open the app nor play anything.
struct EmptyPadIntent: AppIntent {
  static let title: LocalizedStringResource = "Empty Pad"
  static let isDiscoverable = false

  func perform() async throws -> some IntentResult { .result() }
}

struct KlangdeckWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "KlangdeckBoard", provider: BoardProvider()) { entry in
      // The board is always light, like the app's pale acrylic shell.
      // Full color shows the board's rendered shell; Clear and Tinted remove it and the system draws its glass.
      BoardWidgetView(entry: entry)
        .containerBackground(for: .widget) { ShellBackground() }
    }
    .contentMarginsDisabled()
    .configurationDisplayName("Sound Pads")
    .description("Play your current sound bank. Small shows the first 4 pads, medium the first 8, large all 16.")
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
  }
}

@main
struct KlangdeckWidgets: WidgetBundle {
  var body: some Widget {
    KlangdeckWidget()
  }
}
