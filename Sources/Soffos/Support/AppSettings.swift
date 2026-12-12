import Foundation
import Observation
import SonosKit

/// User settings and playlist usage, persisted as JSON in
/// ~/Library/Application Support/<app name>.
@Observable
@MainActor
final class AppSettings {
    var spotifyClientID: String = "" { didSet { save() } }
    /// The Spotify service number that last worked on Sonos, tried first next time.
    var spotifyRegion: SpotifyOnSonos.Region = .global { didSet { save() } }
    var lastGroupID: String? { didSet { save() } }
    /// How often each playlist was played from Soffos, by playlist URI.
    var playlistPlays: [String: Int] = [:] { didSet { save() } }
    /// How many tracks were added to each playlist from Soffos, by playlist URI.
    var playlistAdditions: [String: Int] = [:] { didSet { save() } }
    /// Speaker updates that were started, or may have been, and haven't
    /// finished, by speaker ID. Kept across launches so a speaker that is
    /// still updating is never sent the update again.
    var startedSpeakerUpdates: [String: StartedSpeakerUpdate] = [:] { didSet { save() } }

    struct StartedSpeakerUpdate: Codable, Equatable {
        /// The version the speaker is updating to.
        var version: String
        var startedAt: Date
    }

    @ObservationIgnored private var loading = false

    private struct Stored: Codable {
        var spotifyClientID: String?
        var spotifyRegion: SpotifyOnSonos.Region?
        var lastGroupID: String?
        var playlistPlays: [String: Int]?
        var playlistAdditions: [String: Int]?
        var startedSpeakerUpdates: [String: StartedSpeakerUpdate]?
    }

    private static var fileURL: URL {
        AppIdentity.supportDirectory.appendingPathComponent("settings.json")
    }

    init() {
        loading = true
        defer { loading = false }
        guard let data = try? Data(contentsOf: Self.fileURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return }
        spotifyClientID = stored.spotifyClientID ?? ""
        spotifyRegion = stored.spotifyRegion ?? .global
        lastGroupID = stored.lastGroupID
        playlistPlays = stored.playlistPlays ?? [:]
        playlistAdditions = stored.playlistAdditions ?? [:]
        startedSpeakerUpdates = stored.startedSpeakerUpdates ?? [:]
    }

    private func save() {
        guard !loading else { return }
        try? write()
    }

    /// Writes the settings to disk. `save` ignores failures; call this where
    /// a setting must be on disk before going on.
    func write() throws {
        let stored = Stored(
            spotifyClientID: spotifyClientID.trimmingCharacters(in: .whitespacesAndNewlines),
            spotifyRegion: spotifyRegion,
            lastGroupID: lastGroupID,
            playlistPlays: playlistPlays,
            playlistAdditions: playlistAdditions,
            startedSpeakerUpdates: startedSpeakerUpdates
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(stored).write(to: Self.fileURL, options: .atomic)
    }
}
