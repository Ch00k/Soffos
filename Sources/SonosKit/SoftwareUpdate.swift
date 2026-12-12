import Foundation

/// The household update a speaker is offered by `CheckForUpdate`. It names
/// the household's version; each speaker's own target comes from the
/// manifest (see `UpdateManifest.target`).
public struct UpdateItem: Equatable, Sendable {
    public let version: String
    public let manifestURL: String
    public let manifestRevision: String
    /// 1 for S1, 2 for S2.
    public let softwareGeneration: Int?
}

/// What a speaker's device description says about its software.
public struct SpeakerSoftware: Equatable, Sendable {
    /// e.g. `86.12-83150`.
    public let version: String
    /// From the hardware version, e.g. `1.20.1.6-2.1` -> model 20, submodel 1.
    public let model: Int
    public let submodel: Int
    /// 1 for S1, 2 for S2.
    public let softwareGeneration: Int?
}

/// A Sonos update manifest (`update.upm`).
public struct UpdateManifest: Equatable, Sendable {
    public struct Image: Equatable, Sendable {
        let model: Int
        let version: String
        let url: String
        let fromVersionMin: String?
        let fromVersionMax: String?
        let submodelMin: Int?
        let submodelMax: Int?
    }

    /// The household's version, sent back in `BeginSoftwareUpdate`.
    public let systemVersion: String
    let defaultVersion: String
    let baseURL: String
    let softwareGeneration: Int?
    let images: [Image]
    /// `(model, submodel)` pairs the manifest's own software generation
    /// supports, with a nil submodel for every submodel of a model. Nil when
    /// the manifest doesn't list them.
    let supportedModels: Set<SupportedModel>?

    struct SupportedModel: Hashable, Sendable {
        let model: Int
        let submodel: Int?
    }

    /// The version and URL the manifest targets for a speaker, or nil when it
    /// has none for it.
    ///
    /// The last image entry for the speaker's model whose `fromver` range
    /// includes its current version wins, and an entry for its submodel beats
    /// one for every submodel. Other models get the default version if the
    /// manifest supports them. The manifest targets nothing unless it and
    /// the speaker name the same software generation (S1 or S2), so an update
    /// never moves a speaker between S1 and S2.
    public func target(for speaker: SpeakerSoftware) -> (version: String, url: String)? {
        guard let softwareGeneration, speaker.softwareGeneration == softwareGeneration else { return nil }

        var target: (version: String, url: String)?
        let supported = supportedModels.map {
            $0.contains(SupportedModel(model: speaker.model, submodel: speaker.submodel))
                || $0.contains(SupportedModel(model: speaker.model, submodel: nil))
        } ?? true
        if supported { target = (defaultVersion, baseURL) }

        let current = SoftwareVersion(speaker.version)
        var submodelMatched = false
        for image in images where image.model == speaker.model {
            if let min = image.fromVersionMin.flatMap(SoftwareVersion.init) {
                guard let current, current >= min else { continue }
            }
            if let max = image.fromVersionMax.flatMap(SoftwareVersion.init) {
                guard let current, current <= max else { continue }
            }
            if let submodelMin = image.submodelMin {
                let submodelMax = image.submodelMax ?? submodelMin
                guard submodelMin <= speaker.submodel, speaker.submodel <= submodelMax else { continue }
                submodelMatched = true
            } else if submodelMatched {
                continue
            }
            target = (image.version, image.url)
        }
        return target
    }
}

/// The hosts Sonos serves update manifests and firmware from.
enum SonosUpdateServer {
    static let hosts: Set<String> = ["update.sonos.com", "update-firmware.sonos.com"]

    /// Whether `url` is an HTTP or HTTPS URL on one of `hosts`.
    static func isTrusted(_ url: String) -> Bool {
        guard let components = URLComponents(string: url), let host = components.host?.lowercased(),
              ["http", "https"].contains(components.scheme?.lowercased() ?? "")
        else { return false }
        return hosts.contains(host)
    }
}

/// A Sonos software version such as `86.12-83150`, ordered by major, minor
/// and build.
public struct SoftwareVersion: Comparable, Sendable {
    let parts: [Int]

    public init?(_ string: String) {
        let numbers = string.split(whereSeparator: { $0 == "." || $0 == "-" }).compactMap { Int($0) }
        guard numbers.count == 3 else { return nil }
        parts = numbers
    }

    public static func < (a: SoftwareVersion, b: SoftwareVersion) -> Bool {
        a.parts.lexicographicallyPrecedes(b.parts)
    }
}

/// A software update a speaker can install.
public struct SpeakerUpdate: Equatable, Sendable {
    public let installedVersion: String
    public let version: String
    /// Passed to the speaker as `UpdateURL`.
    public let url: String
    /// The household's version and manifest revision, passed to the speaker
    /// as `ExtraOptions` the way the Sonos app does.
    public let systemVersion: String
    public let manifestRevision: String

    /// The update `manifest` targets for a speaker running `software`. Nil
    /// when the speaker is up to date, on a newer build (such as a beta), the
    /// manifest has nothing for it, or the update isn't on a Sonos update
    /// server. A speaker whose description gives no software generation is
    /// taken to be on the one it reports in `item`.
    public init?(manifest: UpdateManifest, item: UpdateItem, software: SpeakerSoftware) {
        let speaker = SpeakerSoftware(
            version: software.version,
            model: software.model,
            submodel: software.submodel,
            softwareGeneration: software.softwareGeneration ?? item.softwareGeneration
        )
        guard let target = manifest.target(for: speaker),
              SonosUpdateServer.isTrusted(target.url),
              let installed = SoftwareVersion(software.version),
              let latest = SoftwareVersion(target.version),
              latest > installed
        else { return nil }

        installedVersion = software.version
        version = target.version
        url = target.url
        systemVersion = manifest.systemVersion
        manifestRevision = item.manifestRevision
    }
}

extension SonosClient {
    /// The household update the speaker is offered, after it asked the
    /// update server. Nil when it offers none.
    public func checkForUpdate(_ speaker: SonosSpeaker) async throws -> UpdateItem? {
        let out = try await soap.call(speaker.baseURL, .zoneGroupTopology, "CheckForUpdate", [
            "UpdateType": "Software", "CachedOnly": "0", "Version": "",
        ], timeout: 30)
        return try out["UpdateItem"].flatMap(SoftwareUpdateParsing.updateItem)
    }

    /// The speaker's software version, model and software generation.
    public func software(of speaker: SonosSpeaker) async throws -> SpeakerSoftware {
        try SoftwareUpdateParsing.speakerSoftware(try await deviceDescription(speaker))
    }

    /// Downloads and parses an update manifest. Sonos serves the same
    /// manifests over HTTPS as over the HTTP URLs speakers report. Only
    /// manifests on a Sonos update server are fetched: the URL comes from
    /// any device on the local network that answers as a speaker.
    public func manifest(at url: String) async throws -> UpdateManifest {
        guard SonosUpdateServer.isTrusted(url), var components = URLComponents(string: url) else {
            throw SonosError.invalidResponse("Update manifest isn't on a Sonos update server: \(url)")
        }
        components.scheme = "https"
        guard let httpsURL = components.url else { throw SonosError.invalidResponse("Bad manifest URL \(url)") }

        var request = URLRequest(url: httpsURL)
        request.timeoutInterval = 30
        let (data, response) = try await soap.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw SonosError.http(action: "update manifest", status: status) }
        guard let finalURL = response.url?.absoluteString, SonosUpdateServer.isTrusted(finalURL) else {
            throw SonosError.invalidResponse("Update manifest redirected off the Sonos update servers")
        }

        return try SoftwareUpdateParsing.manifest(String(decoding: data, as: UTF8.self), url: url)
    }

    /// Starts installing `update` on this one speaker, with the arguments
    /// the Sonos app sends. The speaker downloads the update, installs it
    /// and restarts.
    public func beginSoftwareUpdate(_ speaker: SonosSpeaker, _ update: SpeakerUpdate) async throws {
        try await soap.call(speaker.baseURL, .zoneGroupTopology, "BeginSoftwareUpdate", [
            "UpdateURL": update.url,
            "Flags": "2",
            "ExtraOptions": "system_version=\(update.systemVersion),updateID=\(update.manifestRevision)",
        ], timeout: 30)
    }

    func deviceDescription(_ speaker: SonosSpeaker) async throws -> String {
        var request = URLRequest(url: speaker.baseURL.appendingPathComponent("xml/device_description.xml"))
        request.timeoutInterval = 6

        let (data, response) = try await soap.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw SonosError.http(action: "device description", status: status)
        }

        return String(decoding: data, as: UTF8.self)
    }
}

enum SoftwareUpdateParsing {
    /// Parses the `UpdateItem` of a `CheckForUpdate` response. Nil when it
    /// offers no update.
    static func updateItem(_ xml: String) throws -> UpdateItem? {
        guard !xml.isEmpty else { return nil }
        guard let item = try XMLDocument(xmlString: xml).rootElement() else { return nil }

        func attr(_ name: String) -> String? {
            item.attribute(forName: name)?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }
        // The revision is sent back in `BeginSoftwareUpdate`, so an item
        // without one can't be installed the way the Sonos app does it.
        guard let version = attr("Version"), let manifestURL = attr("ManifestURL"),
              let manifestRevision = attr("ManifestRevision")
        else { return nil }

        return UpdateItem(
            version: version,
            manifestURL: manifestURL,
            manifestRevision: manifestRevision,
            softwareGeneration: attr("Swgen").flatMap { Int($0) }
        )
    }

    static func speakerSoftware(_ xml: String) throws -> SpeakerSoftware {
        let doc = try XMLDocument(xmlString: xml)
        guard let device = try doc.nodes(forXPath: "/*[local-name()='root']/*[local-name()='device']").first,
              let version = XML.text(device, "softwareVersion"),
              let hardware = XML.text(device, "hardwareVersion")
        else {
            throw SonosError.invalidResponse("device description had no software or hardware version")
        }

        // `1.20.1.6-2.1`: the second and third numbers are the model and submodel.
        let numbers = (hardware.split(separator: "-").first ?? "").split(separator: ".").compactMap { Int($0) }
        guard numbers.count >= 3 else { throw SonosError.invalidResponse("Unexpected hardware version \(hardware)") }

        return SpeakerSoftware(
            version: version,
            model: numbers[1],
            submodel: numbers[2],
            softwareGeneration: XML.text(device, "swGen").flatMap { Int($0) }
        )
    }

    /// Parses a manifest downloaded from `url`. Relative URLs in it, such as
    /// a `base_url` of `^90.0-77070`, are resolved against `url`.
    static func manifest(_ xml: String, url: String) throws -> UpdateManifest {
        let doc = try XMLDocument(xmlString: xml)
        guard let root = doc.rootElement(), root.name == "update_manifest" else {
            throw SonosError.invalidResponse("Update manifest has no update_manifest element")
        }

        func attr(_ element: XMLElement, _ name: String) -> String? { element.attribute(forName: name)?.stringValue }
        // URLs stay strings: the speaker gets them exactly as written,
        // including the `^` that URL would percent-encode.
        func resolve(_ value: String) -> String {
            guard !value.hasPrefix("http://"), !value.hasPrefix("https://"),
                  let slash = url.lastIndex(of: "/") else { return value }
            return String(url[...slash]) + value
        }

        guard let systemVersion = attr(root, "system_version"),
              let defaultVersion = attr(root, "default_version"),
              let baseURL = attr(root, "base_url")
        else {
            throw SonosError.invalidResponse("Update manifest has no system version, default version or base URL")
        }
        let generation = attr(root, "swgen")

        let images: [UpdateManifest.Image] = try doc.nodes(forXPath: "//image").compactMap { node in
            guard let image = node as? XMLElement,
                  let model = attr(image, "model").flatMap({ Int($0) }),
                  let version = attr(image, "version"),
                  // Entries for a processor architecture or a component
                  // aren't for speakers.
                  (attr(image, "arch") ?? "default") == "default", attr(image, "component") == nil
            else { return nil }

            let text = image.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return UpdateManifest.Image(
                model: model,
                version: version,
                url: text.isEmpty ? resolve(baseURL) : resolve(text),
                fromVersionMin: attr(image, "fromver_min"),
                fromVersionMax: attr(image, "fromver_max"),
                submodelMin: attr(image, "submodel_min").flatMap { Int($0) },
                submodelMax: attr(image, "submodel_max").flatMap { Int($0) }
            )
        }

        let modelList = try doc.nodes(forXPath: "//model_list").compactMap { $0 as? XMLElement }
            .first { generation != nil && attr($0, "swgen") == generation }
        let supportedModels = modelList.map { list in
            Set((list.stringValue ?? "").split(separator: ",").compactMap { entry -> UpdateManifest.SupportedModel? in
                let parts = entry.trimmingCharacters(in: .whitespaces).split(separator: ".")
                guard let model = parts.first.flatMap({ Int($0) }) else { return nil }
                return UpdateManifest.SupportedModel(model: model, submodel: parts.count > 1 ? Int(parts[1]) : nil)
            })
        }

        return UpdateManifest(
            systemVersion: systemVersion,
            defaultVersion: defaultVersion,
            baseURL: resolve(baseURL),
            softwareGeneration: generation.flatMap { Int($0) },
            images: images,
            supportedModels: supportedModels
        )
    }
}
