@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hidsystem

enum MonitorVolumeKeyAction: Equatable, Sendable {
    /// Percentage points, in the shared 0...100 volume range.
    case adjust(Double)
    case mute
}

/// The event tap only decodes events and takes this short lock. DDC work and
/// published state changes always happen asynchronously on the main actor.
final class VolumeKeyTapState: @unchecked Sendable {
    private struct Press {
        let consumed: Bool
        var generation: UInt64?
    }
    private let lock = NSLock()
    private var generation: UInt64?
    private var held: [Int: Press] = [:]
    private var lifecycle: UInt64 = 0
    let action: @Sendable (MonitorVolumeKeyAction, UInt64) -> Void
    let disabled: @Sendable (CGEventType, UInt64) -> Void

    init(
        action: @escaping @Sendable (MonitorVolumeKeyAction, UInt64) -> Void,
        disabled: @escaping @Sendable (CGEventType, UInt64) -> Void
    ) {
        self.action = action
        self.disabled = disabled
    }

    func route(to next: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        guard generation != next else { return }
        generation = next
        // Continue swallowing owned releases, but never redirect a held press
        // to a different monitor (or resume it after a temporarily lost route).
        for code in held.keys { held[code]?.generation = nil }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        generation = nil
        held.removeAll()
        lifecycle &+= 1
    }

    func disable() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation = nil
        for code in held.keys { held[code]?.generation = nil }
        return lifecycle
    }

    func isCurrentLifecycle(_ value: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == lifecycle
    }

    func handle(code: Int, isDown: Bool, isRepeat: Bool, flags: CGEventFlags) -> Bool {
        lock.lock()
        var pending: (MonitorVolumeKeyAction, UInt64)?
        let consumed: Bool
        if !isDown {
            consumed = held.removeValue(forKey: code)?.consumed ?? false
        } else {
            let preservesShortcut =
                flags.contains(.maskCommand) || flags.contains(.maskControl)
                || (flags.contains(.maskAlternate) && !flags.contains(.maskShift))
            if !isRepeat {
                let ownsPress = generation != nil && !preservesShortcut
                held[code] = Press(consumed: ownsPress, generation: ownsPress ? generation : nil)
            } else if held[code] == nil {
                // Starting interception mid-press must not capture its repeats.
                held[code] = Press(consumed: false, generation: nil)
            }
            let press = held[code]!
            consumed = press.consumed
            if consumed, !preservesShortcut,
                let current = generation, press.generation == current
            {
                if code == Int(NX_KEYTYPE_MUTE) {
                    if !isRepeat { pending = (.mute, current) }
                } else {
                    let step = flags.contains(.maskAlternate) && flags.contains(.maskShift) ? 1.0 : 5.0
                    pending = (.adjust(code == Int(NX_KEYTYPE_SOUND_UP) ? step : -step), current)
                }
            }
        }
        lock.unlock()
        if let (event, generation) = pending { action(event, generation) }
        return consumed
    }
}

let volumeKeyTapCallback: CGEventTapCallBack = { _, type, event, context in
    guard let context else { return Unmanaged.passUnretained(event) }
    let state = Unmanaged<VolumeKeyTapState>.fromOpaque(context).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let lifecycle = state.disable()
        state.disabled(type, lifecycle)
        return Unmanaged.passUnretained(event)
    }
    guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
        let native = NSEvent(cgEvent: event), native.subtype.rawValue == 8
    else { return Unmanaged.passUnretained(event) }

    // NX_SYSDEFINED encoding follows MediaKeyTap (MIT), Nicholas Hurden.
    // See THIRD_PARTY_NOTICES.md in the app's Resources for the bundled license.
    let code = (native.data1 >> 16) & 0xffff
    guard code == Int(NX_KEYTYPE_SOUND_UP) || code == Int(NX_KEYTYPE_SOUND_DOWN) || code == Int(NX_KEYTYPE_MUTE)
    else { return Unmanaged.passUnretained(event) }
    let keyFlags = native.data1 & 0xffff
    let transition = (keyFlags >> 8) & 0xff
    guard transition == 0x0a || transition == 0x0b else { return Unmanaged.passUnretained(event) }
    let consumed = state.handle(
        code: code, isDown: transition == 0x0a,
        isRepeat: (keyFlags & 1) != 0, flags: event.flags
    )
    return consumed ? nil : Unmanaged.passUnretained(event)
}

@MainActor
final class VolumeKeyMonitor {
    var onAction: ((MonitorVolumeKeyAction, UInt64) -> Void)?
    var onStatusChange: ((String?) -> Void)?

    var hasPermission: Bool { AXIsProcessTrusted() }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var desiredEnabled = false
    private var desiredGeneration: UInt64?
    private var timeoutRecoveryUsed = false
    private var terminalFailure: String?
    private var lastStatus: String?
    private lazy var state = VolumeKeyTapState(
        action: { [weak self] action, generation in
            Task { @MainActor [weak self] in
                guard let self, self.desiredEnabled,
                    self.desiredGeneration == generation, self.terminalFailure == nil,
                    self.hasPermission
                else { return }
                self.onAction?(action, generation)
            }
        },
        disabled: { [weak self] type, lifecycle in
            Task { @MainActor [weak self] in self?.tapDisabled(type, lifecycle: lifecycle) }
        }
    )

    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refresh()
    }

    func update(enabled: Bool, generation: UInt64?) {
        desiredEnabled = enabled
        desiredGeneration = enabled ? generation : nil
        guard enabled else {
            removeTap()
            setStatus(nil)
            return
        }
        guard hasPermission else {
            removeTap()
            setStatus("Allow TopDrop in System Settings → Privacy & Security → Accessibility to use volume keys.")
            return
        }
        guard terminalFailure == nil else {
            state.route(to: nil)
            setStatus(terminalFailure)
            return
        }
        if tap == nil { installTap() }
        guard tap != nil else { return }
        state.route(to: generation)
        setStatus(nil)
    }

    /// Suspend DDC actions while resolving an output, retaining owned releases
    /// and the existing failure/recovery budget until the next ready route.
    func invalidateRoute() {
        desiredGeneration = nil
        state.route(to: nil)
    }

    /// Explicit user recovery; ordinary route updates cannot loop tap retries.
    func refresh() {
        removeTap()
        terminalFailure = nil
        timeoutRecoveryUsed = false
        update(enabled: desiredEnabled, generation: desiredGeneration)
    }

    func stop() {
        desiredEnabled = false
        desiredGeneration = nil
        removeTap()
        terminalFailure = nil
        timeoutRecoveryUsed = false
        setStatus(nil)
    }

    isolated deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    private func installTap() {
        let mask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        guard
            let newTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: volumeKeyTapCallback,
                userInfo: Unmanaged.passUnretained(state).toOpaque()
            )
        else {
            terminalFailure = "Volume keys could not start. Check Accessibility access, then select Refresh."
            state.route(to: nil)
            setStatus(terminalFailure)
            return
        }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
            CFMachPortInvalidate(newTap)
            terminalFailure = "Volume keys could not start. Select Refresh to try again."
            setStatus(terminalFailure)
            return
        }
        tap = newTap
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
    }

    private func tapDisabled(_ type: CGEventType, lifecycle: UInt64) {
        guard state.isCurrentLifecycle(lifecycle), desiredEnabled, let tap else { return }
        guard hasPermission else {
            removeTap()
            setStatus("Accessibility access was removed. Allow TopDrop, then select Refresh to use volume keys.")
            return
        }
        if type == .tapDisabledByTimeout, !timeoutRecoveryUsed {
            timeoutRecoveryUsed = true
            CGEvent.tapEnable(tap: tap, enable: true)
            state.route(to: desiredGeneration)
            return
        }
        terminalFailure = "Volume key interception stopped. Select Refresh to try again."
        removeTap()
        setStatus(terminalFailure)
    }

    private func removeTap() {
        state.clear()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    private func setStatus(_ status: String?) {
        guard status != lastStatus else { return }
        lastStatus = status
        onStatusChange?(status)
    }
}
