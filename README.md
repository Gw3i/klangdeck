# Klangdeck

A local 3D soundboard for Apple Silicon Macs, iPhone and iPad. Sixteen keys per bank, your own audio files and customizable icons. The global shortcut and the Google Meet connection exist only on the Mac. On iPhone and iPad, a Home Screen widget plays the current bank's sounds without opening the app; see [iPhone and iPad](#iphone-and-ipad).

![Klangdeck with 16 white keys and a milky illuminated shell](docs/preview.png)

## Use the Mac app

1. Open `Klangdeck.app`. You can move it to Applications.
2. Drop an audio file onto a key. Empty keys open the file picker. Choose an icon afterward or keep the assigned icon.
3. Play sounds with your mouse or keyboard. New banks use Q W E R / A S D F / Y X C V / 1 2 3 4. Existing banks keep their sounds and key bindings.
4. Open Settings to choose or add a bank, import sounds, change key bindings, or pick icons. The full Lucide catalog works offline, with scrolling and search.
5. Press ⌘⇧Space to show or hide Klangdeck. Escape stops all sounds. ⌘Q quits.

Klangdeck must be running for the global shortcut to work. Sound keys work when its window has focus. If another app already uses the shortcut, open Klangdeck from the Dock.

The Dock and menu bar show the name in lowercase, as klangdeck. Imported audio and settings stay in `~/Library/Application Support/Klangdeck`, with a capital K, the same folder earlier versions used, so updating keeps your sounds. The app copies imported audio into its database, so you can move the original files afterward. Klangdeck has no cloud upload. The optional Chrome extension mixes sounds locally into a Google Meet call; other video-call apps are not supported.

## Google Meet in Chrome

1. Open Settings in Klangdeck and expand Google Meet.
2. Click Prepare extension. This creates a persistent extension folder and registers only the local Chrome connection `local.klangdeck.meet`.
3. Open `chrome://extensions` in Chrome, enable Developer mode, and use Load unpacked to select the Klangdeck extension folder.
4. Reload any Meet tabs that were already open. Keep your usual microphone selected; your voice and Klangdeck sounds are mixed locally.

Klangdeck must be running to send new sounds. Your microphone continues working without it. Meet's mute control also mutes soundboard audio. Multiple simultaneous Meet calls block sound transmission. Local playback on your Mac stays active. Headphones help prevent acoustic feedback. If Meet suppresses effects, check its noise cancellation setting.

After moving or updating the app, renew the setup if needed and reload the extension in Chrome. Klangdeck does not install extensions automatically, change Chrome settings, or need a virtual audio driver. Imported clips remain in the local database; the extension receives only clips being played, never a copy of your microphone recording.

Automated checks use a local WebRTC loop and a simulated microphone. After setup, verify that another participant can hear your sounds in a real Meet call. A live Meet call has not been claimed as an automated test result.

## Shell lighting

The rounded shell has two layers of milky glass and recessed hexagonal screws. Ocean-blue light moves slowly from right to left, with a subtle reflection on the plate and white keys.

In Settings, open Shell lighting to choose a color or reset it to Ocean blue. Color fill controls how much of the shell is colored: 0% switches the colored light and reflection off; 100% fills almost the whole shell while leaving a narrow moving gap. New and existing installations without a saved fill value start at 50%.

Color, fill, and motion are saved automatically and restored at launch. Turn off Move light slowly to freeze the lighting. Reduce Motion in macOS also freezes it. Hiding Klangdeck stops rendering; 0% fill stops the continuous lighting animation while key presses still animate.

## Development

Use Node.js 24 or newer. Run `npm ci`, then `npm start`. `npm run dev` starts a browser preview; the global shortcut works only in the Mac app.

All maintained code is TypeScript, including CommonJS `.cts` sources for Electron. Strict checks reject unused variables and parameters. `npm run typecheck` checks four projects, one per runtime:

| Folder | Runs in | Built by | Output |
| --- | --- | --- | --- |
| `src/` | the app window | Vite | `dist/` |
| `electron/` | Electron main process, sandboxed preload, Chrome native host | `tsc` | `build/electron/*.cjs` |
| `extension/` | Chrome (service worker, content scripts, popup) | `scripts/build-browser.ts` with Vite | `build/extension/` (one classic script per file, plus `manifest.json` and `popup.html`) |
| `tests/*.test.ts`, `scripts/` | Node.js, which strips the types itself | none | none |
| `tests/meet-audio-fixture.ts`, `tests/meet-audio-runner.cts` | hidden Electron window for `npm run test:audio` | the fixture like the extension, the runner with `tsc` | `build/tests/` |

`shared/contracts.ts` holds the types the main process, preload and window share. `npm run build` typechecks and builds everything. `dist/` and `build/` are generated and not committed.

`npm test` builds first, then tests the built Electron and extension files, the same ones the app ships. It checks data migration, icon search, native validation, and how the board syncs pads and sounds to the iPhone app, without changing user data. `npm run test:audio` runs the isolated WebRTC loopback check with a simulated microphone in a hidden Electron window.

`npm run package` creates a local arm64 `Klangdeck.app` in the output folder and replaces any earlier copy there. macOS shows it as klangdeck, and the bundle ID stays `local.klangdeck.soundboard`. The Mac app needs no Xcode project. The local app is not Developer ID signed or Apple notarized; public distribution is not configured. `node scripts/build-icon.ts` rebuilds `assets/icon.icns` from `assets/icon.png` with the macOS `sips` and `iconutil` tools.

## iPhone and iPad

The `ios/` folder holds a small SwiftUI app for iOS and iPadOS 26 or newer. It builds with Xcode 26.2 and the iOS 26.2 SDK, and runs on iOS 27 devices as well. It shows the same 3D board from `src/`, bundled inside the app. Stop and Settings sit above the board as native Liquid Glass buttons, because iPhone and iPad have no Escape key. Imports larger than 25 MB are refused with a message.

A Home Screen widget plays the pads of the current bank: small shows pads 1 to 4, medium 1 to 8, large all 16, each with a Stop button. The app renders the shell and a key with its 3D scene and hands the widget these still images. The widget adds the pad icons and native buttons, and it cannot animate in 3D. In the default style the widget shows the board with its milky shell and the shell light's colour on its outer rim, frozen when the picture was taken. A milky backing fills the system's rounded corners around the shell. The shell is opaque there, since only the system can draw real glass. In the Clear and Tinted Home Screen styles the system draws its own glass. The keys keep their 3D shading on it, with a faint milky rim around them. The system removes colour in these styles, so the shell light does not show there. Changing the shell light refreshes the widget a moment later. VoiceOver reads each sound name. Tapping a pad plays it in the background without opening the app. Empty keys do nothing. After an app update, open the app once so the widget redraws with the new version. Like every widget button, it asks you to unlock first when the device is locked.

App taps and widget presses use the same native player and the same stored file. Web Audio on iPhone follows the silent switch, so the app uses it only for a file iOS cannot play natively, and says so. A widget pad plays the sound it shows; if that sound was removed meanwhile, the press does nothing instead of playing another sound.

The board stays the source of truth. After each change it sends the app a short list of the current pads. The app asks only for files it does not have yet, keeps them in its App Group folder, and refreshes the widget. If iOS cannot play an imported file natively, the board sends a decoded WAV instead (up to 32 MiB). Sounds longer than that play in the app only, and the board says so. Files stay on the device. The Google Meet connection and the global shortcut exist only on the Mac.

You need Xcode 26.2. Build commands:

| Command | What it does |
| --- | --- |
| `npm run ios:web` | Typechecks and builds the board into `ios/Web/` (ignored by git) |
| `npm run ios:sim` | Builds the app and widget for the simulator into `build/ios/` |
| `npm run ios:test` | Runs the Swift unit tests and the UI tests on an iPhone 17 simulator |
| `npm run ios:device -- CODE_SIGNING_ALLOWED=NO` | Builds an unsigned Release app for devices; it cannot be installed as is |
| `npm run ios:device -- -allowProvisioningUpdates` | Builds a signed app with the team and App Group set in `ios/project.yml` |

The UI tests drive the real app: all 16 pads on screen in portrait and landscape, the first touch after launch playing a demo pad natively, the Stop button cutting off a playing sound, renaming in Settings and relaunching, importing through the Files picker and playing the new sound at once, and adding the large widget to the Home Screen. A Settings test keeps an unsaved name through the Settings button, the icon picker and a cancelled Files picker, and checks that every icon in the picker is a tap target of at least 44 points. On the Home Screen the widget tests play a pad with the app closed, stop it from the widget, stop a sound the app started, and capture every size. In the Default, Clear and Tinted styles they press the same pad and check that the native player started it once and that Stop cut it off. The import test needs a sound named `klangdeck-qa.wav`, several seconds long, in the simulator's On My iPhone folder. It first removes earlier `klangdeck-qa` imports in Settings, so every run imports into the same free pad. The Stop and widget tests play the imported copy, so run the whole suite in order. `testTwoNewImportsKeepPlayingFromTheWidget` imports two more sounds and plays them from the widget, warm and after a cold start; it needs `qa-seq-short.wav` (about 2.5 s) and `qa-seq-long.wav` (about 25 s) in the same folder:

```sh
G=$(xcrun simctl get_app_container <simulator id> com.apple.DocumentsApp groups | awk '/LocalStorage/{print $2}')
mkdir -p "$G/File Provider Storage" && cp klangdeck-qa.wav "$G/File Provider Storage/"
```

Three lighting probes (`testLightingProbe…` in `WidgetUITests`) save Ocean blue at 100 % and 0 % fill and a coral light at 100 %, then capture the app and the widget in Default and Clear. They add the widget themselves if it is missing, and the last one run leaves its lighting saved. `PhysicalDiagnosticUITests` is meant for a real device with the widget already on the Home Screen. The Klangdeck scheme and `npm run ios:test` skip it. The KlangdeckDiagnostics scheme contains only these tests; pick one with `-only-testing:KlangdeckUITests/PhysicalDiagnosticUITests/<test>`.

Debug builds show a nearly invisible label with the board's audio state, the widget sync state and the native player's play and stop counts for the UI tests. Release builds leave it out. Simulator tests prove which sound the native player started and stopped, not that a speaker made a sound.

To install on your own iPhone, open `ios/Klangdeck.xcodeproj`, choose your team for both targets, and enable the same registered App Group under Signing & Capabilities for Klangdeck and KlangdeckWidget. With the default bundle ID, check `group.app.klangdeck.Klangdeck` for both targets. Automatic signing must obtain profiles containing that group before you can run on a device. The project signs with team 6D4YX9Z88A and the App Group `group.app.klangdeck.Klangdeck`. To use your own team, change `DEVELOPMENT_TEAM` for both targets in `ios/project.yml`, and change `APP_ID` if the bundle ID is taken. The App Group does not follow `APP_ID`: register a group for your team, then put its exact identifier in `APP_GROUP`. After editing `ios/project.yml`, run `xcodegen` in `ios/` to regenerate the project.

## Design and licenses

The key shape is based on Wawa's keyboard-configurator. The source file and bundled attribution identify the original geometry and its license. Klangdeck synthesizes its demo sounds and does not include third-party audio recordings.

The pale keys display Lucide icons and a small keyboard shortcut. Sound names remain available in Settings and accessible labels. The app includes the full Lucide license and its Feather/MIT notices.
