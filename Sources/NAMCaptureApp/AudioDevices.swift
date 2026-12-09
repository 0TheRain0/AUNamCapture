import AudioToolbox
import CoreAudio
import Foundation

/// One Core Audio device as the audition pickers show it.
struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
}

/// Core Audio device enumeration, defaults, buffer size and change notifications.
enum AudioDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func all() -> [AudioDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    static func device(_ id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return AudioDevice(id: id, uid: uid, name: name,
                           inputChannels: channelCount(id, kAudioObjectPropertyScopeInput),
                           outputChannels: channelCount(id, kAudioObjectPropertyScopeOutput),
                           sampleRate: nominalSampleRate(id))
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return err == noErr && id != 0 ? id : nil
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    /// Asks the device for `frames` frames per I/O cycle, clamped to the range it supports.
    /// Returns the size actually in effect.
    @discardableResult
    static func setBufferSize(_ id: AudioDeviceID, frames: UInt32) -> UInt32 {
        var rangeAddr = address(kAudioDevicePropertyBufferFrameSizeRange)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        var wanted = frames
        if AudioObjectGetPropertyData(id, &rangeAddr, 0, nil, &size, &range) == noErr {
            wanted = UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum))
        }
        var addr = address(kAudioDevicePropertyBufferFrameSize)
        size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectSetPropertyData(id, &addr, 0, nil, size, &wanted)
        var actual = UInt32(0)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &actual)
        return actual
    }

    /// Calls `handler` on the main queue whenever devices are added or removed or the
    /// system defaults change. Keep the returned token alive.
    static func observeChanges(_ handler: @escaping () -> Void) -> AnyObject {
        DeviceListObserver(handler)
    }
}

private final class DeviceListObserver {
    private let block: AudioObjectPropertyListenerBlock
    private let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                             kAudioHardwarePropertyDefaultOutputDevice]

    init(_ handler: @escaping () -> Void) {
        block = { _, _ in handler() }
        for s in selectors {
            var addr = AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }

    deinit {
        for s in selectors {
            var addr = AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }
}

/// A private (hidden, this-process-only) aggregate of an input device and a different output
/// device. AVAudioEngine on macOS drives input and output through one I/O unit, so it can only
/// use two different devices through an aggregate. The input device is the clock master and
/// the output device gets drift correction.
final class PrivateAggregateDevice {
    let id: AudioDeviceID
    /// Index of the output device's first channel among the aggregate's output channels.
    let outputChannelOffset: Int

    init?(input: AudioDevice, output: AudioDevice) {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AU NAM Capture Audition",
            kAudioAggregateDeviceUIDKey: "com.cmsoftwaredesigns.namcapture.audition.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceMainSubDeviceKey: input.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: input.uid],
                [kAudioSubDeviceUIDKey: output.uid, kAudioSubDeviceDriftCompensationKey: 1],
            ],
        ]
        var newID = AudioDeviceID(0)
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newID) == noErr, newID != 0 else { return nil }
        id = newID
        // Sub-devices' channels are concatenated in list order.
        outputChannelOffset = input.outputChannels
    }

    deinit { AudioHardwareDestroyAggregateDevice(id) }
}
