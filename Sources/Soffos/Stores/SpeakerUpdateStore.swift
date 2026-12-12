import Foundation
import Observation
import SonosKit

/// Checks every speaker for a software update and installs the updates.
@Observable
@MainActor
final class SpeakerUpdateStore {
    enum Status: Equatable {
        case idle, checking, checked, installing
    }

    /// An update one speaker can install.
    struct Pending: Identifiable, Equatable {
        let speaker: SonosSpeaker
        let roomName: String
        let update: SpeakerUpdate

        var id: String { speaker.id }
    }

    private(set) var status: Status = .idle
    private(set) var pending: [Pending] = []
    /// What went wrong in the last check or installation.
    private(set) var problem: String?

    /// How long speakers get to install an update and restart.
    static let installTimeout: TimeInterval = 30 * 60

    private let client = SonosClient()
    private let log: AppLog

    init(log: AppLog) {
        self.log = log
    }

    /// Asks every speaker of `rooms` which update it is offered. Speakers in
    /// one household share a manifest, so it is downloaded once.
    func check(_ rooms: [SonosPlayer]) async {
        guard status != .checking, status != .installing else { return }
        status = .checking
        defer { if status == .checking { status = .checked } }

        var found: [Pending] = []
        var failed: [String] = []
        var manifests: [String: UpdateManifest] = [:]
        for room in rooms {
            for speaker in room.speakers {
                do {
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
                        found.append(Pending(speaker: speaker, roomName: room.roomName, update: update))
                    }
                } catch {
                    log.error("Update check for \(room.roomName) (\(speaker.host)): \(error.localizedDescription)")
                    failed.append(room.roomName)
                }
            }
        }

        pending = found
        problem = failed.isEmpty ? nil : "Couldn't check \(Self.list(failed)) for updates."
        log.info("Update check: \(found.count) of \(rooms.flatMap(\.speakers).count) speakers can be updated")
    }

    /// Starts every pending update, then waits until each speaker reports
    /// its new version.
    func install(_ rooms: [SonosPlayer]) async {
        guard status == .checked, !pending.isEmpty else { return }
        status = .installing

        var started: [Pending] = []
        var failed: [String] = []
        for item in pending {
            do {
                try await client.beginSoftwareUpdate(item.speaker, item.update)
                log.info("Updating \(item.roomName) (\(item.speaker.host)) from \(item.update.installedVersion) to \(item.update.version)")
                started.append(item)
            } catch {
                log.error("Update of \(item.roomName) (\(item.speaker.host)) didn't start: \(error.localizedDescription)")
                failed.append(item.roomName)
            }
        }

        let unfinished = await waitForNewVersions(started)
        status = .checked
        await check(rooms)

        var problems: [String] = []
        if !failed.isEmpty { problems.append("Couldn't start updating \(Self.list(failed)).") }
        if !unfinished.isEmpty {
            let rooms = Set(unfinished.map(\.roomName))
            let verb = rooms.count == 1 ? "still isn't" : "still aren't"
            problems.append("\(Self.list(unfinished.map(\.roomName))) \(verb) updated after 30 minutes. See the status in the Sonos app.")
        }
        if !problems.isEmpty { problem = ([problem].compactMap { $0 } + problems).joined(separator: " ") }
    }

    /// Polls the speakers until each runs its new version, and returns those
    /// that don't within `installTimeout`. A speaker doesn't answer while it
    /// restarts.
    private func waitForNewVersions(_ updating: [Pending]) async -> [Pending] {
        var remaining = updating
        let deadline = Date().addingTimeInterval(Self.installTimeout)
        while !remaining.isEmpty, Date() < deadline {
            try? await Task.sleep(for: .seconds(15))

            var stillUpdating: [Pending] = []
            for item in remaining {
                let version = try? await client.software(of: item.speaker).version
                if version == item.update.version {
                    log.info("\(item.roomName) (\(item.speaker.host)) now runs \(item.update.version)")
                } else {
                    stillUpdating.append(item)
                }
            }
            remaining = stillUpdating
        }
        return remaining
    }

    /// "Bedroom" or "Bedroom and Living Room", each room once.
    private static func list(_ rooms: [String]) -> String {
        var unique: [String] = []
        for room in rooms where !unique.contains(room) { unique.append(room) }
        return ListFormatter.localizedString(byJoining: unique)
    }
}
