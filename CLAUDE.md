# Dictascade

A minimal SuperWhisper clone. Records speech and transcribes it locally.

## Repository Structure

```
.
├── macos/          # macOS menu bar app (WhisperKit + FluidAudio)
│   ├── Dictascade/ # Source code
│   ├── project.yml # XcodeGen spec
│   └── ExportOptions.plist
├── ios/            # iOS app (FluidAudio/Parakeet Ultra or TDT v3)
│   ├── Dictascade/ # Source code
│   └── project.yml # XcodeGen spec
├── scripts/        # Build & notarize scripts
├── assets-raw/     # Source assets (icons, etc.)
├── IOS.md          # iOS app specification
└── CLAUDE.md       # This file
```

## macOS App

### Build & Run

```bash
cd macos

# Regenerate Xcode project after adding/removing files
xcodegen generate

# Build
xcodebuild -project Dictascade.xcodeproj -scheme Dictascade -destination 'platform=macOS' build

# The built app is at:
# ~/Library/Developer/Xcode/DerivedData/Dictascade-*/Build/Products/Debug/Dictascade.app
```

**Important:** Do not rebuild between accessibility permission grants — each rebuild changes the ad-hoc code signature, invalidating macOS accessibility trust. Relaunch without rebuilding when testing.

### Architecture

#### Entry Point
- `DictascadeApp.swift` — SwiftUI `@main` app. `MenuBarExtra` for the tray icon/menu. `AppDelegate` handles shortcut registration and floating panel lifecycle.
- `AppState.swift` — `@MainActor` singleton (`AppState.shared`). Drives recording through `AudioRecorder`, delegates transcription to `ModelManager`. All state flows through here.

#### Recording & Transcription Flow
1. Global shortcut (default: **Option+Space**) toggles recording via `AppState.toggleRecording()`
2. `AudioRecorder` (`Services/AudioRecorder.swift`) captures with `AVCaptureSession` + `AVCaptureAudioDataOutput`, which delivers 16kHz mono Float32 directly — unified pipeline for both engines. The input device comes from the microphone priority list (Settings → Microphone; first connected entry wins, "Auto" = system default, always last); a device that disconnects mid-recording is replaced in the running session by the next entry, a newly connected higher-priority device is used from the next recording
3. Model preloading begins in the background when recording starts (via `ModelManager.preload()`)
4. If the user changes modes mid-recording, the previous model load is cancelled and the new one starts
5. On stop, `AppState` awaits model load completion, then passes accumulated `[Float]` samples to the loaded engine
6. Result is inserted at the cursor via `PasteService`: clipboard + CGEvent Cmd+V, or Unicode typing (`KeyboardTyper`) for Chromium 155–156 browsers and apps set to "Type", or layout key codes (`KeyLayoutMap`) for apps set to "Type Keys" (see docs/automatic-paste.md)
7. Model is unloaded from RAM after transcription (Whisper is held first, 60 s by default, see below)
8. Transcription is saved to history
9. Settings → History → Delete History After (`HistoryRetention`, `historyRetention`: 10 min … 30 days, Never (default)) deletes entries older than the period, with their audio (`AppState.applyHistoryRetention`): at launch, after every `saveHistory`, when the setting changes (asks first if entries would go at once), after wake, and by a timer set for the next entry to expire. Counts from `Transcription.date` (saved after the transcription). The pure planner is unit-tested (`HistoryRetentionTests`); the same file is copied to the iOS app.

#### Model Management
- Models are **not auto-downloaded** at launch. The user downloads models explicitly from Settings.
- If no models are downloaded on first launch, Settings opens automatically.
- Each mode specifies which transcription engine to use (per-mode selection).
- Models are loaded on demand. Parakeet stays loaded; Whisper is held after a transcription, a discarded recording or a mode switch (dictation sessions reuse the warm model), then released, or earlier under memory pressure. The hold is Settings → Whisper gear → Keep in Memory (`WhisperHoldDuration`, `whisperHoldDuration`: 1 minute (default), 15 minutes, 1 hour, Always).
- `ModelManager` (`Services/ModelManager.swift`) abstracts both engines behind a common preload/transcribe/unload lifecycle.

#### Key Files
```
macos/Dictascade/
├── App/
│   ├── DictascadeApp.swift       # App entry, MenuBarExtra, AppDelegate
│   ├── AppState.swift            # Central state, recording lifecycle, mode management
│   └── AppIntents.swift          # Apple Shortcuts (Start Recording, Transcribe File)
├── UI/
│   ├── FloatingPanel.swift       # NSPanel (non-activating, won't steal focus)
│   ├── PanelPlacement.swift      # Overlay position: proportional top-center anchor, saved only after a drag
│   ├── RecordingOverlay.swift    # Pill-shaped recording/transcribing indicator
│   ├── MiniRecordingOverlay.swift # Compact overlay style (Settings → Recording Overlay: Full/Mini)
│   ├── MainWindowView.swift      # Tab-based window (History + Settings)
│   ├── HistoryView.swift         # Past transcriptions list (click to copy)
│   ├── SettingsView.swift        # Model downloads, shortcut, modes, API keys
│   └── MicrophoneSettingsSection.swift # Microphone priority list
├── Services/
│   ├── ModelManager.swift        # Multi-engine abstraction (WhisperKit + FluidAudio)
│   ├── CompiledModelCache.swift  # Backup/restore of Core ML's compiled-model cache (pure, unit-tested)
│   ├── CompiledModelCacheGuard.swift # Runs it for the app's cache around model loads; prefetches compiled Whisper encoder
│   ├── LLMService.swift          # OpenAI/Groq post-processing
│   ├── PasteService.swift        # Clipboard + CGEvent Cmd+V
│   ├── KeyboardTyper.swift       # Unicode / key-code typing fallback (no clipboard)
│   ├── KeyLayoutMap.swift        # Character → key + Shift/Option in the current layout
│   ├── ChromiumEngineDetector.swift # Detects Chromium 155–156 (drops synthetic pastes)
│   ├── PermissionsService.swift  # Mic & accessibility permission checks
│   ├── InputDevicePreference.swift # Microphone priority list + resolver (pure, unit-tested)
│   ├── AudioInputDevices.swift   # CoreAudio device list, clamshell check, monitor
│   ├── AudioRecorder.swift       # Microphone capture (AVCaptureSession, device priority, fail-over)
│   └── MediaPlaybackController.swift # Pause Now Playing media while recording (Settings → Media)
├── Shortcuts/
│   └── GlobalShortcut.swift      # KeyboardShortcuts.Name definition
├── Models/
│   ├── Transcription.swift       # Codable data model
│   ├── HistoryRetention.swift    # Delete History After periods + expiry planner (pure, copied to iOS)
│   └── TranscriptionMode.swift   # Mode with engine selection
└── Resources/
    ├── Info.plist                 # LSUIElement=YES, mic usage description
    └── Dictascade.entitlements    # Empty (no sandbox for dev)
```

#### Dependencies (SPM via project.yml)
- **WhisperKit** (argmaxinc) — Whisper Large V3 Turbo model download and transcription
- **FluidAudio** (FluidInference) — Parakeet TDT V3 model download and transcription
- **KeyboardShortcuts** (sindresorhus) — global hotkey with configurable UI
- **MediaRemoteAdapter** (Beingpax fork of ungive/mediaremote-adapter, pinned by revision, embedded framework) — Now Playing state and pause

#### Data Storage
- **WhisperKit models:** `~/Library/Application Support/Dictascade/Models/`
- **FluidAudio models:** `~/Library/Application Support/Dictascade/FluidAudio/`
- **Transcription history:** `~/Library/Application Support/Dictascade/history.json`

### Known Issues / Dev Notes

- **Automatic paste regression:** Before changing synthetic keyboard events or clipboard restoration, read [docs/automatic-paste.md](docs/automatic-paste.md) and run `PasteboardTests`. Never leave synthetic shortcut modifiers on the final key-up. Test paste changes across apps with `scripts/paste-harness`.

- **Slow first model download:** WhisperKit prewarming compiles the CoreML model during download (~2-3 min). Cached after that, but cache is invalidated by code signature changes (every Xcode rebuild). FluidAudio has a similar first-load compilation cost.
- **Whisper variant:** Use `openai_whisper-large-v3-v20240930_turbo` (real Turbo, 4 decoder layers; ~2 s for 17 s of audio on M3 Pro). `openai_whisper-large-v3_turbo` is full Large V3 with 32 decoder layers (~12 s) and is removed at launch, then the new variant is downloaded. The `_632MB` build is ~1.2 s, but its first Core ML compilation takes ~2.5 min and repeats when the ANE cache is lost (e.g. the app runs from a new path). With `language: nil`, `detectLanguage` must be set explicitly or WhisperKit forces English. Whisper loads with `.cpuAndNeuralEngine` (~0.6–0.9 s); only the decoder (0.34 GB of weights) runs on the ANE — the encoder (1.27 GB) runs entirely on the CPU (BNNS/AMX; macOS 27.2.1, M3 Pro: `MLComputePlan` puts all 15,847 ops on the CPU, ANECompilerService is never asked, timings equal `.cpuOnly`), most likely because Core ML sends an ML program to the ANE only under ~1 GiB of weights; the `_632MB` build fits. Logs and settings still call this encoder "ANE"/"Neural Engine". It keeps no weights of its own (~28 MB footprint): Core ML maps the 1.28 GB `main_bnns/bnns_program.bnnsir` from the compiled cache, so after macOS evicts it from the page cache (memory pressure) the first encode after a load reads it back by page faults, 3.5–3.9 s instead of ~1.2 s, while a sequential read of the file takes 0.2–0.5 s. So every Whisper load first reads the compiled encoder files into the page cache in the background (`CompiledModelCacheGuard.prefetch`, files found by size next to the source `weight.bin`: `main_bnns` for the CPU, then `main_mps_graph/…/resources.bin` for the GPU copy, per acceleration setting; logged `Prefetch: read N MB … (X% was in memory)`); this also cut the GPU copy's load from ~2.4 s to ~0.6 s. Nothing stays allocated: the pages remain reclaimable. A second encoder copy is then loaded on the GPU and swapped in once its first encode is done. The GPU first encode after every load takes ~5 s (MPS graph specialization, not cached across loads), warm it is ~0.7 s vs ~1.2 s on the CPU, so warming in the background while recording and holding the model gives ~1 s transcriptions without short recordings ever waiting for the GPU. A GPU decoder brings nothing. Settings → Whisper Acceleration (`WhisperAcceleration`, `UserDefaults` key `whisperAcceleration`) offers Hybrid (default), CPU and Neural Engine (`neuralEngine`) and GPU only; GPU only warms the encoder inside the load, so short recordings wait for it. After a new build/install the first ANE encode takes ~4 s, the first GPU load ~2 s and the first GPU decode ~1.5 s once, so `warmUpWhisperAtLaunch` (called when a mode uses Whisper) loads Whisper 3 s after launch and transcribes 2 s of noise, then holds it like after a transcription. Before Whisper, Silero VAD (FluidAudio `VadManager`, threshold 0.5, model in `Models/silero-vad`, loaded with Whisper and kept) finds speech and `SpeechCropper` keeps it with 0.4 s margins, shortening pauses over 0.6 s; no speech → `ModelError.noSpeechDetected` (Whisper is not run, the recording can be saved). Whisper otherwise hallucinates on room noise and pauses ("Thank you.", "Thank God…", "Dziękuję. Do widzenia!") and detects a wrong language after a quiet lead ("ru", "pt"); WhisperKit's own `chunkingStrategy: .vad` did not help. With Auto-detect, Whisper picks only among Settings → Whisper gear → Auto-detect Languages (`whisperAutoDetectLanguages`, default pl, en; empty = any) via `LanguageRestrictedTokenizer`, which WhisperKit 0.17 reads once per loaded instance — re-check after a WhisperKit update. Digital silence at the edges (Bluetooth profile switch) is trimmed (`SilenceTrimmer`) and temperature fallback is capped at 1 — leading silence made Whisper re-decode up to 5 times (4–6 s instead of 2 s). Per-transcription timings are logged at `.notice` (`Whisper: … encoder … (GPU|CPU), decoder … fallbacks`), as are load, GPU-ready, hold and release events (`.info` is not persisted by `log show`).
- **Compiled model cache:** Core ML keeps compiled models in `~/Library/Caches/com.dictascade.app/com.apple.e5rt.e5bundlecache/<OS build>/<model hash>/<hash>.bundle` and marks the files purgeable. When the disk runs low (`deleted`: `caught VQ_NEARLOWDISK`, seen at 11 GB free) macOS deletes the files, the folders stay, and the next load compiles again: Whisper encoder ~15 s on the Neural Engine setting plus ~14 s for the GPU copy (`Whisper: loaded … in 17–20 s`), several times a day on a full disk. A loaded model keeps working. Core ML has no setting for this, so `CompiledModelCache` (Settings → Transcription Models → Keep compiled models on disk, `protectCompiledModelCache`, on by default) clones the bundles to `Application Support/Dictascade/CompiledModels` 15 s after each load and, before each load, copies back bundles that have no files left (2.5 GB restored in ~0.02 s, load 0.8 s). The cache key does not depend on the app, so restored files are accepted as they are. Backups are APFS clones; if a backup is ever found purged too, `compiledModelCacheCopiesData` switches to full copies. Events are logged at `.notice` (category `ModelCache`). The Neural Engine's own cache (`aned`) cannot be backed up; its recompilation takes ~1.3 s.
- **Accessibility permissions:** Tied to code signature. After rebuilding, you may need to re-add the app in System Settings > Privacy & Security > Accessibility.
- **Sandbox disabled:** Entitlements file is empty for development. Needs proper sandbox + hardened runtime for distribution.
- **Microphone capture:** Do not go back to `AVAudioEngine` for recording. Creating its input node opens the system default input first: with AirPods connected that cost ~1 s even when recording from the built-in microphone, a device bound afterwards kept the previous device's format (`-10868`) and Bluetooth profile switches raised NSExceptions from `installTap`. `AVCaptureSession` opens only the chosen device (built-in: first audio after ~80 ms with AirPods connected). Bluetooth headsets still deliver ~1.5–2.2 s of digital silence while switching to the headset profile (firmware; `First audio after N ms` can fire early on a short blip before it). If the switch fails — recording started while the headset was still leaving the profile after the previous recording, e.g. during the completion sound — bluetoothd gives up (`eSCO connect failed`, `audio connection failure`) and the session delivers silence with no error. `AudioRecorder` therefore switches a Bluetooth input that stays below -120 dBFS for 4 s to the next device (built-in microphone preferred), keeping the captured samples.
- **Pause media while recording:** Settings → Media (`pauseMediaWhileRecording`, off by default; `pauseMediaOnlyForBluetooth`, on by default) — opening a Bluetooth headset's microphone switches it to the hands-free profile and music turns to call quality. Same design as VoiceInk's `PlaybackController`: MediaRemote cannot be used directly by third-party apps since macOS 15.4, so `MediaRemoteAdapter` runs it inside the entitled `/usr/bin/perl` (one-shot `get` ≈ 0.16 s). Pause = explicit MediaRemote pause, only when something plays; resume once a Bluetooth output is back in the playback profile — its nominal sample rate drops while the microphone is in use (AirPods Pro 48 → 24 kHz, Bose 44.1 → 16 kHz) and returns 2.3–2.7 s after the microphone closes, exactly when full quality is audible again (a fixed 1 s delay resumed in call quality); `SampleRateWaiter` listens for the change (≥ 44.1 kHz, 5 s timeout), non-Bluetooth outputs resume immediately — and only if the same app is still Now Playing and still paused, via the hardware Play/Pause key (MediaRemote play without Accessibility). Unknown state → nothing is toggled. A new recording before the resume keeps the music paused. The adapter must stay an embedded framework (`embed: true`): perl loads it from `Contents/Frameworks`. Events are logged at `.notice` (category `MediaPlayback`).
- **Overlay panel drag & position:** On macOS 27 `isMovableByWindowBackground` no longer moves a window over SwiftUI content; `FloatingPanel.sendEvent` starts `performDrag(with:)` after 3 pt of movement (clicks still reach SwiftUI). The position is stored as a top-center anchor in fractions of the screen's visible frame (`PanelPlacement`), saved only when a drag ends — never on hide — and resizes keep the top edge fixed; this prevents drift and places the pill proportionally on any screen.
- **State observation:** The floating panel is managed via a polling Task (100ms) watching `AppState` properties. This works but could be replaced with Combine publishers if needed.

### Adding New Features

- **New UI:** Add SwiftUI views in `macos/Dictascade/UI/`, run `xcodegen generate` from `macos/` to update the project.
- **Settings:** Add controls to `SettingsView.swift`, store values with `@AppStorage` or `UserDefaults`.
- **New transcription engine:** Add a case to `TranscriptionEngine` enum in `ModelManager.swift`, implement download/load/transcribe/unload methods, and add UI in `SettingsView`.

## iOS App

### Build & Run

```bash
cd ios

# Regenerate Xcode project after adding/removing files
xcodegen generate

# Build
xcodebuild -project Dictascade.xcodeproj -scheme Dictascade -destination 'generic/platform=iOS' build
```

**Important:** CoreML recompiles models when the code signature changes (every Xcode rebuild). This makes each launch after a rebuild slow (~40s). Subsequent launches without rebuilding are fast (~1-2s). This only affects development. Core ML never removes the old compiled copies (`Library/Caches/<bundle id>/com.apple.e5rt.e5bundlecache`, ~300 MB each; the simulator reached 25 GB for the app and 29 GB for the keyboard), so `CompiledModelCachePruner` (`Shared/`, called first in `AppState.init` and `KeyboardModel.init`) deletes that cache when the image's LC_UUID differs from the last launch (new build or App Store/TestFlight update) — that load compiles anyway; the same binary keeps its cache.

### Architecture

#### Entry Point
- `DictascadeApp.swift` — SwiftUI `@main` app. `TabView` with Home, History, Settings tabs + file import action. `AppDelegate` sets the notification delegate at launch.
- `AppState.swift` — `@MainActor` singleton (`AppState.shared`). Owns FluidAudio `AsrManager`, transcription history, modes. One Parakeet model for the whole app (Settings → Transcription Model, `ParakeetModel`, `parakeetModel`: Ultra by default, or TDT V3; not per mode as on macOS) — switching waits until nothing loads or transcribes, then unloads and loads the other (downloading it the first time). Transcription and vocabulary rescoring (`transcribeSamples`) work like macOS's `transcribeWithFluidAudio`. All state flows through here. The recording lifecycle lives in `AppState+Recordings.swift`.

#### Recording & Transcription Flow (Voice Memos–style background recorder)
1. Every start goes through `AppState.startRecording(modeID:name:)`: the record button, `dictascade://record`, Shortcuts (`StartRecordingIntent`, Sound parameter) and the Siri phrase (`RecordByVoiceIntent`, "Record" in Shortcuts, no parameters and no result — with either, Siri asks to unlock; an App Shortcut's intent can't be hidden; App Store Connect rejects an intent description containing "Siri", ITMS-90626) and the Control Center / lock screen / Action Button control (`RecordControlIntent`, starts or stops). The model does not have to be loaded.
2. A `Recording` (`recordings.json`) is saved first, then a Live Activity is started (an `AudioRecordingIntent` without one is stopped by the system), then `BackgroundRecorder` captures with `AVAudioEngine` (`.record` category, so other apps' playback interrupts us like Voice Memos) and converts to 16 kHz mono Int16.
3. **No audio loss:** `CrashSafeWAVWriter` writes each tap buffer straight to `<id>.wav` with `write(2)` and refreshes the WAV header sizes every second; files use `.completeUntilFirstUserAuthentication` so writes work while locked. A recording still marked recording/paused at launch belongs to a killed process: `recoverInterruptedRecordings` repairs the header from the file length and marks it `interrupted` (tested: SIGKILL mid-recording keeps everything up to the last buffer).
4. Interruptions (call, other audio, media reset) close the file and mark the recording `interrupted`; route changes rebuild the engine and keep writing. Pause, and "Continue Recording" on an interrupted recording, append to the same file.
5. Stop (`stopRecording(trigger:)`, wrapped in `beginBackgroundTask`): in the foreground the record button (and the Live Activity's Stop while the app is open) transcribes right away (result sheet) if the model is loaded, other triggers open the recording sheet. Every finished recording is transcribed automatically (`AppState+AutoTranscription.swift`, no setting): `TranscriptionKeepAlive` asks for a background task (~30 s) and a `BGContinuedProcessingTask` (`com.dictascade.app.transcription.*`; iOS may refuse it from the background, only logged) and loads the model if needed (`ensureASRInitialized`). Settings → After Recording → Copy Transcript (on by default) copies only while the app is active: on a device iOS refuses pasteboard writes from the background, also to a `LiveActivityIntent` and to the widget extension (`PBErrorDomain` 11, logged as `Transcript copied: false`; the simulator allows them, so test this on a device). Copying without leaving the current app goes through Shortcuts (see Shortcuts). The audio is saved before any of this, so if iOS suspends or ends the app the recording just stays untranscribed.
6. `transcribeRecording(id:mode:)` runs Parakeet (+ LLM post-processing by the recording's mode, changeable until then), stores a `Transcription` with `recordingID` and links it back. Recordings without a transcription are listed in History with a Transcribe button and are kept forever; audio of transcribed ones is kept for the 5 newest.
7. Live Activity / Dynamic Island (`DictascadeWidget`): app icon (opens the app) and a large stop area with the `Text(timerInterval:pauseTime:)` timer next to the stop icon — `Button(intent: StopRecordingActivityIntent())`, a `LiveActivityIntent` that stops in the app without opening it (only stops, never starts; on a locked device iOS asks to unlock first). After a stop in the background (Live Activity Stop, control, Siri, Shortcuts) the activity shows `phase` `.transcribing`, then `.transcribed` (preview + copy icon; "Transcript ready" without a preview). Every phase keeps the same layout: icon on the left, status on the right; the compact island shows the app glyph after recording. While transcribing, a ring fills up to an estimate the app sends (`transcriptionStart`/`transcriptionEstimatedEnd`: 1.5 s + 3% of the duration, +4 s if the model isn't loaded) and stays full past it — in a Live Activity only timer views animate (`ProgressView(timerInterval:)`); an indeterminate `ProgressView` and SF Symbol effects stand still and is **ended** with `dismissalPolicy: .after(1 h)`, so it stays only on the lock screen (an ended activity leaves the Dynamic Island at once); Settings → Show Transcript on Lock Screen (`keepTranscriptOnLockScreen`, on by default) — off ends it as soon as the transcript is ready. Tapping it (`widgetURL` `dictascade://copy?id=<recordingID>`) opens the app, which copies (or shows the recording when Copy Transcript is off) and ends it. Intents shared with the widget extension live in `Shared/` and do their work only in the app (`#if !WIDGET_EXTENSION`).
8. AirPods / Beats mute gesture (stem press) stops the recording, also in the background (`HeadsetStopControl`): iOS mutes the app input and posts `AVAudioApplication.inputMuteStateChangeNotification`; we unmute and stop (`.background` trigger). iOS delivers the gesture only to a `.voiceChat` session, so `BackgroundRecorder.sessionMode` is `.voiceChat` (voice processing) while Settings → After Recording → Stop with AirPods (`stopWithAirPods`, on by default) is on, `.measurement` (raw input) when off — with `.measurement` nothing arrived. `MPRemoteCommandCenter` Play/Pause never arrived (the app plays nothing, so it isn't Now Playing).
8a. Volume Down pressed twice within 0.7 s stops the recording too, also on a locked phone (`VolumeButtonStopControl`, Settings → After Recording → Stop with Volume Down Twice, `stopWithVolumeDown`, on by default; same `.headset` trigger as AirPods). While recording the buttons change the call volume, which never goes below ~0.05, so at the bottom a press doesn't change `outputVolume` and KVO sees nothing. Presses come from the private `AVSystemController` notification `SystemVolumeDidChange` (`Reason` `ExplicitVolumeChange`, one per press, also at a limit; each press arrives under both subscribed names with the same `SequenceNumber` — two real presses can be 77 ms apart at the same volume). It is posted in our process only once an `MPVolumeView` exists, so one is created on activation; its slider puts the volume back before the stop. KVO is the fallback when no notification follows a change. Private API: re-check on every iOS update.
9. Notifications: "Recording didn't start" (lock screen control refused, see below) and "Transcript ready" per Settings → After Recording → Transcript Notification (`transcriptNotification`: Off, After AirPods Stop (default) — only recordings stopped with the mute gesture (`StopTrigger.headset`, passed to `startAutoTranscription` as `stoppedWithHeadset`, not persisted) — or Always) (Hide While Dictascade Is Open, `hideTranscriptNotificationInForeground`, on by default: `willPresent` returns no options for it in the foreground). The subtitle is the recording's name; the body is Settings → After Recording → Notification Body (`NotificationBody`, `notificationBody`): Recording ID (default — the UUID, so the whole `Notification` variable passed to Get Recording gets exactly that recording; Shortcuts turns it into title + body, without the subtitle), Transcript, or Private ("Tap to open Dictascade.", and the transcribed Live Activity gets no `transcriptPreview` in its content state, shows "Transcript ready"; the old `showTranscriptInNotifications` is ignored, everyone starts at Recording ID). `userInfo` holds only the recording ID. It exists to run a shortcut after a stop on a locked phone: an iOS 27 Shortcuts automation "When a notification is received" from Dictascade filtered on the title runs while locked (tested with a Siri-started recording stopped by AirPods), and Get Recording in it returns the transcript. A shortcut that loops on Is Recording works from Control Center or the Shortcuts app, but Siri ends a shortcut that keeps waiting.

10. Settings → History → Delete History After (`HistoryRetention`, same file as macOS; `historyRetention`, Never by default) deletes transcriptions and untranscribed recordings (failed or not yet transcribed, interrupted ones included) older than the period, with their audio (`AppState+HistoryRetention.swift`). The clock starts at `Transcription.addedAt` (when the transcript entered History; `date` is the recording's start, used for older entries and transcribed files) or, without a transcription, `Recording.stoppedAt` (set whenever the status leaves recording/paused, including the crash repair; `date + duration` for older recordings). Skipped while in use (recording, transcribing, auto-transcription, re-transcription, open recording sheet — rechecked a minute later). Applied at launch (an intent's launch too), after every `saveHistory`/`saveRecordings`, when the setting changes (asks first if entries would go at once), on `didBecomeActive`, and by a timer for the next expiry, which runs only while the process does (the app exits when idle in the background). Deleting also ends the recording's lock screen Live Activity; the transcribed Live Activity is dismissed after at most the period (never over 1 h), and a tap on a deleted one opens History. Delivered notifications are left as they are (Notification Body Recording ID or Private keeps text out of them).

#### Dictation keyboard (`DictascadeKeyboard` extension)
"Globe = Record": with the keyboard list set to "your keyboard + Dictascade", the globe switches to the dictation keyboard, which starts recording at once (`viewDidAppear`); tap anywhere or the red button stops, Parakeet transcribes (in the app, see below), `textDocumentProxy.insertText` types at the cursor and `advanceToNextInputMode()` brings the system keyboard back; ✕ discards and returns. Settings → Dictation Keyboard (`KeyboardSetupView`) explains the setup and shows whether the keyboard is added (global `AppleKeyboards` defaults, undocumented) and the model shared. One fixed configuration: the model selected in the app, language auto-detect, vocabulary, no modes or LLM post-processing.
- **The app records for the keyboard** (`KeyboardDictation` in the app, `KeyboardLink` in `Shared/`, `HostApp` in the keyboard): the extension's memory limit is too small for Parakeet on an iPhone 13 (jetsam on almost every use), so the app owns the microphone and the model and the keyboard is a remote. The keyboard UI is unchanged.
  - *Cold start:* the keyboard opens `dictascade://keyboard?request=<id>&host=<bundle id>` (`UIApplication` from the responder chain, `openURL:options:completionHandler:`; needs Full Access), the app opens the microphone in the foreground (iOS refuses a new session in the background) and goes straight back with `LSApplicationWorkspace openApplicationWithBundleID:` (private; ~0.5 s in the app, the host comes back with the text field focused and the keyboard up). Still in front after 1.2 s → `KeyboardReturnHint` ("swipe back"), the recording goes on.
  - *Round trip time:* two system animations (into Dictascade, back to the host) are the floor. The system takes the return request only once the app is active (the end of the opening animation, ~0.45 s): asked while still inactive, the call just waits for that; asked from the background it is held 10 s and refused. So the request goes out in the same main-queue turn as `didBecomeActive` (polling noticed the activation ~150 ms late during a cold launch), and launch work waits for it (`launchedByKeyboard()` from `configurationForConnecting`, `afterReturn()` before the launch `.task`; the model loads once the app is on its way back). Logged at `.notice`: `Back to <host>: true, N ms after the keyboard's URL` (app) and `Back from Dictascade N ms after opening it` (keyboard, the whole trip). Simulator in a VM: ~3.4 s when the process has to be launched (2.5 s of that is the launch), ~1.4 s when it is still alive; the app exits when idle in the background (see "Starting from the background"), so with Keep Microphone Ready short most dictations pay the launch.
  - *Warm start:* after a dictation the engine keeps running for Settings → Dictation Keyboard → Keep Microphone Ready (`keyboardMicReadySeconds` in the App Group: Off, 5 s (default), 10 s, 30 s, 1 min, 5 min, 15 min, 1 h; orange dot, buffers are dropped), so the next dictation starts from a Darwin notification with no app switch. `isActive` keeps the process from exiting in the background; a regular recording, an interruption or the timeout closes it.
  - *Saved like any recording:* every dictation is a `Recording` ("Keyboard <date>", mode name "Keyboard") whose WAV is written buffer by buffer with `CrashSafeWAVWriter`, and its transcript goes to History (`storeTranscript`, no mode or post-processing). Stop → text to the keyboard and History. ✕ (`.discard`) → deleted. Keyboard hidden, crashed or gone (`.cancel`, or no `keyboard-alive` for 5 s) → the recording is kept and transcribed into History (under 1 s: deleted). An app crash leaves a recording marked recording, which `recoverInterruptedRecordings` repairs at the next launch. Nothing audible (empty transcript) → deleted; a failed transcription stays in History untranscribed.
  - *Channel:* Darwin notifications `com.dictascade.app.keyboard.start|stop|cancel|discard` (keyboard → app) and `.status` (app → keyboard) plus files in `<group>/KeyboardLink/`: `status.json` (phase, request id, heartbeat every 1 s, transcript), `request`, `keyboard-alive` (the app ends a recording nobody shows for 5 s), `level` (one Float32 for the glow).
  - *Host app:* iOS 26.4 removed `_hostBundleID`; `HostApp` forces `+[_UIKeyboardArbiterClient enabled]` and hooks `-[_UIKeyboardArbiterClientInputDestination queue_keyboardChanged:onComplete:]`, whose change carries `sourceBundleIdentifier` (as github.com/editorss/KeyboardHostBundleID). Checked on iOS 27.2 (simulator): the breadcrumb's `UIApplication._systemNavigationAction` is always nil (SpringBoard handles the "◀ Host" tap itself), intents run from a keyboard (`Button(intent:)`, `perform()`) execute in the extension, not the app. Private API on both sides: re-check on every iOS update.
  - *Two modes, no fallback:* Settings → Dictation Keyboard → Recording (`keyboardRecordingMode` in the App Group, `KeyboardLink.RecordingMode`): In Dictascade (default, everything above) or In the Keyboard (the keyboard records and transcribes by itself, below; nothing goes to History). In the app mode whatever can't work shows its reason and the keyboard switches back: no Full Access, an unknown host or Spotlight while the microphone isn't open (`KeyboardLink.unreturnableHosts`: opening it by bundle id shows a black screen; "Dictascade can't record here"), the app not starting within 6 s.
  - *Simulator:* with `mockTranscript` set (`defaults write com.dictascade.app mockTranscript "text"`) the app opens no microphone and returns the text; the round trip and the warm start can be tested there. The microphone in the background, Bluetooth routing and memory need a device.
- **Microphone (In the Keyboard mode):** a keyboard can't record with `AVAudioSession` (no entitlement). `WebAudioCapture` uses `getUserMedia` in a hidden 1×1 pt `WKWebView` (alpha 0.01, must stay in the keyboard's window, `https://dictascade-keyboard.invalid/` base URL for a secure origin, `requestMediaCapturePermissionFor` → `.grant`); WebKit records in its own processes with the containing app's microphone permission. Undocumented — re-check on every iOS update. The page downsamples to 16 kHz Int16 (base64 chunks) and stops the microphone itself after 3 s without a heartbeat. Loudness for the UI comes from an `AnalyserNode` (~30 Hz) relative to an adaptive noise floor; the analyser must be in the chain to the destination or WebKit leaves its data frozen. The simulator's microphone delivers a constant ~-22 dB signal, so the glow can only be judged on a device.
- **Screen can't be kept on:** a keyboard can't stop Auto-Lock while dictating. Tested on iOS 27 (iPhone 15 Pro, Auto-Lock 30 s): a Screen Wake Lock in the capture web view (`Wake lock: held`) and `setIdleTimerDisabled:` on the extension's `UIApplication` from the responder chain (read back as true) were both accepted and the screen still dimmed after 30 s — they only change the extension process, Auto-Lock follows the foreground app. A looping video in the web view was not tried. Locking the screen didn't stop the In the Keyboard recording.
- **Model:** the app APFS-clones the loaded Parakeet model (`KeyboardModelSharing.share`) and, with vocabulary terms, the CTC model and the vocabulary text (`shareVocabulary`) into App Group `group.com.dictascade.app` (`Shared/AppGroup.swift`); the keyboard never downloads. `KeyboardTranscriber` loads them (iPhone 15 Pro: ~45 MB footprint of ~176 MB, 10 s of audio in 0.15 s) and rescores like `transcribeSamples`. `VocabularyTerms` parses the vocabulary for both. Settings → Dictation Keyboard → Load Models Only When Needed (`keyboardSequentialModels` in the App Group, off by default, In the Keyboard mode only): nothing is loaded while recording, then Parakeet transcribes and is released (`AsrManager.cleanup()`), then the CTC model rescores and is released — one model in memory at a time, for iPhones whose keyboard limit is too small (iPhone 13); each transcription pays both loads. Turning it on releases models kept from before at the next start.
- **One model per process:** iOS creates a new `KeyboardViewController` every time the keyboard is shown and keeps the extension process alive. Per-controller `KeyboardModel`s (each with its own Parakeet) were never freed (controller and hosting controller were), so the footprint grew with every use until jetsam. `KeyboardModel.shared` loads Parakeet once per process; the capture web view and the one `UIHostingController` (`KeyboardModel.hosting`) move to the current controller's view — a new hosting controller per show left ~1 MB of malloc memory behind each time on a device (not in the simulator); while recording the footprint can also jump ~40 MB in graphics memory for a few seconds (cause unknown, not the glow's blur); a transcript finished after the keyboard was hidden is dropped (`session`).
- **Errors:** a short reason (no shared model, microphone access off / Full Access off, transcription failed) is shown, then after 3 s the keyboard switches back, so a broken setup never keeps recording on the next text field.
- **UI:** 209 pt tall: the panel's top edge matches the system keyboard (iPhone 17, iOS 26; the default height of a custom keyboard is only 172 pt). Red Liquid Glass stop button (92 pt) that swells slightly with the voice over a soft glow, the timer on its left; neutral glass with a round spinner (`RingSpinner`, an arc on a faint track driven by the per-frame clock) while waiting for the microphone (and the model on the first start; the button and tap-to-stop are off then, ✕ still discards) and while transcribing; phase changes ease per frame (`VoiceDynamics`). Glass space and return keys at the native keys' places, plus a ✕ (discard) key mirroring return on the left of space (`NativeKeyRow`, measured on a 402 pt screen and scaled to the width; the native row ends 3.7 pt below the area a custom keyboard can draw in and the system clips anything past it, even with `clipsToBounds` off, so our full-height keys sit on the bottom edge, 3.7 pt higher); return shows the field's `returnKeyType`. Faint stats, one line each with its place reserved (they only fade): "loading model" (only when loading takes over 0.6 s; a system memory warning takes its line for 5 s in muted orange, never the memory line) and memory used · free; an error reason replaces them. Light haptics on start and stop. Fully transparent pixels of a keyboard get no touches, hence `Color.black.opacity(0.001)`.

#### Key Files
```
ios/Dictascade/
├── App/
│   ├── DictascadeApp.swift       # App entry, TabView, file import
│   ├── AppState.swift            # Central state, FluidAudio lifecycle, history, modes
│   ├── AppState+Recordings.swift # Recording lifecycle, recovery, Live Activity, transcribeRecording
│   ├── AppState+AutoTranscription.swift # Transcribe after stop in the background, keep-alive, copy
│   ├── AppState+HistoryRetention.swift # Delete History After (transcriptions + untranscribed recordings)
│   └── AppIntents.swift          # Shortcuts: Start/Stop/Get/Transcribe Recording, RecordingEntity, Transcribe File
├── UI/
│   ├── HomeView.swift            # Main screen: record button, mode pills, result sheet
│   ├── HistoryView.swift         # Transcriptions + untranscribed recordings (Transcribe button)
│   ├── RecordingSheet.swift      # Recording details: rename, mode, transcribe, continue, share, actions
│   ├── RecordingActionsSettingsView.swift # Settings → After Recording (sound, AirPods stop, Volume Down stop, copy, lock screen transcript, transcript notification, notification body)
│   └── SettingsView.swift        # API keys, modes config, model picker
├── Models/
│   ├── Recording.swift           # Recording metadata (id, name, date, duration, file, status, mode)
│   ├── HistoryRetention.swift    # Delete History After periods + expiry planner (copy of macOS's)
│   ├── Transcription.swift       # Codable data model (shared with macOS) + recordingID
│   └── TranscriptionMode.swift   # Mode definition (shared with macOS)
├── Services/
│   ├── BackgroundRecorder.swift  # AVAudioEngine capture → 16 kHz Int16, interruptions, route changes
│   ├── HeadsetStopControl.swift  # AirPods mute gesture stops the recording
│   ├── VolumeButtonStopControl.swift # Volume Down twice stops the recording
│   ├── CrashSafeWAVWriter.swift  # Streaming WAV writer + header repair after a crash
│   ├── RecordingNotifications.swift # "Recording didn't start" and "Transcript ready" notifications + delegate
│   ├── LLMService.swift          # OpenAI/Groq post-processing (shared with macOS)
│   ├── PermissionsService.swift  # iOS microphone permission
│   ├── KeyboardDictation.swift   # Records and transcribes for the keyboard, returns to the host app
│   ├── KeyboardModelSharing.swift # Clones models + vocabulary into the App Group for the keyboard
│   └── VocabularyTerms.swift     # Vocabulary text parser (app and keyboard)
├── Resources/
│   └── Info.plist                # Mic usage, URL scheme (dictascade://)
├── Assets.xcassets/              # Asset catalog
└── AppIcon.icon/                 # Layered app icon (Icon Composer format)
ios/Dictascade/UI/KeyboardSetupView.swift # Settings → Dictation Keyboard
ios/DictascadeKeyboard/           # Keyboard extension
├── KeyboardViewController.swift  # Controller, KeyboardModel (phases, errors), KeyboardView, glow
├── HostApp.swift                 # Host app's bundle id from the keyboard arbiter (private)
├── WebAudioCapture.swift         # getUserMedia capture in a hidden WKWebView (In the Keyboard mode)
└── KeyboardTranscriber.swift     # Parakeet + vocabulary from the App Group, memory footprint
ios/Shared/AppGroup.swift         # App Group identifier, keys, model directories
ios/Shared/KeyboardLink.swift     # Keyboard ↔ app channel: status/request files, Darwin notifications
ios/Shared/CompiledModelCachePruner.swift # Deletes Core ML's stale compiled models after a new build (app and keyboard)
```

#### Dependencies (SPM via project.yml)
- **FluidAudio** — Parakeet Ultra / TDT v3 CoreML model download, loading, and transcription; pinned to the same revision as macOS (Ultra needs it)

#### Deep Links
- `dictascade://record` — opens app and starts recording with current mode
- `dictascade://record?mode=email` — starts recording with specified mode (case-insensitive, `+`/`-`/`_` match spaces)
- `dictascade://keyboard?request=<id>&host=<bundle id>` — the dictation keyboard: records for it and returns to the host app

#### Shortcuts
Six actions:
- **Start Recording** (`AudioRecordingIntent`, runs on a locked device without opening the app) — selected mode; resumes a paused recording. Sound: Auto (default, Settings → After Recording), Yes or No. Under Show More: Show Notification (Auto = Settings → Transcript Notification, Yes/No override it) and Notification Title (default "Transcript ready", the title automations filter on; empty = default; the Live Activity keeps its own text). All stored in the recording (`Recording.playsSounds`, `postsNotification`, `notificationTitle`), so they hold however the recording ends (AirPods included) and after a relaunch; a recording already in progress keeps its own. Parameters must be listed in the `parameterSummary` block to appear under Show More — ones left out of both the sentence and the block are not shown at all. No result.
- **Record** — the Siri phrase's intent (`RecordByVoiceIntent`): Start Recording without parameters, since with parameters or a result Siri asks to unlock first.
- **Stop Recording** — stops, waits for the automatic transcription (or transcribes, loading the model if needed) and returns the transcript text. The recording stays in History. Under Show More: Show Notification (As Started (default) / Yes / No) and Notification Title (empty keeps Start's) replace what Start Recording chose — only when this action is what stops the recording; a stop from AirPods, the Live Activity or the app keeps Start's choice.
- **Is Recording** — `Bool`, also true while paused. Lets one shortcut toggle: Is Recording → Stop Recording → Copy to Clipboard, otherwise Start Recording.
- **Get Recording** — by ID or name, the latest one when empty; returns the `RecordingEntity` (transcript, audio `IntentFile`, …). A UUID anywhere in the text wins: the whole `Notification` variable from a "When a notification is received" automation arrives as its title and body (no subtitle, checked in the simulator on iOS 27), and with Notification Body Recording ID the body is the UUID. Otherwise text that matches no name is matched against our delivered "Transcript ready" notifications (`RecordingNotifications.recordingID(forNotificationText:)`: body match beats title match, then newest) and the recording ID is taken from the notification identifier. Show More → Hide Notification removes that recording's delivered notification. Waits for the automatic transcription (or transcribes when the process was ended before it finished). Fails while the recording is in progress.
- **Transcribe Audio** — any audio file, returns the text.
- Copy to clipboard goes through Shortcuts' own Copy to Clipboard action: iOS lets Shortcuts write the pasteboard when run from the Action Button, Back Tap, AssistiveTouch or a Control Center "Run Shortcut" control (Spokenly's Background Dictation relies on this), while our app and widget extension are refused in the background.
- The Control Center control (widget extension, `RecordControl`) can also be assigned to the Action Button.

#### Data Storage
- **Model files:** `<AppSupport>/FluidAudio/Models/` (managed by FluidAudio)
- **Transcription history:** `<AppSupport>/Dictascade/history.json`
- **Recordings:** `<AppSupport>/Dictascade/recordings.json` (metadata) and `<AppSupport>/Dictascade/Recordings/<id>.wav` (16 kHz mono 16-bit, also older Float32 audio of transcriptions)

#### Starting from the background (tested on iOS 26)
- iOS lets an `AudioRecordingIntent` open the microphone from the background only when the intent **launches the process**. A process already alive in the background (suspended after use, or launched earlier by Siri waiting for an unlock) gets `!int` (`cannotInterruptOthers`, "can't stop others because it is in the background") for `.record` and `!pla` for a mixable session. A fresh process gets `!int` too but a mixable `.playAndRecord` session is accepted, so `BackgroundRecorder` falls back to it.
- Therefore the app **exits when idle in the background** (`AppState+BackgroundExit.swift`): ~1 s after `didEnterBackground` or after a recording ends there; a process launched straight into the background waits 15 s first (Siri calls `perform()` ~5 s after launching the app). Busy = recording, transcribing (incl. `autoTranscriptions`), or a slow intent (`intentsInProgress`). Remaining race: an intent arriving in the ~1 s before the exit fails; the control then posts "Press the control again".
- Order: session first, then the Live Activity, then the engine.
- The Live Activity Stop button asks to unlock even with `.alwaysAllowed`; also as an `AudioRecordingIntent`, with `RecordControlIntent`, and as a plain intent run in the widget extension (chronod requests the unlock before calling it). Pressing the lock screen control again stops without unlocking.
- Start/stop tones (`RecordingSounds`, Settings → After Recording, or per recording from Start Recording's Sound parameter) play through the session, which is therefore `.playAndRecord`.

#### Testing in the simulator
Live Activity, Dynamic Island (long-press the island to expand), notifications and the recording flow work in the simulator. The DEBUG build skips Parakeet when launched with `xcrun simctl launch booted com.dictascade.app -mockTranscript "text"` (1 s delay, or `mockTranscriptDelay` seconds, then the text); a process launched by an intent gets no arguments, so for Shortcuts set it with `xcrun simctl spawn booted defaults write com.dictascade.app mockTranscript "text"` (and `defaults delete` afterwards) — the simulator's microphone records silence. The Shortcuts app is in the Utilities folder: a toggle shortcut (Is Recording → If → Stop Recording + Copy to Clipboard, Otherwise Start Recording) works there, including the copy. Not reproducible there: the background pasteboard refusal, `BGContinuedProcessingTask`, starting from the lock screen without unlocking, Vibrate Device (not offered), the Action Button and Siri (`xcrun simctl openurl booted "dictascade://copy?id=…"` exercises the lock screen tap).

#### To verify on a real device
A phone call mid-recording; how long `beginBackgroundTask` lasts after a lock-screen stop; the Live Activity Stop and transcript tap on a locked device (unlock, then the app copies).

#### UI Design
- iOS 26 Liquid Glass effects throughout (`.glassEffect()`, `GlassEffectContainer`)
- State-driven central button with animated secondary actions
- Mode pills with `matchedGeometryEffect` sliding selection
- Glass cards in history with swipe-to-delete and context menu

## Logging

Uses `os.Logger` with subsystem `com.dictascade.app`. Categories: `AppState`, `ModelManager`, `ModelCache`, `Permissions`, `PasteService`. View in Xcode console or Console.app.
