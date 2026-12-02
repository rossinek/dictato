import SwiftUI
import UniformTypeIdentifiers

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Delegate before launch finishes (banners while the app is open).
        RecordingNotifications.shared.configure()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // Launched by the dictation keyboard: the app goes straight back to the
        // host app, and launch work (model load) waits until then.
        if options.urlContexts.contains(where: { $0.url.scheme == "dictascade" && $0.url.host == "keyboard" }) {
            KeyboardDictation.shared.launchedByKeyboard()
        }
        return UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    }
}

@main
struct DictascadeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState.shared

    @State private var showSplash = true

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView(appState: appState)
                    .opacity(showSplash ? 0 : 1)

                if showSplash {
                    SplashView()
                        .transition(.opacity)
                }

                KeyboardReturnHint()
            }
            .preferredColorScheme(.dark)
            .animation(.easeOut(duration: 0.3), value: showSplash)
            .task {
                try? await Task.sleep(for: .seconds(1))
                showSplash = false
            }
            .task {
                    await KeyboardDictation.shared.afterReturn()
                    await appState.requestPermissions()
                    await RecordingNotifications.shared.requestAuthorization()
                    await appState.ensureASRInitialized()
                }
                .onOpenURL { url in
                    guard url.scheme == "dictascade" else { return }
                    switch url.host {
                    case "record":
                        let mode = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "mode" })?.value
                        appState.pendingDeepLink = .record(mode: mode)
                    case "stop":
                        // Also the Live Activity's Stop button: transcribed in the
                        // app, copied when Copy Transcript is on.
                        Task {
                            await appState.waitUntilActive()
                            await appState.stopRecording(trigger: .inApp)
                        }
                    case "keyboard":
                        // The dictation keyboard: record here, go back to the host app.
                        KeyboardDictation.shared.handle(url: url)
                    case "copy":
                        // The transcript on the lock screen.
                        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "id" })?.value
                            .flatMap(UUID.init(uuidString:))
                        if let id { Task { await appState.openTranscriptFromLiveActivity(recordingID: id) } }
                    default:
                        break
                    }
                }
        }
    }
}

/// Shown when the app couldn't go back to the app the keyboard was used in.
struct KeyboardReturnHint: View {
    @ObservedObject private var dictation = KeyboardDictation.shared

    var body: some View {
        if dictation.showsReturnHint {
            VStack(spacing: 14) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 44))
                Text("Recording for the keyboard")
                    .font(.headline)
                Text("Swipe right along the bottom edge to go back to the app you were typing in.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Cancel", role: .cancel) { dictation.dismissReturnHint(cancelRecording: true) }
                    .buttonStyle(.bordered)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .transition(.opacity)
        }
    }
}

struct SplashView: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
            Image("LaunchLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 48)
                .foregroundStyle(.primary)
        }
    }
}

struct ContentView: View {
    @ObservedObject var appState: AppState
    @State private var showFileImporter = false
    @State private var showModePickerForFile: URL?

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            Tab("Home", systemImage: "mic.fill", value: 0) {
                NavigationStack {
                    HomeView(appState: appState)
                }
            }

            Tab("History", systemImage: "clock", value: 1) {
                NavigationStack {
                    HistoryView(appState: appState)
                }
            }

            Tab("Settings", systemImage: "gear", value: 2) {
                NavigationStack {
                    SettingsView()
                }
            }

            Tab(value: 3, role: .search) {
                // never shown — intercepted below
                Color.clear
            } label: {
                Label("Import", systemImage: "plus")
            }
        }
        .onChange(of: appState.selectedTab) { _, newValue in
            if newValue == 3 {
                showFileImporter = true
                appState.selectedTab = 0
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.audio, .wav, .mp3, .aiff, UTType("public.aifc-audio") ?? .audio, UTType("com.apple.m4a-audio") ?? .audio],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                showModePickerForFile = url
            }
        }
        .sheet(item: Binding(
            get: { appState.presentedRecordingID.flatMap { appState.recording(id: $0) } },
            set: { appState.presentedRecordingID = $0?.id }
        )) { recording in
            RecordingSheet(recordingID: recording.id, appState: appState)
        }
        .confirmationDialog("Transcribe with mode", isPresented: Binding(
            get: { showModePickerForFile != nil },
            set: { if !$0 { showModePickerForFile = nil } }
        )) {
            ForEach(appState.modes) { mode in
                Button(mode.name) {
                    if let url = showModePickerForFile {
                        let secureAccess = url.startAccessingSecurityScopedResource()
                        appState.transcribeFile(url: url, mode: mode) {
                            if secureAccess { url.stopAccessingSecurityScopedResource() }
                            appState.selectedTab = 1
                        }
                        showModePickerForFile = nil
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                showModePickerForFile = nil
            }
        }
    }

}
