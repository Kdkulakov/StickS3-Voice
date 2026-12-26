import Foundation

@main struct FirmwareTests {
    static func main() throws {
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
