import Foundation
import Testing
@testable import SonosKit

@Suite struct SoftwareUpdateTests {
    static let manifestURL = "http://update.sonos.com/releases/ga1/2f969ef5e2864b9db12b651238a60e1b/update.upm"

    /// A trimmed copy of the production S2 manifest of December 2026: the
    /// Play:1 (model 20) entries and one model with submodel entries.
    static let manifestXML = """
    <?xml version="1.0"?>
    <update_manifest version="1.1"
                     revision="2927e9d9-46f0-469e-8ac0-bebd22dde730"
                     system_version="98.1-83231"
                     default_version="98.1-83231"
                     base_url="http://update-firmware.sonos.com/firmware/products/players/cep25/prod/98.1-83231-5436DF1B5D79FDCA-RC-2/^98.1-83231"
                     sys_flags="0x1"
                     swgen="2"
                     sonos_version="27.5">
      <supported_models>
        <model_list swgen="2">8,9,12,13,14,17.3,17.5,20,21,22,23,24,25,26,27,28,29,30,32,33,34,35,36,37,38,40,41,42,44,46,49,51,52,53</model_list>
        <model_list swgen="1">1.3,1.16,2,3,4,5.0,6,7,8,9,10,11,12,13,14,16.2,16.3,16.4,16.5,17,20,21,22,23,24,25,26.1,28.1,29</model_list>
      </supported_models>
      <update_list>
        <image model="3" submodel_min="2" submodel_max="2" version="64.3-21150">http://update-firmware.sonos.com/firmware/Prod/64.3-21150-v13.2.3-hkzgqn-LR-1/64.3-21150-1-3.exe</image>
        <image model="3" version="90.0-77070">http://update-firmware.sonos.com/firmware/Prod/90.0-77070-v17.2.3-rT0797IawE-RC-6/90.0-77070-1-3.exe</image>
        <image model="20" fromver_max="34.7-33245" version="34.16-37101" flags="0x4" milestone_index="0">http://update-firmware.sonos.com/firmware/Prod/34.16-37101-v7.1-nzhemz-MS-1/^34.16-37101</image>
        <image model="20" fromver_min="54.2-71230" version="86.12-83150">http://update-firmware.sonos.com/firmware/products/players/cep20/prod/86.12-83150-5436158E388189AB-RC-1/^86.12-83150</image>
        <image model="20" fromver_min="34.7-33246" fromver_max="57.5-87009" version="57.5-87010" flags="0x4" milestone_index="2">http://update-firmware.sonos.com/firmware/Prod/57.5-87010-v11.2.6-aocdfj-GA-1/^57.5-87010</image>
      </update_list>
    </update_manifest>
    """

    static let item = UpdateItem(version: "98.1-83231", manifestURL: manifestURL,
                                 manifestRevision: "2927e9d9-46f0-469e-8ac0-bebd22dde730", softwareGeneration: 2)

    static func playOne(_ version: String, generation: Int? = 2) -> SpeakerSoftware {
        SpeakerSoftware(version: version, model: 20, submodel: 1, softwareGeneration: generation)
    }

    static func manifest() throws -> UpdateManifest {
        try SoftwareUpdateParsing.manifest(manifestXML, url: manifestURL)
    }

    /// Reads the household update from a real `CheckForUpdate` response.
    @Test func updateItem() throws {
        let xml = """
        <UpdateItem xmlns="urn:schemas-rinconnetworks-com:update-1-0" Type="Software" Version="98.1-83231" \
        UpdateURL="http://update-firmware.sonos.com/firmware/products/players/cep25/prod/98.1-83231-5436DF1B5D79FDCA-RC-2/^98.1-83231" \
        DownloadSize="0" ManifestURL="\(Self.manifestURL)" Swgen="2" LatestSwgen="2" \
        ManifestRevision="2927e9d9-46f0-469e-8ac0-bebd22dde730"/>
        """

        #expect(try SoftwareUpdateParsing.updateItem(xml) == Self.item)
    }

    /// Treats an empty `UpdateItem` as no update offered.
    @Test func emptyUpdateItem() throws {
        #expect(try SoftwareUpdateParsing.updateItem("") == nil)
        #expect(try SoftwareUpdateParsing.updateItem(#"<UpdateItem xmlns="urn:schemas-rinconnetworks-com:update-1-0"/>"#) == nil)
    }

    /// Reads the version, model, submodel and software generation from a device description.
    @Test func speakerSoftware() throws {
        let xml = """
        <root xmlns="urn:schemas-upnp-org:device-1-0"><device>\
        <modelNumber>S12</modelNumber><softwareVersion>86.12-83150</softwareVersion><swGen>2</swGen>\
        <hardwareVersion>1.20.1.6-2.1</hardwareVersion><displayVersion>27.5</displayVersion>\
        </device></root>
        """

        #expect(try SoftwareUpdateParsing.speakerSoftware(xml) == Self.playOne("86.12-83150"))
    }

    /// Offers a speaker nothing when it runs the version the manifest targets
    /// for its model, even though the household is on a newer version.
    @Test func upToDateSpeaker() throws {
        let manifest = try Self.manifest()

        #expect(manifest.target(for: Self.playOne("86.12-83150"))?.version == "86.12-83150")
        #expect(SpeakerUpdate(manifest: manifest, item: Self.item, software: Self.playOne("86.12-83150")) == nil)
    }

    /// Offers an older speaker its model's target, with the household version
    /// and manifest revision for `ExtraOptions`.
    @Test func olderSpeaker() throws {
        let update = try #require(SpeakerUpdate(manifest: try Self.manifest(), item: Self.item, software: Self.playOne("86.10-80260")))

        #expect(update.installedVersion == "86.10-80260")
        #expect(update.version == "86.12-83150")
        #expect(update.url == "http://update-firmware.sonos.com/firmware/products/players/cep20/prod/86.12-83150-5436158E388189AB-RC-1/^86.12-83150")
        #expect(update.systemVersion == "98.1-83231")
        #expect(update.manifestRevision == "2927e9d9-46f0-469e-8ac0-bebd22dde730")
    }

    /// Sends a speaker below a milestone to that milestone first, as the
    /// `fromver` ranges say.
    @Test func milestone() throws {
        #expect(try Self.manifest().target(for: Self.playOne("34.7-33245"))?.version == "34.16-37101")
        #expect(try Self.manifest().target(for: Self.playOne("40.1-10000"))?.version == "57.5-87010")
    }

    /// Offers nothing to a speaker on a newer build than the target, such as a beta.
    @Test func newerSpeaker() throws {
        #expect(SpeakerUpdate(manifest: try Self.manifest(), item: Self.item, software: Self.playOne("87.1-10000")) == nil)
    }

    /// Never offers an S2 manifest's update to an S1 speaker.
    @Test func otherSoftwareGeneration() throws {
        #expect(try Self.manifest().target(for: Self.playOne("57.5-87010", generation: 1)) == nil)
    }

    /// Gives a model without image entries the default version only if the
    /// manifest supports it.
    @Test func defaultVersion() throws {
        let manifest = try Self.manifest()

        let era100 = SpeakerSoftware(version: "97.1-80000", model: 38, submodel: 1, softwareGeneration: 2)
        #expect(manifest.target(for: era100)?.version == "98.1-83231")
        let unsupported = SpeakerSoftware(version: "11.16-10000", model: 1, submodel: 1, softwareGeneration: 2)
        #expect(manifest.target(for: unsupported) == nil)
    }

    /// Prefers an entry for the speaker's submodel over one for every submodel.
    @Test func submodelEntry() throws {
        let manifest = try Self.manifest()

        let submodel2 = SpeakerSoftware(version: "60.1-10000", model: 3, submodel: 2, softwareGeneration: 2)
        #expect(manifest.target(for: submodel2)?.version == "64.3-21150")
        let submodel1 = SpeakerSoftware(version: "60.1-10000", model: 3, submodel: 1, softwareGeneration: 2)
        #expect(manifest.target(for: submodel1)?.version == "90.0-77070")
    }

    /// Resolves a relative `base_url` against the manifest's URL and keeps
    /// the `^` unencoded.
    @Test func relativeBaseURL() throws {
        let xml = #"<update_manifest system_version="90.0-77070" default_version="90.0-77070" base_url="^90.0-77070" swgen="2"/>"#
        let manifest = try SoftwareUpdateParsing.manifest(xml, url: "http://update.sonos.com/firmware/Prod/90.0-77070-v17.2.3-x-RC-6/update.upm")
        let speaker = SpeakerSoftware(version: "85.1-10000", model: 38, submodel: 1, softwareGeneration: 2)

        #expect(manifest.target(for: speaker)?.url == "http://update.sonos.com/firmware/Prod/90.0-77070-v17.2.3-x-RC-6/^90.0-77070")
    }

    /// Offers no update without a ManifestRevision: it is sent back in
    /// `BeginSoftwareUpdate`, as the Sonos app does.
    @Test func updateItemWithoutRevision() throws {
        let xml = """
        <UpdateItem xmlns="urn:schemas-rinconnetworks-com:update-1-0" Type="Software" Version="98.1-83231" \
        ManifestURL="\(Self.manifestURL)" Swgen="2"/>
        """

        #expect(try SoftwareUpdateParsing.updateItem(xml) == nil)
    }

    /// Rejects a hardware version without model numbers instead of crashing.
    @Test func malformedHardwareVersion() {
        for hardware in ["-", "1-2.1", "1.20"] {
            let xml = """
            <root xmlns="urn:schemas-upnp-org:device-1-0"><device>\
            <softwareVersion>86.12-83150</softwareVersion><hardwareVersion>\(hardware)</hardwareVersion>\
            </device></root>
            """
            #expect(throws: SonosError.invalidResponse("Unexpected hardware version \(hardware)")) {
                try SoftwareUpdateParsing.speakerSoftware(xml)
            }
        }
    }

    /// Skips an image entry whose submodel range is inverted instead of crashing.
    @Test func invertedSubmodelRange() throws {
        let xml = """
        <update_manifest system_version="98.1-83231" default_version="98.1-83231" swgen="2" \
        base_url="http://update-firmware.sonos.com/firmware/x/^98.1-83231">\
        <update_list><image model="20" submodel_min="3" submodel_max="1" version="99.1-10000">\
        http://update-firmware.sonos.com/firmware/y/^99.1-10000</image></update_list></update_manifest>
        """
        let manifest = try SoftwareUpdateParsing.manifest(xml, url: Self.manifestURL)

        #expect(manifest.target(for: Self.playOne("86.12-83150"))?.version == "98.1-83231")
    }

    /// Targets nothing unless the speaker and the manifest name the same
    /// software generation, and takes the speaker's from the UpdateItem when
    /// its description has none.
    @Test func softwareGenerationMustMatch() throws {
        let manifest = try Self.manifest()

        #expect(manifest.target(for: Self.playOne("86.10-80260", generation: nil)) == nil)
        #expect(manifest.target(for: Self.playOne("86.10-80260", generation: 3)) == nil)

        let noGeneration = UpdateItem(version: "98.1-83231", manifestURL: Self.manifestURL,
                                      manifestRevision: "2927e9d9-46f0-469e-8ac0-bebd22dde730", softwareGeneration: nil)
        #expect(SpeakerUpdate(manifest: manifest, item: noGeneration, software: Self.playOne("86.10-80260", generation: nil)) == nil)
        #expect(SpeakerUpdate(manifest: manifest, item: Self.item, software: Self.playOne("86.10-80260", generation: nil))?.version == "86.12-83150")

        let unlabelled = try SoftwareUpdateParsing.manifest(
            #"<update_manifest system_version="98.1-83231" default_version="98.1-83231" base_url="http://update-firmware.sonos.com/firmware/x/^98.1-83231"/>"#,
            url: Self.manifestURL)
        #expect(unlabelled.target(for: Self.playOne("86.10-80260")) == nil)
    }

    /// Offers no update whose firmware isn't on a Sonos update server, and
    /// accepts only Sonos update servers for manifests.
    @Test func trustedServers() throws {
        let xml = """
        <update_manifest system_version="98.1-83231" default_version="98.1-83231" swgen="2" \
        base_url="http://192.168.1.50:8000/^98.1-83231"/>
        """
        let manifest = try SoftwareUpdateParsing.manifest(xml, url: "http://192.168.1.50:8000/update.upm")
        let era100 = SpeakerSoftware(version: "97.1-80000", model: 38, submodel: 1, softwareGeneration: 2)

        #expect(manifest.target(for: era100) != nil)
        #expect(SpeakerUpdate(manifest: manifest, item: Self.item, software: era100) == nil)
        #expect(SonosUpdateServer.isTrusted(Self.manifestURL))
        #expect(SonosUpdateServer.isTrusted("https://update-firmware.sonos.com/firmware/x/^98.1-83231"))
        #expect(!SonosUpdateServer.isTrusted("http://update.sonos.com.example.net/update.upm"))
        #expect(!SonosUpdateServer.isTrusted("ftp://update.sonos.com/update.upm"))
    }

    /// Orders versions by major, minor and build, numerically.
    @Test func versionOrder() throws {
        let older = try #require(SoftwareVersion("86.9-90000"))
        let newer = try #require(SoftwareVersion("86.12-83150"))

        #expect(older < newer)
        #expect(SoftwareVersion("27.5") == nil)
    }
}
