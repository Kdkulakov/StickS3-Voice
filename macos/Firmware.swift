import Foundation
import CryptoKit

struct FirmwareManifest: Codable {
    struct Image: Codable {
        let name: String
        let offset, size: Int
        let sha256: String
    }
    let version, model, chip, archiveSHA256: String
    let layout: Int
    let images: [Image]

    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func validate(tag: String) throws {
        let regions = [("bootloader.bin", 0, 0x8000), ("partition-table.bin", 0x8000, 0x1000),
                       ("sticks3_voice.bin", 0x10000, 0x3f0000)]
        guard model == "StickS3", chip == "esp32s3", layout == 1, tag == "v" + version,
              version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              images.count == regions.count else { throw FlashFailure.incompatible }
        for (image, region) in zip(images, regions) {
            guard image.name == region.0, image.offset == region.1, (1...region.2).contains(image.size)
                else { throw FlashFailure.incompatible }
        }
        guard images[1].sha256 == "dd1e36efda8d1c0025f9ed5fbcf91366d35d3946112ec31e6ef2eef777cc37a6"
            else { throw FlashFailure.incompatible }
    }
}

enum FlashFailure: Error {
    case download, unavailable, incompatible, verify, tool, port, backup, reconnect
}

struct FirmwareRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let size: Int
    }
    let tag_name: String
    let body: String?
    let assets: [Asset]
    let draft, prerelease: Bool

    static let repository = "Kdkulakov/StickS3-Voice"
    static let latestURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!

    static func latest() async throws -> Self {
        let release = try JSONDecoder().decode(Self.self, from: await fetch(latestURL))
        guard !release.draft, !release.prerelease else { throw FlashFailure.download }
        return release
    }

    private static func fetch(_ url: URL) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.data(from: url)
        if (response as? HTTPURLResponse)?.statusCode == 404 { throw FlashFailure.unavailable }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https"
            else { throw FlashFailure.download }
        return bytes
    }

    func checkedAsset(_ name: String, limit: Int) throws -> Asset {
        guard let asset = assets.first(where: { $0.name == name }), (1...limit).contains(asset.size),
              asset.browser_download_url.absoluteString == "https://github.com/\(Self.repository)/releases/download/\(tag_name)/\(name)"
            else { throw FlashFailure.download }
        return asset
    }

    func asset(_ name: String, limit: Int) async throws -> Data {
        let asset = try checkedAsset(name, limit: limit)
        let bytes = try await Self.fetch(asset.browser_download_url)
        guard bytes.count == asset.size else { throw FlashFailure.download }
        return bytes
    }

    func prepare(in directory: URL) async throws -> FirmwareManifest {
        let manifest = try JSONDecoder().decode(FirmwareManifest.self,
            from: await asset("firmware-manifest.json", limit: 16384))
        try manifest.validate(tag: tag_name)
        let zip = try await asset("StickS3-Firmware.zip", limit: 5 * 1024 * 1024)
        guard FirmwareManifest.hash(zip) == manifest.archiveSHA256 else { throw FlashFailure.verify }
        let file = directory.appendingPathComponent("bundle.zip")
        try zip.write(to: file)
        for image in manifest.images {
            let bytes = try await FlashTool.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-p", file.path, image.name])
            guard bytes.count == image.size, FirmwareManifest.hash(bytes) == image.sha256 else { throw FlashFailure.verify }
            try bytes.write(to: directory.appendingPathComponent(image.name))
        }
        return manifest
    }
}

enum FirmwareUSB {
    static func waitForPort(ports: () -> [String] = StickSerial.ports) async throws -> String {
        while true {
            try Task.checkCancellation()
            let found = ports()
            guard found.count <= 1 else { throw FlashFailure.port }
            if let port = found.first { return port }
            try await Task.sleep(for: .milliseconds(400))
        }
    }
}

struct FlashTool {
    let port: String
    let directory: URL
    static let capacity = 0x800000

    static func run(_ executable: URL, _ arguments: [String]) async throws -> Data {
        try await Task.detached {
            let process = Process(), pipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw FlashFailure.tool }
            return bytes
        }.value
    }

    @discardableResult
    func command(_ args: [String], reset: Bool = false) async throws -> String {
        guard StickSerial.ports() == [port] else { throw FlashFailure.port }
        let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/esptool")
        let data = try await Self.run(tool, ["--chip", "esp32s3", "--port", port, "--baud", "460800",
            "--after", reset ? "hard-reset" : "no-reset"] + args)
        return String(decoding: data, as: UTF8.self)
    }

    func identify() async throws -> String {
        let info = try await command(["flash-id"])
        guard info.contains("ESP32-S3"), info.contains("8MB"),
              let mac = info.range(of: #"(?i)\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b"#, options: .regularExpression)
            else { throw FlashFailure.incompatible }
        return info[mac].replacingOccurrences(of: ":", with: "").lowercased()
    }

    func backup(_ device: String) async throws -> URL {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("StickS3 Voice/Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(device + "-" + UUID().uuidString + ".bin")
        try await command(["read-flash", "0", "0x800000", file.path])
        let data = try Data(contentsOf: file)
        guard data.count == Self.capacity else { throw FlashFailure.backup }
        try await command(["verify-flash", "0", file.path])
        try FirmwareManifest.hash(data).write(to: file.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
        return file
    }

    func restore(_ file: URL, device: String) async throws {
        let bytes = try Data(contentsOf: file)
        guard file.lastPathComponent.hasPrefix(device + "-"), bytes.count == Self.capacity,
              try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8) == FirmwareManifest.hash(bytes)
            else { throw FlashFailure.backup }
        let copy = directory.appendingPathComponent("restore.bin")
        try bytes.write(to: copy)
        try await command(["write-flash", "0", copy.path])
        try await command(["verify-flash", "0", copy.path], reset: true)
    }

    func install(_ manifest: FirmwareManifest, migration: Bool, stage: @MainActor (Int) -> Void) async throws {
        let table = directory.appendingPathComponent("current.bin")
        try await command(["read-flash", "0x8000", "0xc00", table.path])
        let compatible = try FirmwareManifest.hash(Data(contentsOf: table)) == manifest.images[1].sha256
        guard compatible || migration else { throw FlashFailure.incompatible }
        let images = compatible && !migration ? [manifest.images[2]] : manifest.images
        let pairs = images.flatMap { [String($0.offset), directory.appendingPathComponent($0.name).path] }
        await stage(4)
        if !compatible {
            try await command(["erase-region", "0x400000", "0x400000"])
            try await command(["erase-region", "0x9000", "0x6000"])
        }
        try await command(["write-flash"] + pairs)
        await stage(5)
        try await command(["verify-flash"] + pairs, reset: true)
    }
}
