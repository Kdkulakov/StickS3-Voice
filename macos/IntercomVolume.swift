import AudioToolbox
import CoreAudio

struct IntercomVolume {
    private let defaultOutput: () -> AudioDeviceID?
    private let boost: (AudioDeviceID) -> (() -> Void)?
    private var active = false
    private var device: AudioDeviceID?
    private var restore: (() -> Void)?

    init(defaultOutput: @escaping () -> AudioDeviceID? = IntercomVolume.systemOutput,
         boost: @escaping (AudioDeviceID) -> (() -> Void)? = IntercomVolume.boostOutput) {
        self.defaultOutput = defaultOutput
        self.boost = boost
    }

    mutating func start() {
        active = true
        refresh()
    }

    @discardableResult
    mutating func refresh() -> Bool {
        guard active, let output = defaultOutput(), output != device else { return false }
        restore?()
        device = output
        restore = boost(output)
        return true
    }

    mutating func stop() {
        restore?()
        restore = nil
        device = nil
        active = false
    }

    static func systemOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let result = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return result == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func boostOutput(_ device: AudioDeviceID) -> (() -> Void)? {
        func property(_ selector: AudioObjectPropertySelector, _ channel: UInt32 = kAudioObjectPropertyElementMain)
            -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                       mElement: channel)
        }
        func writable(_ address: inout AudioObjectPropertyAddress) -> Bool {
            var settable = DarwinBoolean(false)
            return AudioObjectHasProperty(device, &address) &&
                AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
        }
        func changeVolume(_ address: AudioObjectPropertyAddress) -> (() -> Void)? {
            var address = address
            guard writable(&address) else { return nil }
            var original: Float32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: original))
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &original) == noErr,
                  original.isFinite else { return nil }
            var maximum: Float32 = 1
            guard AudioObjectSetPropertyData(device, &address, 0, nil, size, &maximum) == noErr else { return nil }
            return { _ = AudioObjectSetPropertyData(device, &address, 0, nil, size, &original) }
        }
        var mute = property(kAudioDevicePropertyMute)
        var wasMuted: UInt32 = 0
        let muteSize = UInt32(MemoryLayout.size(ofValue: wasMuted))
        var size = muteSize
        let canRestoreMute = writable(&mute) &&
            AudioObjectGetPropertyData(device, &mute, 0, nil, &size, &wasMuted) == noErr

        var restoreVolumes: [() -> Void] = []
        if let restore = changeVolume(property(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)) ??
            changeVolume(property(kAudioDevicePropertyVolumeScalar)) {
            restoreVolumes.append(restore)
        } else {
            var stereo = property(kAudioDevicePropertyPreferredChannelsForStereo)
            var channels: [UInt32] = [1, 2]
            var size = UInt32(channels.count * MemoryLayout<UInt32>.size)
            let result = channels.withUnsafeMutableBytes {
                AudioObjectGetPropertyData(device, &stereo, 0, nil, &size, $0.baseAddress!)
            }
            if result != noErr { channels = [1, 2] }
            for channel in Set(channels) where channel > 0 {
                if let restore = changeVolume(property(kAudioDevicePropertyVolumeScalar, channel)) {
                    restoreVolumes.append(restore)
                }
            }
        }
        guard !restoreVolumes.isEmpty else { return nil }

        if canRestoreMute && wasMuted != 0 {
            var unmuted: UInt32 = 0
            _ = AudioObjectSetPropertyData(device, &mute, 0, nil, muteSize, &unmuted)
        }
        return {
            for restore in restoreVolumes { restore() }
            if canRestoreMute { _ = AudioObjectSetPropertyData(device, &mute, 0, nil, muteSize, &wasMuted) }
        }
    }
}
