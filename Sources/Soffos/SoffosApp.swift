import AppKit
import Sparkle
import SwiftUI

@main
struct SoffosApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settings: AppSettings
    @State private var sonos: SonosStore
    @State private var spotify: SpotifyStore
    @State private var speakerUpdates: SpeakerUpdateStore
    /// Checks for and installs new releases. Dev builds have no update feed,
    /// so they don't get one.
    private let updater = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil
        ? nil
        : SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    init() {
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 256 << 20)
        let settings = AppSettings()
        let log = AppLog()
        let spotify = SpotifyStore(settings: settings, log: log)
        _settings = State(initialValue: settings)
        _sonos = State(initialValue: SonosStore(settings: settings, log: log) { uri, shuffled in
            await spotify.startTrack(of: uri, shuffled: shuffled)
        })
        _spotify = State(initialValue: spotify)
        _speakerUpdates = State(initialValue: SpeakerUpdateStore(settings: settings, log: log))
    }

    var body: some Scene {
        Window(AppIdentity.name, id: "main") {
            RootView()
                .environment(settings)
                .environment(sonos)
                .environment(spotify)
                .task {
                    let sonos = sonos
                    appDelegate.beforeQuit = { await sonos.unsubscribeAll() }
                    sonos.start()
                    await spotify.restore()
                }
                // Once the speakers are found after launch.
                .task(id: sonos.groups.isEmpty) {
                    guard !sonos.groups.isEmpty else { return }
                    speakerUpdates.check(sonos.allPlayers)
                }
        }
        .defaultSize(width: MainWindow.mainMinimumWidth, height: MainWindow.minimumHeight)
        .commands {
            CommandGroup(after: .appInfo) {
                if let updater {
                    Button("Check for Updates…") { updater.checkForUpdates(nil) }
                }
            }
        }

        Settings {
            SettingsView()
                .environment(settings)
                .environment(sonos)
                .environment(spotify)
                .environment(speakerUpdates)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Cleanup to run before quitting (cancelling Sonos event subscriptions).
    @MainActor var beforeQuit: (@Sendable @MainActor () async -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let beforeQuit else { return .terminateNow }
        self.beforeQuit = nil
        Task { @MainActor in
            // Don't let an unreachable speaker hold up quitting.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await beforeQuit() }
                group.addTask { try? await Task.sleep(for: .seconds(2)) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare binary (`swift run`) instead of the .app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
