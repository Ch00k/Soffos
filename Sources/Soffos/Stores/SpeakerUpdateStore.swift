import Foundation
import Observation
import SonosKit

/// Checks every speaker for a software update and installs the updates.
///
/// A speaker that was sent an update, or may have been, is never sent it
/// again until it reports the new version or `installTimeout` has passed:
/// repeated calls can leave a speaker's update manager stuck until it is
/// power-cycled. Those speakers are kept in `AppSettings`, written to disk
/// before the call, so this holds across launches too.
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
        /// The attempt, as recorded in `AppSettings`.
        let attempt: AppSettings.StartedSpeakerUpdate

        var id: String { speaker.id }
        var version: String { attempt.version }
    }

    /// True once a check of the current speakers has finished.
    private(set) var checked = false
    private(set) var checking = false
    /// True while updates are being sent to the speakers.
    private(set) var installing = false
    private(set) var pending: [Pending] = []
    private(set) var updating: [Updating] = []
    /// What went wrong in the last check.
    private(set) var checkProblem: String?
    /// What went wrong with the updates since the user last opened Settings
    /// or asked for a check.
    private(set) var installProblem: String?

    /// How long speakers get to install an update and restart.
    static let installTimeout: TimeInterval = 30 * 60

    private let client = SonosClient()
    private let settings: AppSettings
    private let log: AppLog
    /// The speakers of the latest check request, until a check takes them.
    @ObservationIgnored private var requestedRooms: [SonosPlayer]?
    /// The speakers of the latest check request, for the check that follows
    /// the updates.
    @ObservationIgnored private var knownRooms: [SonosPlayer] = []
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?

    init(settings: AppSettings, log: AppLog) {
        self.settings = settings
        self.log = log
    }

    /// Checks the speakers of `rooms`. A request during a check, or while
    /// updates are being sent, is run after it with the latest rooms. The
    /// check belongs to the store, so closing the view that asked doesn't cut
    /// it short.
    func check(_ rooms: [SonosPlayer]) {
        requestedRooms = rooms
        knownRooms = rooms
        guard checkTask == nil, !installing else { return }

        checkTask = Task {
            while let rooms = requestedRooms, !installing {
                requestedRooms = nil
                await checkNow(rooms)
            }
            checkTask = nil
        }
    }

    /// Drops what went wrong with earlier updates, once the user has seen it.
    func clearInstallProblem() {
        installProblem = nil
    }

    /// Starts the pending updates of the speakers in `rooms`, then follows
    /// them until each speaker reports its new version.
    func install(_ rooms: [SonosPlayer]) {
        let current = Set(rooms.flatMap(\.speakers).map(\.id))
        let items = pending.filter { current.contains($0.speaker.id) }
        guard checkTask == nil, !installing, !items.isEmpty else { return }

        installing = true
        installProblem = nil
        Task { await installNow(items) }
    }

    private func checkNow(_ rooms: [SonosPlayer]) async {
        let speakers = rooms.flatMap { room in room.speakers.map { (speaker: $0, roomName: room.roomName) } }
        // A restarting speaker drops out of the room list, so its update is
        // followed until it reports its version or runs out of time.
        let ids = Set(speakers.map(\.speaker.id))
        let absent = updating.filter { !ids.contains($0.id) && settings.startedSpeakerUpdates[$0.id] == $0.attempt }
        guard !speakers.isEmpty else {
            checked = false
            pending = []
            updating = absent
            return
        }
        checking = true
        defer { checking = false }

        var found: [Pending] = []
        var stillUpdating = absent
        var failed: [String] = []
        var undetermined: [String] = []
        var manifests: [String: UpdateManifest] = [:]
        for (speaker, roomName) in speakers {
            do {
                if let started = settings.startedSpeakerUpdates[speaker.id] {
                    let item = Updating(speaker: speaker, roomName: roomName, attempt: started)
                    if await isStillUpdating(item) {
                        stillUpdating.append(item)
                        continue
                    }
                }

                guard let item = try await client.checkForUpdate(speaker) else { continue }
                let software = try await client.software(of: speaker)
                // Without its software generation (S1 or S2) a speaker gets
                // no target, which mustn't read as up to date.
                guard software.softwareGeneration != nil else {
                    log.error("\(roomName) (\(speaker.host)) doesn't report its software generation")
                    undetermined.append(roomName)
                    continue
                }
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
        var problems: [String] = []
        if !failed.isEmpty { problems.append("Couldn't check \(Self.list(failed)) for updates.") }
        if !undetermined.isEmpty { problems.append("Couldn't tell whether \(Self.list(undetermined)) can be updated.") }
        checkProblem = problems.isEmpty ? nil : problems.joined(separator: " ")
        checked = true
        log.info("Update check: \(found.count) of \(speakers.count) speakers can be updated, \(stillUpdating.count) updating")
        watchUpdates()
    }

    private func installNow(_ items: [Pending]) async {
        var started: [Updating] = []
        var unsaved: [String] = []
        var refused: [String] = []
        for item in items {
            let speaker = item.speaker
            let attempt = AppSettings.StartedSpeakerUpdate(version: item.update.version, startedAt: Date())
            // On disk before the call: a timeout or dropped connection can
            // come after the speaker has accepted it.
            settings.startedSpeakerUpdates[speaker.id] = attempt
            do {
                try settings.write()
            } catch {
                settings.startedSpeakerUpdates[speaker.id] = nil
                log.error("Didn't update \(item.roomName) (\(speaker.host)): settings can't be saved: \(error.localizedDescription)")
                unsaved.append(item.roomName)
                continue
            }

            let updating = Updating(speaker: speaker, roomName: item.roomName, attempt: attempt)
            do {
                try await client.beginSoftwareUpdate(speaker, item.update)
                log.info("Updating \(item.roomName) (\(speaker.host)) from \(item.update.installedVersion) to \(item.update.version)")
                started.append(updating)
            } catch let error as SonosError where error.upnpCode != nil {
                // A SOAP fault: the speaker refused the update.
                settings.startedSpeakerUpdates[speaker.id] = nil
                log.error("\(item.roomName) (\(speaker.host)) refused the update: \(error.localizedDescription)")
                refused.append(item.roomName)
            } catch {
                log.error("Update of \(item.roomName) (\(speaker.host)) may not have started: \(error.localizedDescription)")
                started.append(updating)
            }
        }

        pending.removeAll { pending in items.contains { $0.id == pending.id } }
        updating += started
        if !unsaved.isEmpty { report("Couldn't update \(Self.list(unsaved)): Soffos can't save its settings.") }
        if !refused.isEmpty { report("Couldn't start updating \(Self.list(refused)).") }
        installing = false
        // Also runs a check requested while the updates were being sent, and
        // starts following the updates.
        check(knownRooms)
    }

    /// Polls the updating speakers until each runs its new version or runs
    /// out of time, then checks again.
    private func watchUpdates() {
        guard watchTask == nil, !updating.isEmpty else { return }

        watchTask = Task {
            while !updating.isEmpty {
                try? await Task.sleep(for: .seconds(15))
                var done: [Updating] = []
                for item in updating {
                    if await !isStillUpdating(item) { done.append(item) }
                }
                updating.removeAll { done.contains($0) }
            }
            watchTask = nil
            check(knownRooms)
        }
    }

    /// Whether a speaker that was sent an update is still installing it.
    /// Forgets the update once the speaker runs its version or
    /// `installTimeout` has passed. A speaker that doesn't answer is taken to
    /// be restarting. An attempt replaced by a newer one is no longer this
    /// item's to settle.
    private func isStillUpdating(_ item: Updating) async -> Bool {
        let started = item.attempt
        guard settings.startedSpeakerUpdates[item.speaker.id] == started else { return false }

        let finished = (try? await client.software(of: item.speaker).version) == started.version
        let expired = Date().timeIntervalSince(started.startedAt) > Self.installTimeout
        guard finished || expired else { return true }
        // Another check may have settled it, and a retry started, meanwhile.
        guard settings.startedSpeakerUpdates[item.speaker.id] == started else { return false }

        settings.startedSpeakerUpdates[item.speaker.id] = nil
        if finished {
            log.info("\(item.roomName) (\(item.speaker.host)) now runs \(started.version)")
        } else {
            log.error("\(item.roomName) (\(item.speaker.host)) didn't reach \(started.version) in time")
            let minutes = Int(Self.installTimeout / 60)
            report("\(item.roomName) still isn't updated after \(minutes) minutes. See the status in the Sonos app.")
        }
        return false
    }

    private func report(_ problem: String) {
        guard installProblem?.contains(problem) != true else { return }
        installProblem = [installProblem, problem].compactMap { $0 }.joined(separator: " ")
    }

    /// "Bedroom" or "Bedroom and Living Room", each room once.
    private static func list(_ rooms: [String]) -> String {
        var unique: [String] = []
        for room in rooms where !unique.contains(room) { unique.append(room) }
        return ListFormatter.localizedString(byJoining: unique)
    }
}
