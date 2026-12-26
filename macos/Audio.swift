import AVFoundation
import Foundation

struct DecodedAudio {
    let wav: Data
    let peaks: [Double]
    let duration: TimeInterval

    init(_ ogg: Data) throws {
        let bytes = [UInt8](ogg)
        var index = 0
        var pages = 0
        var preSkip = 0
        var endGranule: UInt64 = 0
        var eos = false
        var decoderError: Int32 = 0
        guard let decoder = opus_decoder_create(16_000, 1, &decoderError), decoderError == 0 else {
            throw StickError.file
        }
        defer { opus_decoder_destroy(decoder) }
        var pcm = [Int16]()
        var frame = [Int16](repeating: 0, count: 1920)
        while index < bytes.count {
            guard !eos, index + 27 <= bytes.count,
                  bytes[index ..< index + 4].elementsEqual("OggS".utf8), bytes[index + 4] == 0 else {
                throw StickError.file
            }
            let flags = bytes[index + 5]
            let segments = Int(bytes[index + 26])
            let segmentStart = index + 27
            var packet = segmentStart + segments
            guard packet <= bytes.count else { throw StickError.file }
            if flags & 4 != 0 {
                eos = true
                for offset in 0 ..< 8 { endGranule |= UInt64(bytes[index + 6 + offset]) << (8 * offset) }
            }
            for segment in 0 ..< segments {
                let count = Int(bytes[segmentStart + segment])
                guard count < 255, packet + count <= bytes.count else { throw StickError.file }
                if pages == 0 {
                    guard segments == 1, count == 19, bytes[packet ..< packet + 8].elementsEqual("OpusHead".utf8),
                          bytes[packet + 8] == 1, bytes[packet + 9] == 1 else { throw StickError.file }
                    preSkip = Int(bytes[packet + 10]) | (Int(bytes[packet + 11]) << 8)
                } else if pages == 1 {
                    guard segments == 1, count >= 16, bytes[packet ..< packet + 8].elementsEqual("OpusTags".utf8) else {
                        throw StickError.file
                    }
                } else {
                    let start = packet
                    let samples = bytes.withUnsafeBufferPointer { source in
                        frame.withUnsafeMutableBufferPointer {
                            opus_decode(decoder, source.baseAddress!.advanced(by: start), Int32(count),
                                        $0.baseAddress!, Int32($0.count), 0)
                        }
                    }
                    guard samples > 0, pcm.count + Int(samples) <= 16_000 * 601 else { throw StickError.file }
                    pcm.append(contentsOf: frame.prefix(Int(samples)))
                }
                packet += count
            }
            index = packet
            pages += 1
        }
        guard eos, endGranule >= UInt64(preSkip), endGranule <= UInt64(pcm.count * 3),
              (endGranule - UInt64(preSkip)) % 3 == 0 else { throw StickError.file }
        let first = preSkip / 3
        let last = first + Int((endGranule - UInt64(preSkip)) / 3)
        guard last > first && last <= pcm.count else { throw StickError.file }

        let samples = pcm[first ..< last]
        duration = Double(samples.count) / 16_000
        let buckets = 48
        peaks = (0 ..< buckets).map { bucket in
            let lower = first + samples.count * bucket / buckets
            let upper = first + samples.count * (bucket + 1) / buckets
            let magnitude = pcm[lower ..< upper].reduce(0) { max($0, abs(Int($1))) }
            return sqrt(Double(magnitude) / 32_768)
        }
        var wave = Data()
        func put<T: FixedWidthInteger>(_ little: T) {
            var value = little.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        let dataSize = UInt32(samples.count * 2)
        wave.append(contentsOf: "RIFF".utf8)
        put(dataSize + 36)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(16_000))
        put(UInt32(32_000))
        put(UInt16(2))
        put(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        put(dataSize)
        samples.withUnsafeBytes { wave.append(contentsOf: $0) }
        wav = wave
    }
}
