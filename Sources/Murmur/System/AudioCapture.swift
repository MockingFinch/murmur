import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import MurmurCore

enum CaptureError: LocalizedError {
    case noInput
    case converter
    case coreAudio(OSStatus, step: String)

    var errorDescription: String? {
        switch self {
        case .noInput:
            return "No microphone is available."
        case .converter:
            return "The microphone's audio format isn't supported."
        case .coreAudio(let status, let step):
            return "CoreAudio couldn't start the microphone (\(step), error \(status))."
        }
    }
}

/// An available macOS audio input device.
struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let uid: String
    let deviceID: AudioDeviceID
    let name: String
    let isDefault: Bool
    let isBuiltIn: Bool
    let isVirtual: Bool
    let isAggregate: Bool
    let isAlive: Bool
    var id: String { uid }

    var descriptor: AudioInputDescriptor {
        AudioInputDescriptor(
            uid: uid,
            name: name,
            isDefault: isDefault,
            isBuiltIn: isBuiltIn,
            isVirtual: isVirtual,
            isAggregate: isAggregate,
            isAlive: isAlive
        )
    }
}

/// Enumerates connected microphones via CoreAudio so users can pin a preferred
/// input (for example, MacBook Pro Microphone instead of AirPods HFP).
enum AudioDevices {
    static func inputs() -> [AudioInputDevice] {
        let ids = allDeviceIDs()
        let defaultID = defaultInputDeviceID()
        var list: [AudioInputDevice] = []
        for id in ids {
            guard hasStreams(id, scope: kAudioObjectPropertyScopeInput),
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty,
                  let name = stringProperty(id, kAudioObjectPropertyName), !name.isEmpty else { continue }
            let transport = uint32Property(id, kAudioDevicePropertyTransportType) ?? 0
            let alive = (uint32Property(id, kAudioDevicePropertyDeviceIsAlive) ?? 1) != 0
            list.append(AudioInputDevice(
                uid: uid,
                deviceID: id,
                name: name,
                isDefault: id == defaultID,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn,
                isVirtual: transport == kAudioDeviceTransportTypeVirtual,
                isAggregate: transport == kAudioDeviceTransportTypeAggregate,
                isAlive: alive
            ))
        }
        return list.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            if $0.isBuiltIn != $1.isBuiltIn { return $0.isBuiltIn }
            let p0 = !$0.isVirtual && !$0.isAggregate
            let p1 = !$1.isVirtual && !$1.isAggregate
            if p0 != p1 { return p0 }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        return inputs().first { $0.uid == uid }?.deviceID
    }

    static func defaultInputName() -> String? {
        guard let id = defaultInputDeviceID() else { return nil }
        return stringProperty(id, kAudioObjectPropertyName)
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice)
    }

    static func defaultOutputDeviceUID() -> String? {
        guard let id = defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice) else { return nil }
        return stringProperty(id, kAudioDevicePropertyDeviceUID)
    }

    static func defaultSystemOutputDeviceUID() -> String? {
        guard let id = defaultDeviceID(kAudioHardwarePropertyDefaultSystemOutputDevice) else { return nil }
        return stringProperty(id, kAudioDevicePropertyDeviceUID)
    }

    static func builtInOutputDeviceUID() -> String? {
        for id in allDeviceIDs() {
            guard hasStreams(id, scope: kAudioObjectPropertyScopeOutput),
                  (uint32Property(id, kAudioDevicePropertyDeviceIsAlive) ?? 1) != 0,
                  uint32Property(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
                  let uid = stringProperty(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty else { continue }
            return uid
        }
        return nil
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(sys, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func defaultDeviceID(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    private static func hasStreams(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func uint32Property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cf = unmanaged?.takeRetainedValue() else { return nil }
        return cf as String
    }
}

/// Captures microphone audio directly through an input-only CoreAudio `AUHAL`
/// (`kAudioUnitSubType_HALOutput` with output bus disabled).
///
/// Unlike `AVAudioEngine` (which couples `inputNode` and `outputNode` into a
/// hidden aggregate device that fails with `1937010544` / `kAudioHardwareNotRunningError`
/// whenever the default output is an HDMI TV, AirPlay display, or screen-mirroring
/// sink), input-only `AUHAL` binds strictly to the chosen microphone and never
/// touches any output hardware.
final class AudioCapture: @unchecked Sendable {
    let tape = PCMTape()
    let preferredDeviceUID: String
    /// Loudness, 0...1, about every 20 ms; called on the main queue.
    var onLevels: (@Sendable ([Float]) -> Void)?
    /// The microphone went away and no other could take over; called on
    /// the main queue. What was recorded until then is on the tape.
    var onLost: (@Sendable () -> Void)?

    private struct ListenerToken {
        let objectID: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private var session: CaptureSession?
    private var listeners: [ListenerToken] = []
    private let lock = NSLock()
    private var running = false

    /// Name of the currently active microphone, when running.
    var activeDeviceName: String? {
        lock.withLock { session?.device.name }
    }

    init(preferredDeviceUID: String = "") {
        self.preferredDeviceUID = preferredDeviceUID
    }

    deinit {
        stop()
    }

    func start() throws {
        stop()
        let newSession = try startBestCandidate()
        let newListeners = installListeners(for: newSession.device)
        lock.withLock {
            session = newSession
            listeners = newListeners
            running = true
        }
    }

    func stop() {
        let (oldSession, oldListeners): (CaptureSession?, [ListenerToken]) = lock.withLock {
            running = false
            let s = session
            let l = listeners
            session = nil
            listeners = []
            return (s, l)
        }
        removeListeners(oldListeners)
        oldSession?.dispose()
    }

    private func startBestCandidate() throws -> CaptureSession {
        let devices = AudioDevices.inputs()
        let ordered = AudioInputPolicy.orderedCandidates(
            devices: devices.map(\.descriptor),
            preferredUID: preferredDeviceUID
        )
        let byUID = Dictionary(uniqueKeysWithValues: devices.map { ($0.uid, $0) })
        let candidates = ordered.compactMap { byUID[$0.uid] }
        guard !candidates.isEmpty else { throw CaptureError.noInput }

        var lastError: Error = CaptureError.noInput
        for candidate in candidates {
            do {
                let s = try CaptureSession.start(
                    device: candidate,
                    tape: tape,
                    onLevels: onLevels
                )
                if candidate.uid != candidates.first?.uid {
                    NSLog("Murmur: fell back to microphone '%@' (id=%u)", candidate.name, candidate.deviceID)
                }
                return s
            } catch {
                NSLog("Murmur: microphone '%@' (id=%u) failed to start: %@", candidate.name, candidate.deviceID, "\(error)")
                lastError = error
            }
        }
        throw lastError
    }

    private func handleDeviceChange(watchedDeviceID: AudioDeviceID) {
        let (isRunning, oldSession, oldListeners): (Bool, CaptureSession?, [ListenerToken]) = lock.withLock {
            guard running, session?.device.deviceID == watchedDeviceID else {
                return (false, nil, [])
            }
            let s = session
            let l = listeners
            session = nil
            listeners = []
            return (true, s, l)
        }
        guard isRunning else { return }
        removeListeners(oldListeners)
        oldSession?.dispose()

        do {
            let next = try startBestCandidate()
            let nextListeners = installListeners(for: next.device)
            let stillRunning: Bool = lock.withLock {
                guard running else { return false }
                session = next
                listeners = nextListeners
                return true
            }
            if !stillRunning {
                removeListeners(nextListeners)
                next.dispose()
            }
        } catch {
            NSLog("Murmur: could not restart the microphone: %@", "\(error)")
            lock.withLock { running = false }
            onLost?()
        }
    }

    private func handleDefaultInputChanged() {
        let activeDevice: AudioInputDevice? = lock.withLock { running ? session?.device : nil }
        guard let activeDevice else { return }
        let devices = AudioDevices.inputs()
        guard let newDefault = devices.first(where: \.isDefault) else { return }
        guard AudioInputPolicy.shouldFollowDefaultInputChange(
            current: activeDevice.descriptor,
            newDefault: newDefault.descriptor,
            preferredUID: preferredDeviceUID
        ) else { return }
        handleDeviceChange(watchedDeviceID: activeDevice.deviceID)
    }

    private func installListeners(for device: AudioInputDevice) -> [ListenerToken] {
        var tokens: [ListenerToken] = []
        let watchedID = device.deviceID

        func add(objectID: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, handler: @escaping () -> Void) {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                handler()
            }
            if AudioObjectAddPropertyListenerBlock(objectID, &address, DispatchQueue.main, block) == noErr {
                tokens.append(ListenerToken(objectID: objectID, address: address, block: block))
            }
        }

        // Watch only input-side events on the active microphone (never output changes).
        add(objectID: watchedID, selector: kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal) { [weak self] in
            self?.handleDeviceChange(watchedDeviceID: watchedID)
        }
        add(objectID: watchedID, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal) { [weak self] in
            self?.handleDeviceChange(watchedDeviceID: watchedID)
        }
        add(objectID: watchedID, selector: kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput) { [weak self] in
            self?.handleDeviceChange(watchedDeviceID: watchedID)
        }

        if preferredDeviceUID.isEmpty {
            add(objectID: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal) { [weak self] in
                self?.handleDefaultInputChanged()
            }
        }

        return tokens
    }

    private func removeListeners(_ tokens: [ListenerToken]) {
        for var token in tokens {
            _ = AudioObjectRemovePropertyListenerBlock(token.objectID, &token.address, DispatchQueue.main, token.block)
        }
    }
}

/// Owns one live input-only `AUHAL` unit and its pre-allocated conversion buffers.
/// Retained across the HAL I/O callback via `refCon` and released strictly after
/// `AudioOutputUnitStop` + `AudioComponentInstanceDispose` complete synchronously.
private final class CaptureSession: @unchecked Sendable {
    let device: AudioInputDevice
    private let audioUnit: AudioComponentInstance
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private var inBuffer: AVAudioPCMBuffer
    private var outBuffer: AVAudioPCMBuffer
    private let tape: PCMTape
    private let onLevels: (@Sendable ([Float]) -> Void)?
    private let levelWindowFrames: Int
    private let sampleRateRatio: Double
    private var refCon: UnsafeMutableRawPointer?
    private var disposed = false

    private init(
        device: AudioInputDevice,
        audioUnit: AudioComponentInstance,
        converter: AVAudioConverter,
        inFormat: AVAudioFormat,
        outFormat: AVAudioFormat,
        inBuffer: AVAudioPCMBuffer,
        outBuffer: AVAudioPCMBuffer,
        tape: PCMTape,
        onLevels: (@Sendable ([Float]) -> Void)?
    ) {
        self.device = device
        self.audioUnit = audioUnit
        self.converter = converter
        self.inFormat = inFormat
        self.outFormat = outFormat
        self.inBuffer = inBuffer
        self.outBuffer = outBuffer
        self.tape = tape
        self.onLevels = onLevels
        self.levelWindowFrames = max(1, Int(inFormat.sampleRate * 0.02))
        self.sampleRateRatio = outFormat.sampleRate / inFormat.sampleRate
    }

    static func start(
        device: AudioInputDevice,
        tape: PCMTape,
        onLevels: (@Sendable ([Float]) -> Void)?
    ) throws -> CaptureSession {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw CaptureError.noInput
        }
        var instance: AudioComponentInstance?
        try check(AudioComponentInstanceNew(component, &instance), step: "new HAL unit")
        guard let au = instance else { throw CaptureError.noInput }

        var initialized = false
        var started = false
        var retainedRefCon: UnsafeMutableRawPointer?
        defer {
            if !started {
                if initialized { _ = AudioUnitUninitialize(au) }
                _ = AudioComponentInstanceDispose(au)
                if let ptr = retainedRefCon {
                    Unmanaged<CaptureSession>.fromOpaque(ptr).release()
                }
            }
        }

        // Input-only: enable bus 1 (input) and explicitly disable bus 0 (output)
        // so CoreAudio never binds or syncs against HDMI/AirPlay/speaker outputs.
        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, UInt32(MemoryLayout<UInt32>.size)), step: "enable input")
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableOutput, UInt32(MemoryLayout<UInt32>.size)), step: "disable output")

        var devID = device.deviceID
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size)), step: "bind input device")

        var hwASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwASBD, &asbdSize), step: "read hardware format")
        guard hwASBD.mSampleRate > 0, hwASBD.mChannelsPerFrame > 0 else {
            throw CaptureError.noInput
        }

        let inFormat = try configureClientFormat(on: au, hwASBD: hwASBD)
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(DoubaoAPI.sampleRate),
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw CaptureError.converter
        }
        converter.downmix = true

        var maxFrames: UInt32 = 4096
        var maxFramesSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &maxFramesSize)
        let renderCap = max(AVAudioFrameCount(maxFrames), 4096)
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let outCap = max(AVAudioFrameCount(Double(renderCap) * ratio) + 256, 4096)

        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: renderCap),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else {
            throw CaptureError.converter
        }

        let session = CaptureSession(
            device: device,
            audioUnit: au,
            converter: converter,
            inFormat: inFormat,
            outFormat: outFormat,
            inBuffer: inBuffer,
            outBuffer: outBuffer,
            tape: tape,
            onLevels: onLevels
        )

        let ref = Unmanaged.passRetained(session).toOpaque()
        retainedRefCon = ref
        session.refCon = ref

        var callback = AURenderCallbackStruct(
            inputProc: Self.renderCallback,
            inputProcRefCon: ref
        )
        try check(AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ), step: "install input callback")

        try check(AudioUnitInitialize(au), step: "initialize HAL unit")
        initialized = true
        try check(AudioOutputUnitStart(au), step: "start HAL unit")
        started = true
        return session
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        _ = AudioOutputUnitStop(audioUnit)
        _ = AudioUnitUninitialize(audioUnit)
        _ = AudioComponentInstanceDispose(audioUnit)
        if let ptr = refCon {
            refCon = nil
            Unmanaged<CaptureSession>.fromOpaque(ptr).release()
        }
    }

    private static func configureClientFormat(on au: AudioComponentInstance, hwASBD: AudioStreamBasicDescription) throws -> AVAudioFormat {
        // Prefer standard non-interleaved Float32 matching the device's hardware
        // sample rate (1 or 2 channels so AUHAL avoids unnecessary resampling).
        let preferredChannels = min(hwASBD.mChannelsPerFrame, 2)
        if let preferred = AVAudioFormat(standardFormatWithSampleRate: hwASBD.mSampleRate, channels: preferredChannels) {
            var asbd = preferred.streamDescription.pointee
            if AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr {
                return preferred
            }
        }
        // Fallback for multi-channel (>2 ch) interfaces that insist on native channel count.
        let ch = hwASBD.mChannelsPerFrame
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | ch) else {
            throw CaptureError.converter
        }
        let native = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwASBD.mSampleRate, interleaved: false, channelLayout: layout)
        var asbd = native.streamDescription.pointee
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), step: "set capture format")
        return native
    }

    private static func check(_ status: OSStatus, step: String) throws {
        guard status == noErr else { throw CaptureError.coreAudio(status, step: step) }
    }

    private static let renderCallback: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, _, inNumberFrames, _ in
        let session = Unmanaged<CaptureSession>.fromOpaque(refCon).takeUnretainedValue()
        return session.process(ioActionFlags: ioActionFlags, timeStamp: inTimeStamp, frameCount: inNumberFrames)
    }

    private func process(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        frameCount: UInt32
    ) -> OSStatus {
        guard frameCount > 0 else { return noErr }

        if frameCount > inBuffer.frameCapacity {
            let newCap = max(AVAudioFrameCount(frameCount) * 2, 4096)
            guard let grownIn = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: newCap) else { return noErr }
            inBuffer = grownIn
            let newOutCap = max(AVAudioFrameCount(Double(newCap) * sampleRateRatio) + 256, 4096)
            if let grownOut = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: newOutCap) {
                outBuffer = grownOut
            }
        }

        // Reset every buffer slice's byte size before AudioUnitRender so a larger
        // callback after a smaller one never fails with kAudioUnitErr_TooManyFramesToProcess.
        inBuffer.frameLength = frameCount
        let byteSize = frameCount * UInt32(MemoryLayout<Float>.size)
        let abl = UnsafeMutableAudioBufferListPointer(inBuffer.mutableAudioBufferList)
        for i in 0 ..< abl.count {
            abl[i].mDataByteSize = byteSize
        }

        let renderStatus = AudioUnitRender(audioUnit, ioActionFlags, timeStamp, 1, frameCount, inBuffer.mutableAudioBufferList)
        guard renderStatus == noErr else { return renderStatus }
        inBuffer.frameLength = frameCount

        if let onLevels, let channels = inBuffer.floatChannelData {
            let n = Int(frameCount)
            let chCount = Int(inFormat.channelCount)
            var levels: [Float] = []
            var start = 0
            while start < n {
                let end = min(n, start + levelWindowFrames)
                let len = Float(max(1, end - start))
                var peakRMS: Float = 0
                for c in 0 ..< chCount {
                    let samples = channels[c]
                    var sum: Float = 0
                    for i in start ..< end { sum += samples[i] * samples[i] }
                    let rms = sqrt(sum / len)
                    if rms > peakRMS { peakRMS = rms }
                }
                let db = 20 * log10(max(peakRMS, 1e-6))
                levels.append(min(1, max(0, (db + 52) / 40)))
                start = end
            }
            DispatchQueue.main.async { onLevels(levels) }
        }

        outBuffer.frameLength = 0
        var supplied = false
        var convertError: NSError?
        let convertStatus = converter.convert(to: outBuffer, error: &convertError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return self.inBuffer
        }
        if convertStatus != .error, outBuffer.frameLength > 0, let pcm = outBuffer.int16ChannelData {
            tape.append(Data(bytes: pcm[0], count: Int(outBuffer.frameLength) * 2))
        }
        return noErr
    }
}
