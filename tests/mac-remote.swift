import Foundation
import AppKit
import CoreBluetooth
import IOKit.hidsystem

@main
struct MacRemoteChecks {
    static func main() throws {
        let keys = CherryAutomation.playPauseEvents().compactMap { NSEvent(cgEvent: $0) }
        precondition(keys.count == 2)
        for (event, state) in zip(keys, [NX_KEYDOWN, NX_KEYUP]) {
            precondition(event.type == .systemDefined)
            precondition(event.subtype.rawValue == Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS))
            precondition(event.data1 == (Int(NX_KEYTYPE_PLAY) << 16) | (Int(state) << 8))
        }
        let unrelatedService = CBUUID(string: "180F")
        precondition(MacRemoteAdvertisement.matches(services: [MacRemoteAdvertisement.service], localName: nil, cachedName: nil))
        precondition(MacRemoteAdvertisement.matches(services: [], localName: "S3 Mac", cachedName: nil))
        precondition(!MacRemoteAdvertisement.matches(services: [unrelatedService], localName: "StickS3", cachedName: "S3 Mac"))
        precondition(!MacRemoteAdvertisement.matches(services: [], localName: "BTShoot", cachedName: "S3 Mac"))
        let Cyrillic = String(repeating: "Ж", count: 32)
        let label = MacRemoteFrames.text("  \(Cyrillic)  ", limit: 36)
        precondition(label.count == 18 && label.utf8.count == 36)
        precondition(MacRemoteFrames.text("one\n two\tthree", limit: 30) == "one two three")

        let banner = MacBanner(source: "Календарь", title: "Начало встречи")
        let encoded = MacRemoteFrames.encode(banner)!
        let frames = MacRemoteFrames.split(encoded, maximum: 20)
        precondition(frames.count > 2 && frames.allSatisfy { $0.count <= 20 })
        precondition(frames.first?.first == 1 && frames.last?.first == 3)
        precondition(frames.dropFirst().dropLast().allSatisfy { $0.first == 2 })
        let restored = frames.reduce(into: Data()) { $0.append($1.dropFirst()) }
        let decoded = try JSONDecoder().decode(MacBanner.self, from: restored)
        precondition(decoded == banner)
        precondition(MacRemoteFrames.split(encoded, maximum: 180).first?.first == 4)
        precondition(MacRemoteFrames.encode(String(repeating: "a", count: 512)) == nil)

        var banners = VisibleMacBanners()
        let another = MacBanner(source: "Напоминания", title: "Купить кофе")
        precondition(banners.update([banner]).isEmpty)
        precondition(banners.update([banner, another, another]) == [another])
        precondition(banners.update([banner, another]).isEmpty)
        precondition(banners.update([]).isEmpty)
        precondition(banners.update([banner]) == [banner])
        banners.reset()
        precondition(banners.update([banner]).isEmpty)
        print("Mac remote framing and banner deduplication checks passed")
    }
}
