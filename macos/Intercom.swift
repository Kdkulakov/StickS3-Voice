import AVFoundation
import Foundation

struct IntercomFrames {
    enum Event: Equatable {
        case start(session: UInt8)
        case audio(session: UInt8, sequence: UInt8, opus: Data)
        case end(session: UInt8)
    }

    private var session: UInt8 = 0
    private var sequence: UInt8 = 0
    private var audio = Data()

    mutating func receive(_ data: Data) -> Event? {
        let bytes = Array(data)
        guard bytes.count >= 2, bytes[1] != 0 else { return nil }
        let stream = bytes[1]
        if bytes[0] == 0x83 && bytes.count == 2 {
            audio.removeAll(keepingCapacity: true)
            return .start(session: stream)
        }
        if bytes[0] == 0x82 && bytes.count == 2 {
            if session == stream { audio.removeAll(keepingCapacity: true) }
            return .end(session: stream)
        }
        guard bytes.count > 4, bytes[0] == 0x80 || bytes[0] == 0x81 else { return nil }
        let offset = Int(bytes[3])
        if offset == 0 {
            session = stream
            sequence = bytes[2]
            audio.removeAll(keepingCapacity: true)
        }
        guard session == stream, sequence == bytes[2], offset == audio.count,
              offset + bytes.count - 4 <= 120 else {
            audio.removeAll(keepingCapacity: true)
            return nil
        }
        audio.append(contentsOf: bytes.dropFirst(4))
        guard bytes[0] == 0x81 else { return nil }
        let frame = audio
        audio.removeAll(keepingCapacity: true)
        return .audio(session: stream, sequence: sequence, opus: frame)
    }
}

@MainActor
final class IntercomPlayback {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private static let samplesPerBlock = 640
    private var frames = IntercomFrames()
    private var decoder: OpaquePointer?
    private var session: UInt8 = 0
    private var lastSequence: UInt8?
    private var volume: IntercomVolume
    private var filter = IntercomAudioFilter()
    private var queued = 0
    private var generation = 0
    private var finishing = false
    private var idleTask: Task<Void, Never>?

    init(volume: IntercomVolume = IntercomVolume()) {
        self.volume = volume
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        player.volume = 1
    }

    func receive(_ data: Data) throws {
        guard let event = frames.receive(data) else { return }
        switch event {
        case let .start(session):
            begin(session)
        case let .end(session):
            finish(session)
        case let .audio(session, sequence, opus):
            try play(opus, session: session, sequence: sequence)
        }
    }

    private func begin(_ session: UInt8) {
        guard self.session != session else { return }
        stop()
        self.session = session
        volume.start()
        endAfter(.milliseconds(1200), session: session)
    }

    private func play(_ opus: Data, session: UInt8, sequence: UInt8) throws {
        begin(session)
        guard !finishing, lastSequence != sequence else { return }
        if volume.refresh() { filter.clearEcho() }
        if decoder == nil {
            var error: Int32 = 0
            decoder = opus_decoder_create(16_000, 1, &error)
            guard error == 0 else { throw StickError.protocolError }
        }
        guard let decoder else { throw StickError.protocolError }

        if let lastSequence {
            switch sequence &- lastSequence {
            case 1: break
            case 2:
                try enqueue(decode(nil, using: decoder))
            default:
                filter.clearEcho()
            }
        }
        lastSequence = sequence
        try enqueue(decode(opus, using: decoder))
        endAfter(.milliseconds(450), session: session)
    }

    private func decode(_ opus: Data?, using decoder: OpaquePointer) throws -> [Int16] {
        var pcm = [Int16](repeating: 0, count: Self.samplesPerBlock)
        let decoded = pcm.withUnsafeMutableBufferPointer { samples in
            if let opus {
                return opus.withUnsafeBytes { compressed in
                    opus_decode(decoder, compressed.bindMemory(to: UInt8.self).baseAddress, Int32(compressed.count),
                                samples.baseAddress!, Int32(samples.count), 0)
                }
            }
            return opus_decode(decoder, nil, 0, samples.baseAddress!, Int32(samples.count), 0)
        }
        guard decoded == Self.samplesPerBlock else { throw StickError.protocolError }
        return pcm
    }

    private func enqueue(_ pcm: [Int16]) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
              let samples = buffer.floatChannelData?[0] else { throw StickError.protocolError }
        if !engine.isRunning {
            player.stop()
            generation += 1
            queued = 0
            filter.clearEcho()
            try engine.start()
        }
        // Keep the buffer short so playback and echo cancellation can recover after a gap.
        guard queued < 4 else {
            filter.clearEcho()
            return
        }
        buffer.frameLength = buffer.frameCapacity
        let cleaned = filter.process(pcm)
        for index in cleaned.indices {
            samples[index] = cleaned[index]
        }
        queued += 1
        let current = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.queued -= 1
                if self.queued == 0 && self.finishing { self.stop() }
            }
        }
        // A pair of 40 ms blocks absorbs Bluetooth and scheduling jitter.
        if queued >= 2 && !player.isPlaying { player.play() }
    }

    private func endAfter(_ delay: Duration, session: UInt8) {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.finish(session) }
        }
    }

    private func finish(_ session: UInt8) {
        guard self.session == session, !finishing else { return }
        idleTask?.cancel()
        volume.stop()
        finishing = true
        if queued == 0 { stop() }
        else if !player.isPlaying { player.play() }
    }

    func stop() {
        idleTask?.cancel()
        idleTask = nil
        volume.stop()
        frames = IntercomFrames()
        generation += 1
        player.stop()
        engine.stop()
        if let decoder { opus_decoder_destroy(decoder) }
        decoder = nil
        session = 0
        lastSequence = nil
        filter = IntercomAudioFilter()
        queued = 0
        finishing = false
    }
}
