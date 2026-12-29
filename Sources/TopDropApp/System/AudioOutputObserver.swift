@preconcurrency import CoreAudio
import AudioToolbox
import Foundation
import TopDropCore

/// Observes routing and volume *capability*. It never starts audio I/O or reads samples.
@MainActor
final class AudioOutputObserver {
    var onChange: ((MonitorAudioOutput?) -> Void)?

    private var lastOutput: MonitorAudioOutput?
    private var worker: AudioHardwareWorker?

    func currentOutput() -> MonitorAudioOutput? { lastOutput }

    func verifiedOutputUID() async -> String? {
        guard let worker else { return nil }
        return await withCheckedContinuation { continuation in
            worker.queue.async { continuation.resume(returning: worker.defaultOutputUID()) }
        }
    }

    func start() {
        guard worker == nil else { return }
        let observer = AudioHardwareWorker()
        worker = observer
        observer.queue.async { [weak self] in
            observer.start { [weak self, weak observer] output in
                DispatchQueue.main.async { [weak self, weak observer] in
                    guard let self, let observer, self.worker === observer else { return }
                    self.lastOutput = output
                    self.onChange?(output)
                }
            }
        }
    }

    func stop() {
        guard let observer = worker else { return }
        worker = nil
        lastOutput = nil
        observer.queue.async { observer.stop() }
    }

    isolated deinit { stop() }
}

// All HAL calls and mutable listener state are confined to this queue. A slow USB
// audio driver can delay route discovery without blocking AppKit's event loop.
private final class AudioHardwareWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.personal.TopDrop.audio-route", qos: .utility)
    private var onChange: (@Sendable (MonitorAudioOutput?) -> Void)?
    private var queued = false
    private var forceUpdate = false

    func defaultOutputUID() -> String? {
        guard isRunning, let device = defaultDevice(),
              number(device, kAudioDevicePropertyDeviceIsAlive) == 1 else { return nil }
        return string(device, kAudioDevicePropertyDeviceUID)
    }

    private func scheduleRefresh(force: Bool) {
        guard isRunning else { return }
        forceUpdate = forceUpdate || force
        guard !queued else { return }
        queued = true
        queue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self else { return }
            queued = false
            let force = forceUpdate
            forceUpdate = false
            refresh(force: force)
        }
    }

    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private var systemListeners: [Listener] = []
    private var deviceListener: Listener?
    private var isRunning = false
    private var lastOutput: MonitorAudioOutput?

    func currentOutput() -> MonitorAudioOutput? {
        guard let device = defaultDevice(),
            number(device, kAudioDevicePropertyDeviceIsAlive) == 1,
            let uid = string(device, kAudioDevicePropertyDeviceUID),
            let name = string(device, kAudioObjectPropertyName)
        else { return nil }

        let transport: MonitorAudioTransport
        switch number(device, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeHDMI: transport = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: transport = .displayPort
        default: transport = .other
        }
        return MonitorAudioOutput(
            uid: uid, name: name, transport: transport,
            hasNativeVolume: hasNativeVolume(device)
        )
    }

    func start(onChange: @escaping @Sendable (MonitorAudioOutput?) -> Void) {
        self.onChange = onChange
        guard !isRunning else { return }
        isRunning = true
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleRefresh(force: true)
            }
            if let listener = addListener(
                object: AudioObjectID(kAudioObjectSystemObject),
                address: address(selector), block: block
            ) {
                systemListeners.append(listener)
            }
        }
        refresh(force: true)
    }

    func stop() {
        isRunning = false
        for listener in systemListeners { removeListener(listener) }
        systemListeners.removeAll()
        if let deviceListener { removeListener(deviceListener) }
        deviceListener = nil
        lastOutput = nil
    }

    private func refresh(force: Bool) {
        guard isRunning else { return }
        let device = defaultDevice()
        if deviceListener?.object != device {
            if let deviceListener { removeListener(deviceListener) }
            deviceListener = nil
            if let device {
                // Wildcards include scalar controls on any output channel, newly created
                // controls, device death, stream configuration, and name/UID changes.
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.scheduleRefresh(force: false)
                }
                deviceListener = addListener(
                    object: device,
                    address: AudioObjectPropertyAddress(
                        mSelector: kAudioObjectPropertySelectorWildcard,
                        mScope: kAudioObjectPropertyScopeWildcard,
                        mElement: kAudioObjectPropertyElementWildcard
                    ), block: block
                )
            }
        }
        let output = currentOutput()
        if force || output != lastOutput {
            lastOutput = output
            onChange?(output)
        }
    }

    private func defaultDevice() -> AudioDeviceID? {
        guard let value = number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
            value != kAudioObjectUnknown
        else { return nil }
        return value
    }

    private func hasNativeVolume(_ device: AudioDeviceID) -> Bool {
        var virtual = address(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput)
        var settable = DarwinBoolean(false)
        if AudioObjectHasProperty(device, &virtual),
            AudioObjectIsPropertySettable(device, &virtual, &settable) == noErr,
            settable.boolValue
        {
            return true
        }

        for channel in 0...outputChannelCount(device) {
            var scalar = address(
                kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: UInt32(channel))
            var writable = DarwinBoolean(false)
            if AudioObjectHasProperty(device, &scalar),
                AudioObjectIsPropertySettable(device, &scalar, &writable) == noErr,
                writable.boolValue
            {
                return true
            }
        }
        return false
    }

    private func outputChannelCount(_ device: AudioDeviceID) -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr,
            size >= MemoryLayout<AudioBufferList>.size, size <= 65_536
        else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, storage) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return min(256, buffers.reduce(0) { $0 + Int($1.mNumberChannels) })
    }

    private func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var property = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
            let value
        else { return nil }
        // The CoreAudio UID/name property contract transfers a retained CF object.
        return value.takeRetainedValue() as String
    }

    private func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private func addListener(
        object: AudioObjectID, address: AudioObjectPropertyAddress,
        block: @escaping AudioObjectPropertyListenerBlock
    ) -> Listener? {
        var address = address
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
        return Listener(object: object, address: address, block: block)
    }

    private func removeListener(_ listener: Listener) {
        var address = listener.address
        AudioObjectRemovePropertyListenerBlock(listener.object, &address, queue, listener.block)
    }
}
