// ytsplayerApp.swift
// ytsplayer
//
// Application entry point. Sets up the shared audio engine and database
// before any view is created, and tears them down on quit.

import SwiftUI
import GRDB
import AppKit

extension Notification.Name {
    static let openAddMusicFolder = Notification.Name("ytsplayer.openAddMusicFolder")
    static let openEqualizerStudio = Notification.Name("ytsplayer.openEqualizerStudio")
    static let openRemoteSettings = Notification.Name("ytsplayer.openRemoteSettings")
    static let openSearch = Notification.Name("openSearch")
}

@MainActor
class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()
    
    let halEngine: CoreAudioHALEngine
    let db: DatabasePool
    let playlistManager: PlaylistManager
    let playbackVM: PlaybackViewModel
    let remoteServer: RemoteControlServer
    
    private init() {
        let engine = CoreAudioHALEngine()
        halEngine = engine
        do {
            let pool = try AppDatabase.makeDatabasePool()
            db = pool
            playlistManager = PlaylistManager(db: pool)
            
            let pvm = PlaybackViewModel(halEngine: engine, db: pool)
            pvm.onTrackPlayed = { id in
                try? pool.incrementPlayCount(forTrackId: id)
            }
            playbackVM = pvm
        } catch {
            fatalError("Failed to initialize database: \(error)")
        }

        remoteServer = RemoteControlServer(playbackVM: playbackVM, playlistManager: playlistManager, db: db)
        
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // KeyCode 49 is Spacebar
            if event.keyCode == 49 {
                // Do not intercept if user is typing in a search bar or text field
                if let responder = NSApp.keyWindow?.firstResponder {
                    let className = String(describing: type(of: responder))
                    if className.contains("NSTextView") || className.contains("TextField") || className.contains("SearchField") {
                        return event
                    }
                }
                
                self?.playbackVM.togglePlayPause()
                return nil // swallow event
            }
            return event
        }
        
        // Handle media keys (Volume Up, Volume Down, Mute)
        // When volume control is locked (Bit-Perfect + Hog Mode, or Bit-Perfect on fixed-output DAC),
        // swallow volume keys so hardware volume buttons stay disabled.
        // When only Hog Mode is active (!isBitPerfect), macOS ignores keyboard volume keys for the
        // hogged device, so intercept them and adjust hardware volume directly.
        NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard let self = self, event.subtype.rawValue == 8 else { return event }
            let data1 = event.data1
            let keyCode = Int((data1 & 0xFFFF0000) >> 16)
            let keyFlags = (data1 & 0x0000FFFF)
            let keyState = (keyFlags & 0xFF00) >> 8
            let isKeyDown = (keyState == 0xA)

            if keyCode == 0 || keyCode == 1 || keyCode == 7 {
                if self.playbackVM.isVolumeControlLocked {
                    return nil
                }
                if self.playbackVM.isHogMode && !self.playbackVM.isBitPerfect {
                    if isKeyDown {
                        switch keyCode {
                        case 0: // NX_KEYTYPE_SOUND_UP
                            self.playbackVM.adjustHardwareVolume(by: 0.0625)
                        case 1: // NX_KEYTYPE_SOUND_DOWN
                            self.playbackVM.adjustHardwareVolume(by: -0.0625)
                        case 7: // NX_KEYTYPE_MUTE
                            self.playbackVM.toggleHardwareMute()
                        default:
                            break
                        }
                    }
                    return nil
                }
            }
            return event
        }
        
        NSEvent.addGlobalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard let self = self, event.subtype.rawValue == 8 else { return }
            let data1 = event.data1
            let keyCode = Int((data1 & 0xFFFF0000) >> 16)
            let keyFlags = (data1 & 0x0000FFFF)
            let keyState = (keyFlags & 0xFF00) >> 8
            let isKeyDown = (keyState == 0xA)

            if keyCode == 0 || keyCode == 1 || keyCode == 7 {
                guard !self.playbackVM.isVolumeControlLocked else { return }
                if self.playbackVM.isHogMode && !self.playbackVM.isBitPerfect && isKeyDown {
                    switch keyCode {
                    case 0: // NX_KEYTYPE_SOUND_UP
                        self.playbackVM.adjustHardwareVolume(by: 0.0625)
                    case 1: // NX_KEYTYPE_SOUND_DOWN
                        self.playbackVM.adjustHardwareVolume(by: -0.0625)
                    case 7: // NX_KEYTYPE_MUTE
                        self.playbackVM.toggleHardwareMute()
                    default:
                        break
                    }
                }
            }
        }

        remoteServer.startIfEnabled()
    }
}

struct OpenWindowButton: View {
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("Show YM Pro") {
            openWindow(id: "main")
        }
        .keyboardShortcut("0", modifiers: [.command])
    }
}

private struct MainWindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configure(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(nsView.window)
        }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    // SwiftUI 13+ automatically handles Dock clicks to reopen Window scenes,
    // so we don't need manual NSApp hacks here anymore!
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        AppEnvironment.shared.remoteServer.stop()
    }
}

@main
struct ytsplayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var env = AppEnvironment.shared
    @StateObject private var themeManager = ThemeManager()

    var body: some Scene {
        // Using `Window` instead of `WindowGroup` enforces a single main window
        // and automatically handles Dock icon clicks to reopen it natively!
        Window("YM Pro", id: "main") {
            ContentView(halEngine: env.halEngine, db: env.db, playbackVM: env.playbackVM)
                .environmentObject(env.playlistManager)
                .environmentObject(themeManager)
                .preferredColorScheme(themeManager.themeMode.colorScheme)
                .tint(themeManager.accentColor.color)
                .background(MainWindowChromeConfigurator())
                .onOpenURL { url in
                    // Ignore OAuth redirects (ympro://oauth...) and any non-file URLs.
                    if url.scheme?.lowercased() == PCloudOAuthManager.callbackScheme {
                        return
                    }
                    guard url.isFileURL else { return }

                    // Start accessing the secure URL provided by Finder
                    _ = url.startAccessingSecurityScopedResource()
                    
                    // Fallback to basic metadata
                    let filename = url.deletingPathExtension().lastPathComponent
                    let track = TrackViewModel(
                        id: Int64(abs(url.hashValue)),
                        filePath: url.path,
                        title: filename,
                        trackNumber: nil,
                        discNumber: nil,
                        duration: 0.0,
                        sampleRate: 44100, // CoreAudioHALEngine will read the real values on playback
                        bitDepth: 16,
                        artistName: "External File",
                        albumTitle: "Finder",
                        albumArtworkPath: nil,
                        lyrics: nil,
                        fileSize: nil,
                        bitrate: nil,
                        channels: 2,
                        playCount: 0,
                        isFavorite: false,
                        genre: nil,
                        composer: nil
                    )
                    
                    env.playbackVM.play(track: track, queue: [track], startIndex: 0, context: .none)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            // File menu: Add Music Folder… (replaces default New Window)
            CommandGroup(replacing: .newItem) {
                Button("Add Music Folder…") {
                    NotificationCenter.default.post(name: .openAddMusicFolder, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command])
            }
            
            // Ensure "About YM Pro" is in the app menu
            CommandGroup(replacing: .appInfo) {
                Button("About YM Pro") {
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.4.1"
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .applicationName: "YM Pro",
                        .applicationVersion: version
                    ])
                }
                #if !DIRECT_DISTRIBUTION
                Divider()
                Button("Check for Updates…") {
                    Task { @MainActor in
                        await AppStoreUpdateChecker.shared.checkForUpdates(manual: true)
                    }
                }
                #endif
            }
            
            // Ensure "Quit YM Pro" is in the app menu
            CommandGroup(replacing: .appTermination) {
                Button("Quit YM Pro") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: [.command])
            }
            
            CommandGroup(after: .windowList) {
                OpenWindowButton()
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button("Find…") {
                    NotificationCenter.default.post(name: .openSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command])
            }
            
            CommandMenu("Playback") {
                Button("Play/Pause") {
                    AppEnvironment.shared.playbackVM.togglePlayPause()
                }
                
                Button("Next Track") {
                    AppEnvironment.shared.playbackVM.skipNext()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
                
                Button("Previous Track") {
                    AppEnvironment.shared.playbackVM.skipPrevious()
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
                
                Divider()
                
                Button("Volume Up") {
                    AppEnvironment.shared.playbackVM.adjustVolume(by: 0.05)
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])
                
                Button("Volume Down") {
                    AppEnvironment.shared.playbackVM.adjustVolume(by: -0.05)
                }
                .keyboardShortcut(.downArrow, modifiers: [.command])
                
                Button("Mute") {
                    AppEnvironment.shared.playbackVM.toggleHardwareMute()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                
                Divider()
                
                Button(AppEnvironment.shared.playbackVM.isBitPerfect ? "Disable Bit-Perfect" : "Enable Bit-Perfect") {
                    AppEnvironment.shared.playbackVM.isBitPerfect.toggle()
                }
                
                Divider()
                
                Button("Equalizer Studio…") {
                    NotificationCenter.default.post(name: .openEqualizerStudio, object: nil)
                }
                .keyboardShortcut("e", modifiers: [.command])

                Button("Wi-Fi Remote…") {
                    NotificationCenter.default.post(name: .openRemoteSettings, object: nil)
                }
            }
        }
        
        WindowGroup("Playlist", id: "PlaylistEditor", for: Int64.self) { $playlistId in
            if let playlistId = playlistId {
                PlaylistEditorView(playlistId: playlistId, db: env.db)
                    .environmentObject(env.playlistManager)
                    .environmentObject(env.playbackVM)
                    .environmentObject(themeManager)
                    .preferredColorScheme(themeManager.themeMode.colorScheme)
                    .tint(themeManager.accentColor.color)
            }
        }
        .windowStyle(.titleBar) // Let Playlist windows have a title bar!
        .commands {
            // Remove default new-window command
            CommandGroup(replacing: .newItem) {}
        }

        WindowGroup(id: "MiniPlayer") {
            MiniPlayerView()
                .environmentObject(env.playbackVM)
                .environmentObject(env.playlistManager)
                .environmentObject(themeManager)
                .preferredColorScheme(themeManager.themeMode.colorScheme)
                .tint(themeManager.accentColor.color)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        
        MenuBarExtra("YM Pro", systemImage: "waveform") {
            MenuBarAppView()
                .environmentObject(env.playbackVM)
                .environmentObject(env.playlistManager)
                .environmentObject(themeManager)
                .preferredColorScheme(themeManager.themeMode.colorScheme)
                .tint(themeManager.accentColor.color)
        }
        .menuBarExtraStyle(.window)

        Settings {
            // macOS Settings window (Cmd+,)
            // Reuse the in-app settings view
            Text("Open Settings from the sidebar.")
                .frame(width: 300, height: 100)
        }
    }
}
