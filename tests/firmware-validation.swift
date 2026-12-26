import Foundation

@main struct FirmwareTests {
    static func main() async throws {
        precondition(FirmwareRelease.latestURL.absoluteString == "https://api.github.com/repos/Kdkulakov/StickS3-Voice/releases/latest")
        let name = "StickS3-Firmware.zip"
        func release(_ path: String) -> FirmwareRelease {
            let url = URL(string: "https://github.com/" + path + "/" + name)!
            return FirmwareRelease(tag_name: "v1.2.3", body: nil, assets: [.init(name: name, browser_download_url: url, size: 123)], draft: false, prerelease: false)
        }
        let source = "Kdkulakov/StickS3-Voice/releases/download/"
        _ = try release(source + "v1.2.3").checkedAsset(name, limit: 123)
        for invalid in [source + "v1.2.2", "other/repo/releases/download/v1.2.3"] {
            do { _ = try release(invalid).checkedAsset(name, limit: 123); preconditionFailure() }
            catch FlashFailure.download {}
        }
        var scans = 0
        let port = try await FirmwareUSB.waitForPort {
            scans += 1
            return scans == 1 ? [] : ["test"]
        }
        precondition(port == "test" && scans == 2)
        do { _ = try await FirmwareUSB.waitForPort { ["a", "b"] }; preconditionFailure() }
        catch FlashFailure.port {}
        let waiting = Task { try await FirmwareUSB.waitForPort { [] } }
        waiting.cancel()
        do { _ = try await waiting.value; preconditionFailure() } catch is CancellationError {}

        let table = "dd1e36efda8d1c0025f9ed5fbcf91366d35d3946112ec31e6ef2eef777cc37a6"
        let first = FirmwareManifest.Image(name: "bootloader.bin", offset: 0, size: 1024, sha256: "")
        let second = FirmwareManifest.Image(name: "partition-table.bin", offset: 0x8000, size: 3072, sha256: table)
        func manifest(_ offset: Int, _ size: Int) -> FirmwareManifest {
            let third = FirmwareManifest.Image(name: "sticks3_voice.bin", offset: offset, size: size, sha256: "")
            return FirmwareManifest(version: "1.2.3", model: "StickS3", chip: "esp32s3", archiveSHA256: "",
                                    layout: 1, images: [first, second, third])
        }
        try manifest(65536, 1024).validate(tag: "v1.2.3")
        for bad in [manifest(0x9000, 1), manifest(0x400000, 1), manifest(65536, 0x3f0001)] {
            do { try bad.validate(tag: "v1.2.3"); preconditionFailure() } catch FlashFailure.incompatible {}
        }
        let legacy = try JSONDecoder().decode(USBResponse.self, from: Data(#"{"seq":1,"ok":true,"supportsDiarynchy":true}"#.utf8))
        precondition(legacy.supportsWebhookURL != true && legacy.firmwareVersion == nil)
        print("Firmware boundaries and legacy handshake verified.")
    }
}
