import SwiftUI
import UniformTypeIdentifiers
import WebKit
import WidgetKit

@main
struct KlangdeckApp: App {
  init() {
    try? PadAudio.configureSession()
  }

  var body: some Scene {
    WindowGroup {
      BoardView()
    }
  }
}

/// The TypeScript board, served from the app bundle at klangdeck://app/.
struct BoardView: View {
  @State private var picker = FilePicker()
  @State private var page: WebPage?
  @State private var loadError: String?
  @State private var attempt = 0
  /// The board has loaded, so its Settings event has a listener.
  @State private var ready = false

  var body: some View {
    if let page {
      board(page)
    } else {
      Color(.systemGroupedBackground)
        .ignoresSafeArea()
        .onAppear { page = BoardView.makePage(picker: picker) }
    }
  }

  private func board(_ page: WebPage) -> some View {
    WebView(page)
      .webViewContentBackground(.hidden)
      .webViewMagnificationGestures(.disabled)
      .webViewLinkPreviews(.disabled)
      .webViewBackForwardNavigationGestures(.disabled)
      .background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: .all)
      .overlay {
        if let loadError {
          ContentUnavailableView {
            Label("klangdeck could not open", systemImage: "exclamationmark.triangle")
          } description: {
            Text(loadError)
          } actions: {
            Button("Try Again") {
              self.loadError = nil
              attempt += 1
            }
            .buttonStyle(.borderedProminent)
          }
          .background(Color(.systemGroupedBackground))
        }
      }
      .safeAreaBar(edge: .top) { toolbar(page) }
      .task(id: attempt) { await load(page) }
      #if DEBUG
      .overlay(alignment: .bottom) { QAProbe(page: page) }
      #endif
      .fileImporter(isPresented: $picker.isPresented, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
        Task { await picker.finish(try? result.get().first) }
      } onCancellation: {
        Task { await picker.finish(nil) }
      }
      .alert("Sound not imported", isPresented: Binding { picker.rejection != nil } set: { if !$0 { picker.rejection = nil } }) {
        Button("OK") {}
      } message: {
        Text(picker.rejection ?? "")
      }
  }

  /// Native Liquid Glass controls replace the board's web tools on iPhone and iPad.
  private func toolbar(_ page: WebPage) -> some View {
    HStack(spacing: 12) {
      Spacer()
      // Same path as the widget's Stop: native player first, then the board's Web Audio and keys.
      Button("Stop all sounds", systemImage: "stop.fill") {
        Task { _ = try? await StopSoundsIntent().perform() }
      }
      Button("Settings", systemImage: "gearshape") {
        Task { _ = try? await page.callJavaScript("window.dispatchEvent(new Event('klangdeck:settings'))") }
      }
      .disabled(!ready)
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.glass)
    .buttonBorderShape(.circle)
    .controlSize(.extraLarge)
    .padding(.horizontal)
  }

  private func load(_ page: WebPage) async {
    PadAudio.shared.stopWeb = { [page] in
      Task { _ = try? await page.callJavaScript("window.dispatchEvent(new Event('klangdeck:stop'))") }
    }
    let error = await Self.keepLoaded(
      load: { for try await _ in page.load(BoardView.home) {} },
      loaded: { ready = true },
      watch: { for try await _ in page.navigations {} }
    )
    if let error { loadError = error.localizedDescription }
  }

  /// Reloads when a navigation fails, for example after iOS ends the web content process under memory pressure
  /// (WebKit ends the navigation streams then). Every failure in one attempt counts, also after a successful load,
  /// so a page that keeps crashing stops at the error screen; Try Again starts a new attempt with a fresh budget.
  /// Returns the third failure, or nil when the page ended normally or the task was cancelled.
  static func keepLoaded(
    load: () async throws -> Void, loaded: () -> Void, watch: () async throws -> Void, retryDelay: Duration = .seconds(1)
  ) async -> Error? {
    var failures = 0
    while !Task.isCancelled {
      do {
        try await load()
        loaded()
        try await watch()
        return nil
      } catch {
        failures += 1
        if failures == 3 { return error }
        try? await Task.sleep(for: retryDelay)
      }
    }
    return nil
  }

  static let home = URL(string: "klangdeck://app/index.html")!

  static func makePage(picker: FilePicker) -> WebPage {
    var configuration = WebPage.Configuration()
    configuration.urlSchemeHandlers[URLScheme("klangdeck")!] = BundleScheme()
    configuration.userContentController.addScriptMessageHandler(Bridge(), contentWorld: .page, name: "klangdeck")
    let page = WebPage(configuration: configuration, navigationDecider: LocalOnly(), dialogPresenter: picker)
    #if DEBUG
    page.isInspectable = true
    #endif
    return page
  }
}

/// Answers the board's hidden file input with the system Files picker. WebPage cancels file prompts by default.
@MainActor @Observable final class FilePicker: WebPage.DialogPresenting {
  /// Same cap as the board's own import check; larger files are refused before anything is copied.
  nonisolated static let maxBytes = 25 * 1024 * 1024
  nonisolated static let staging = FileManager.default.temporaryDirectory.appending(path: "Import", directoryHint: .isDirectory)

  var isPresented = false
  /// Why the last pick was refused, shown to the user.
  var rejection: String?
  @ObservationIgnored private var pending: CheckedContinuation<WebPage.FileInputPromptResult, Never>?

  func handleFileInputPrompt(parameters: WKOpenPanelParameters, initiatedBy frame: WebPage.FrameInfo) async -> WebPage.FileInputPromptResult {
    pending?.resume(returning: .cancel)
    return await withCheckedContinuation { continuation in
      pending = continuation
      isPresented = true
    }
  }

  func finish(_ url: URL?) async {
    guard let continuation = pending else { return }
    pending = nil
    guard let url else { return continuation.resume(returning: .cancel) }
    do {
      continuation.resume(returning: .selected([try await Self.stage(url)]))
    } catch {
      rejection = (error as? CocoaError)?.code == .fileReadTooLarge
        ? "This sound is larger than 25 MB. Please choose a smaller file."
        : "This file could not be opened. Please choose another sound."
      continuation.resume(returning: .cancel)
    }
  }

  /// Copies the pick off the main actor so WebKit can read it after the security-scoped grant ends.
  /// Each pick gets its own folder, so overlapping picks never touch each other's copy. Folders older than
  /// ten minutes are swept: WebKit reads a pick right after selection, and tmp is bounded by that age.
  @concurrent nonisolated static func stage(_ url: URL, in staging: URL = staging, now: Date = .now) async throws -> URL {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
    let files = FileManager.default
    for old in (try? files.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
      let created = (try? old.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
      if now.timeIntervalSince(created) > 600 { try? files.removeItem(at: old) }
    }
    let folder = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    let copy = folder.appending(path: url.lastPathComponent)
    try files.copyItem(at: url, to: copy)
    return copy
  }
}

#if DEBUG
/// UI tests read the board's and the widget player's state from this nearly invisible label. Debug builds only;
/// always on there because the system launches the app for widget presses without test arguments.
struct QAProbe: View {
  let page: WebPage
  @State private var state = ""

  var body: some View {
    Text(state)
      .font(.system(size: 1))
      .opacity(0.02)
      .accessibilityIdentifier("qa-probe")
      .accessibilityLabel(state)
      .task {
        while !Task.isCancelled {
          let script = "const d = window.__soundboardDiagnostics?.(); return d ? JSON.stringify({ audio: d.audioState, active: d.activeSounds, native: d.native.status, art: d.native.art, frames: d.frames, animating: d.animating, hidden: d.hidden, gl: d.gl, error: d.lastError }) : ''"
          let web = (try? await page.callJavaScript(script) as? String) ?? ""
          let audio = PadAudio.shared
          state = "\(web) plays=\(audio.plays) playing=\(audio.playingCount) stops=\(audio.stops) stopped=\(audio.stopped) last=\(audio.last)"
          try? await Task.sleep(for: .milliseconds(300))
        }
      }
  }
}
#endif

/// Only the bundled board may load. Links and remote pages are refused.
struct LocalOnly: WebPage.NavigationDeciding {
  func decidePolicy(for action: WebPage.NavigationAction, preferences: inout WebPage.NavigationPreferences) async -> WKNavigationActionPolicy {
    BoardView.isLocal(action.request.url) ? .allow : .cancel
  }
}

extension BoardView {
  nonisolated static func isLocal(_ url: URL?) -> Bool {
    url?.scheme == "klangdeck" && url?.host() == "app"
  }
}

/// Serves files from the bundled "Web" folder and nothing outside it.
struct BundleScheme: URLSchemeHandler {
  func reply(for request: URLRequest) -> AsyncThrowingStream<URLSchemeTaskResult, any Error> {
    AsyncThrowingStream { continuation in
      do {
        guard let url = request.url, BoardView.isLocal(url), let resources = Bundle.main.resourceURL else { throw URLError(.badURL) }
        let base = resources.appending(path: "Web", directoryHint: .isDirectory).standardizedFileURL
        let file = base.appending(path: String(url.path(percentEncoded: false).dropFirst())).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/") else { throw URLError(.noPermissionsToReadFile) }
        let data = try Data(contentsOf: file)
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        continuation.yield(.response(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)))
        continuation.yield(.data(data))
        continuation.finish()
      } catch {
        continuation.finish(throwing: error)
      }
    }
  }
}

/// Receives board snapshots, assets, play and stop requests from the bundled board only.
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    let origin = message.frameInfo.securityOrigin
    guard message.frameInfo.isMainFrame, origin.protocol == "klangdeck", origin.host == "app", let json = message.body as? String else {
      return (nil, "Rejected")
    }
    do {
      return (try await Self.reply(to: json), nil)
    } catch {
      return (nil, error.localizedDescription)
    }
  }

  /// Answers one board message. `receive` is the store, replaceable in tests.
  @MainActor static func reply(
    to json: String,
    audio: PadAudio = .shared,
    receive: @MainActor (String) async throws -> BridgeOutcome = { try await SharedStore.shared.receive($0) }
  ) async throws -> Any {
    // The board's own Stop (Escape, bank switch, Settings) skips the store's queue like the toolbar and widget Stop,
    // so a tap the board sends after it is never cancelled by it while a large upload holds the queue.
    if isStop(json) {
      audio.stopAll()
      return ["ok": true]
    }
    // Read before the store's queue: a Stop while a large upload holds it must cancel this press too.
    let generation = audio.generation
    switch try await receive(json) {
    case .missing(let keys): return ["missing": keys]
    case .saved: return ["ok": true]
    case .unplayable: return ["unplayable": true]
    case .committed:
      WidgetCenter.shared.reloadAllTimelines()
      return ["ok": true]
    case .stop:
      audio.stopAll()
      return ["ok": true]
    case .play(let id, let ticket):
      do {
        return ["duration": try await audio.start(sound: id, ticket: ticket, generationAtRequest: generation)]
      } catch let missing as PadAudio.Missing {
        // Not uploaded yet (first launch, fresh import): the board sends the file and asks again with this ticket.
        return ["missing": ["sound:\(id)"], "ticket": ["generation": missing.ticket.generation, "press": missing.ticket.press]]
      }
    }
  }

  private struct Kind: Decodable { let type: String }
  nonisolated static func isStop(_ json: String) -> Bool {
    json.utf8.count <= 64 && (try? JSONDecoder().decode(Kind.self, from: Data(json.utf8)))?.type == "stop"
  }
}
