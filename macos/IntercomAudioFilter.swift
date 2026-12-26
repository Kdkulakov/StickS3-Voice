struct IntercomAudioFilter {
    private static let historySize = 8192
    private static let historyMask = historySize - 1
    private var history = [Float](repeating: 0, count: historySize)
    private var cursor = 0
    private var available = 0
    private var previousInput: Float = 0
    private var highPassed: Float = 0
    private var filtered: Float = 0
    private var noiseFloor: Float = 0.003
    private var gate: Float = 0.2

    mutating func process(_ pcm: [Int16]) -> [Float] {
        var samples = [Float]()
        samples.reserveCapacity(pcm.count)
        for sample in pcm {
            let level = Float(sample) / 32_768
            highPassed = level - previousInput + 0.96 * highPassed
            previousInput = level
            filtered += 0.85 * (highPassed - filtered)
            samples.append(filtered)
        }
        cancelEcho(&samples)

        let rms = (samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        let threshold = max(0.004, min(0.026, noiseFloor * 2.5))
        if rms < threshold {
            noiseFloor += (rms - noiseFloor) * (rms < noiseFloor ? 0.09 : 0.025)
        }
        let speech = max(0, min(1, rms / threshold - 1))
        let target = 0.16 + 0.84 * speech
        for index in samples.indices {
            gate += (target - gate) * (target > gate ? 0.06 : 0.0015)
            samples[index] = max(-0.95, min(0.95, samples[index] * gate))
            history[cursor] = samples[index]
            cursor = (cursor + 1) & Self.historyMask
        }
        available = min(Self.historySize, available + samples.count)
        return samples
    }

    mutating func clearEcho() {
        available = 0
    }

    private func cancelEcho(_ samples: inout [Float]) {
        // Compare the current voice against recent audible output. Search delays
        // that cover the capture block, BLE transport and the Mac playout buffer.
        let minimum = samples.count
        let maximum = min(available, 7200)
        guard maximum >= minimum else { return }
        let energy = stride(from: 0, to: samples.count, by: 8).reduce(Float(0)) {
            $0 + samples[$1] * samples[$1]
        }
        guard energy > 0.0003 else { return }
        var delay = minimum
        var best: Float = 0
        for candidate in stride(from: minimum, through: maximum, by: 8) {
            let score = correlation(samples, delay: candidate, step: 8, energy: energy).score
            if score > best {
                best = score
                delay = candidate
            }
        }
        guard best > 0.45 else { return }

        let fineEnergy = stride(from: 0, to: samples.count, by: 2).reduce(Float(0)) {
            $0 + samples[$1] * samples[$1]
        }
        var coefficient: Float = 0
        var refinedDelay = delay
        best = 0
        for candidate in max(minimum, delay - 7) ... min(maximum, delay + 7) {
            let match = correlation(samples, delay: candidate, step: 2, energy: fineEnergy)
            if match.score > best {
                best = match.score
                coefficient = match.coefficient
                refinedDelay = candidate
            }
        }
        guard best > 0.70 else { return }
        let gain = max(-2, min(2, coefficient)) * min(0.98, (best - 0.55) * 2.4)
        for index in samples.indices {
            samples[index] -= gain * history[(cursor - refinedDelay + index) & Self.historyMask]
        }
    }

    private func correlation(_ samples: [Float], delay: Int, step: Int, energy: Float)
        -> (score: Float, coefficient: Float) {
        var dot: Float = 0
        var power: Float = 0
        let start = cursor - delay
        for index in stride(from: 0, to: samples.count, by: step) {
            let reference = history[(start + index) & Self.historyMask]
            dot += samples[index] * reference
            power += reference * reference
        }
        return power > 0.0003 ? (abs(dot) / (energy * power).squareRoot(), dot / power) : (0, 0)
    }
}
