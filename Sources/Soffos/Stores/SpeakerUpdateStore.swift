import Foundation
import Observation
import SonosKit

/// Checks every speaker for a software update and installs the updates.
///
/// A speaker that was sent an update, or may have been, is never sent it
/// again until it reports the new version or `installTimeout` has passed:
/// repeated calls can leave a speaker's update manager stuck until it is
/// power-cycled. Those speakers are kept in `AppSettings`, so this holds
/// across launches too.
@Observable
@MainActor
final class SpeakerUpdateStore {
    /// An update one speaker can install.
    struct Pending: Identifiable, Equatable {
        let speaker: SonosSpeaker
        let roomName: String
        let update: SpeakerUpdate

        var id: String { speaker.id }
    }

    /// A speaker installing an update.
    struct Updating: Identifiable, Equatable {
        let speaker: SonosSpeaker
        let roomName: String
        let version: String

        var id: String { speaker.id }
    }

    /// True once a check of the current speakers has finished.
    private(set) var checked = false
    private(set) var checking = false
    /// True while updates this run started are being installed.
    private(set) var installing = false
    private(set) var pending: [Pending] = []
    private(set) var updating: [Updating] = []
    /// What went wrong in the last check.
    private(set) var checkProblem: String?
    /// What went wrong in the last installation.
    private(set) var installProblem: String?

    /// How long speakers get to install an update and restart.
    static let installTimeout: TimeInterval = 30 * 60

    private let client = SonosClient()
    private let settings: AppSettings
    private let log: AppLog
    /// The speakers of the latest check request, until a check takes them.
    @ObservationIgnored private var requestedRooms: [SonosPlayer]?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    init(settings: AppSettings, log: AppLog) {
        self.settings = settings
        self.log = log
    }

    /// Checks the speakers of `rooms`. A request during a check is run after
    /// it, with the latest rooms. The check belongs to the store, so closing
    /// the view that asked doesn't cut it short.
    func check(_ rooms: [SonosPlayer]) {
        requestedRooms = rooms
        guard checkTask == nil, !installing else { return }

        checkTask = Task {
            while let rooms = requestedRooms, !installing {
                requestedRooms = nil
                await checkNow(rooms)
            }
            checkTask = nil
        }
    }

    /// Starts every pending update and waits until each speaker reports its
    /// new version, then checks again.
    func install(_ rooms: [SonosPlayer]) {
        guard checkTask == nil, !installing, !pending.isEmpty else { return }
        Task { await installNow(rooms) }
    }

    private func checkNow(_ rooms: [SonosPlayer]) async {
        let speakers = rooms.flatMap { room in room.speakers.map { (speaker: $0, roomName: room.roomName) } }
        guard !speakers.isEmpty else {
            checked = false
            return
        }
        checking = true
        defer { checking = false }

        var found: [Pending] = []
        var stillUpdating: [Updating] = []
        var failed: [String] = []
        var manifests: [String: UpdateManifest] = [:]
        for (speaker, roomName) in speakers {
            do {
                if let started = settings.startedSpeakerUpdates[speaker.id] {
                    if await isStillUpdating(speaker, roomName: roomName, to: started) {
                        stillUpdating.append(Updating(speaker: speaker, roomName: roomName, version: started.version))
                        continue
                    }
                }

                guard let item = try await client.checkForUpdate(speaker) else { continue }
                let software = try await client.software(of: speaker)
                let manifest: UpdateManifest
                if let cached = manifests[item.manifestURL] {
                    manifest = cached
                } else {
                    manifest = try await client.manifest(at: item.manifestURL)
                    manifests[item.manifestURL] = manifest
                }

                if let update = SpeakerUpdate(manifest: manifest, item: item, software: software) {
                    found.append(Pending(speaker: speaker, roomName: roomName, update: update))
                }
            } catch {
                log.error("Update check for \(roomName) (\(speaker.host)): \(error.localizedDescription)")
                failed.append(roomName)
            }
        }

        pending = found
        updating = stillUpdating
        checkProblem = failed.isEmpty ? nil : "Couldn't check \(Self.list(failed)) for updates."
        checked = true
        log.info("Update check: \(found.count) of \(speakers.count) speakers can be updated, \(stillUpdating.count) updating")
    }

    /// Whether a speaker that was sent an update is still installing it.
    /// Forgets the update once the speaker runs its version or
    /// `installTimeout` has passed. A speaker that doesn't answer is taken to
    /// be restarting.
    private func isStillUpdating(_ speaker: SonosSpeaker, roomName: String,
                                 to started: AppSettings.StartedSpeakerUpdate) async -> Bool {
        let finished = (try? await client.software(of: speaker).version) == started.version
        let expired = Date().timeIntervalSince(started.startedAt) > Self.installTimeout
        guard finished || expired else { return true }

        settings.startedSpeakerUpdates[speaker.id] = nil
        log.info(finished
            ? "\(roomName) (\(speaker.host)) now runs \(started.version)"
            : "\(roomName) (\(speaker.host)) didn't reach \(started.version) in time")
        return false
    }

    private func installNow(_ rooms: [SonosPlayer]) async {
        installing = true
        installProblem = nil

        var started: [Updating] = []
        var refused: [String] = []
        for item in pending {
            let update = Updating(speaker: item.speaker, roomName: item.roomName, version: item.update.version)
            // Recorded before the call: a timeout or dropped connection can
            // come after the speaker has accepted it.
            settings.startedSpeakerUpdates[item.speaker.id] = .init(version: item.update.version, startedAt: Date())
            do {
                try await client.beginSoftwareUpdate(item.speaker, item.update)
                log.info("Updating \(item.roomName) (\(item.speaker.host)) from \(item.update.installedVersion) to \(item.update.version)")
                started.append(update)
            } catch let error as SonosError where error.upnpCode != nil {
                // A SOAP fault: the speaker refused the update.
                settings.startedSpeakerUpdates[item.speaker.id] = nil
                log.error("\(item.roomName) (\(item.speaker.host)) refused the update: \(error.localizedDescription)")
                refused.append(item.roomName)
            } catch {
                log.error("Update of \(item.roomName) (\(item.speaker.host)) may not have started: \(error.localizedDescription)")
                started.append(update)
            }
        }
        pending = []
        updating = started

        let unfinished = await waitForNewVersions(started)
        installing = false
        await checkNow(requestedRooms ?? rooms)
        requestedRooms = nil

        var problems: [String] = []
        if !refused.isEmpty { problems.append("Couldn't start updating \(Self.list(refused)).") }
        let names = Self.unique(unfinished.map(\.roomName))
        if !names.isEmpty {
            let verb = names.count == 1 ? "still isn't" : "still aren't"
            let minutes = Int(Self.installTimeout / 60)
            problems.append("\(ListFormatter.localizedString(byJoining: names)) \(verb) updated after \(minutes) minutes. See the status in the Sonos app.")
        }
        installProblem = problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    /// Polls the speakers until each runs its new version, and returns those
    /// that don't within `installTimeout`. A speaker doesn't answer while it
    /// restarts.
    private func waitForNewVersions(_ started: [Updating]) async -> [Updating] {
        var remaining = started
        let deadline = Date().addingTimeInterval(Self.installTimeout)
        while !remaining.isEmpty, Date() < deadline {
            try? await Task.sleep(for: .seconds(15))

            var stillUpdating: [Updating] = []
            for item in remaining {
                if (try? await client.software(of: item.speaker).version) == item.version {
                    settings.startedSpeakerUpdates[item.speaker.id] = nil
                    log.info("\(item.roomName) (\(item.speaker.host)) now runs \(item.version)")
                } else {
                    stillUpdating.append(item)
                }
            }
            remaining = stillUpdating
            updating = stillUpdating
        }
        return remaining
    }

    /// "Bedroom" or "Bedroom and Living Room", each room once.
    private static func list(_ rooms: [String]) -> String {
        ListFormatter.localizedString(byJoining: unique(rooms))
    }

    private static func unique(_ names: [String]) -> [String] {
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        return unique
    }
}
