import CoreAudio
import Foundation

/// Thin, typed wrappers around the CoreAudio property API.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        return AudioObjectHasProperty(id, &a)
    }

    static func isSettable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        settable(id, address) == true
    }

    /// nil when the query itself failed (as opposed to "not settable").
    static func settable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool? {
        var a = address
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &a, &settable) == noErr ? settable.boolValue : nil
    }

    static func u32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var a = address
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    @discardableResult
    static func setU32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ newValue: UInt32) -> OSStatus {
        var a = address
        var value = newValue
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    static func f32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Float32? {
        var a = address
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    @discardableResult
    static func setF32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ newValue: Float32) -> OSStatus {
        var a = address
        var value = newValue
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let s = value else { return nil }
        return s.takeRetainedValue() as String
    }

    /// All audio devices; nil when the list could not be read (not the same as "no devices").
    static func deviceIDs() -> [AudioObjectID]? {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return nil }
        return ids
    }

    enum DefaultInput: Equatable { case device(AudioObjectID), none, unreadable }

    static func defaultInputDevice() -> DefaultInput {
        guard let id = u32(system, address(kAudioHardwarePropertyDefaultInputDevice)) else { return .unreadable }
        return id == kAudioObjectUnknown ? .none : .device(id)
    }

    /// Number of input channels; 0 for an output-only device, nil when it could not be read.
    static func inputChannelCount(_ id: AudioObjectID) -> Int? {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
        guard has(id, a) else { return 0 }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
