import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem

private final class KeyActionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(MonitorVolumeKeyAction, UInt64)] = []

    func append(_ action: MonitorVolumeKeyAction, _ generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        storage.append((action, generation))
    }

    var values: [(MonitorVolumeKeyAction, UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct KeyTestFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
func runVolumeKeyMonitorTests() throws -> Int {
    let up = Int(NX_KEYTYPE_SOUND_UP)
    let down = Int(NX_KEYTYPE_SOUND_DOWN)
    let mute = Int(NX_KEYTYPE_MUTE)
    var count = 0

    func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw KeyTestFailure(description: message) }
    }

    func scenario(_ name: String, _ body: (VolumeKeyTapState, KeyActionLog) throws -> Void) throws {
        let log = KeyActionLog()
        let state = VolumeKeyTapState(action: { log.append($0, $1) }, disabled: { _, _ in })
        try body(state, log)
        count += 1
        print("PASS: Volume keys: \(name)")
    }

    try scenario("native output passes complete gestures") { state, log in
        try check(!state.handle(code: up, isDown: true, isRepeat: false, flags: []), "Captured native key down")
        try check(!state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Captured native repeat")
        try check(!state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Captured native key up")
        try check(log.values.isEmpty, "Native output emitted DDC action")
    }

    try scenario("ready route uses system repeats and preserves owned release") { state, log in
        state.route(to: 10)
        try check(state.handle(code: up, isDown: true, isRepeat: false, flags: []), "Missed initial press")
        try check(state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Missed repeat")
        try check(state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Missed owned release")
        try check(log.values.count == 2, "Release generated an extra action")
        try check(log.values.allSatisfy { $0.0 == .adjust(5) && $0.1 == 10 }, "Wrong step or route")
    }

    try scenario("mute is emitted only on initial down") { state, log in
        state.route(to: 10)
        _ = state.handle(code: mute, isDown: true, isRepeat: false, flags: [])
        _ = state.handle(code: mute, isDown: true, isRepeat: true, flags: [])
        _ = state.handle(code: mute, isDown: false, isRepeat: false, flags: [])
        try check(log.values.count == 1 && log.values[0].0 == .mute, "Repeated mute toggled again")
    }

    try scenario("Option Shift uses one percentage point in each direction") { state, log in
        state.route(to: 10)
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [.maskAlternate, .maskShift])
        _ = state.handle(code: down, isDown: true, isRepeat: false, flags: [.maskAlternate, .maskShift])
        try check(log.values.map(\.0) == [.adjust(1), .adjust(-1)], "Fine volume increments are incorrect")
    }

    for modifier: CGEventFlags in [.maskAlternate, .maskCommand, .maskControl] {
        try scenario("reserved shortcut \(modifier.rawValue) passes complete gesture") { state, log in
            state.route(to: 10)
            try check(!state.handle(code: up, isDown: true, isRepeat: false, flags: modifier), "Captured shortcut")
            try check(!state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Captured shortcut repeat")
            try check(!state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Captured shortcut release")
            try check(log.values.isEmpty, "Shortcut emitted DDC action")
        }
    }

    try scenario("output change blocks held key through release then accepts fresh press") { state, log in
        state.route(to: 10)
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [])
        state.route(to: 11)
        try check(state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Lost owned repeat")
        try check(log.values.count == 1, "Held key controlled replacement output")
        try check(state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Lost owned release")
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [])
        try check(log.values.count == 2 && log.values[1].1 == 11, "Fresh press did not use replacement output")
    }

    try scenario("temporary route loss does not resume a held key") { state, log in
        state.route(to: 10)
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [])
        state.route(to: nil)
        state.route(to: 10)
        _ = state.handle(code: up, isDown: true, isRepeat: true, flags: [])
        try check(log.values.count == 1, "Recovery resumed a held key")
    }

    try scenario("native gesture remains native when a monitor route becomes ready") { state, log in
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [])
        state.route(to: 10)
        try check(!state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Captured native gesture mid-press")
        try check(!state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Captured native release")
        try check(log.values.isEmpty, "Mid-press route activation changed volume")
    }

    try scenario("tap started mid-press waits for a fresh press") { state, log in
        state.route(to: 10)
        try check(!state.handle(code: up, isDown: true, isRepeat: true, flags: []), "Captured an orphan repeat")
        try check(!state.handle(code: up, isDown: false, isRepeat: false, flags: []), "Captured orphan release")
        _ = state.handle(code: up, isDown: true, isRepeat: false, flags: [])
        try check(log.values.count == 1, "Fresh press did not begin interception")
    }

    try scenario("idempotent route updates preserve valid repeats") { state, log in
        state.route(to: 10)
        _ = state.handle(code: down, isDown: true, isRepeat: false, flags: [])
        state.route(to: 10)
        _ = state.handle(code: down, isDown: true, isRepeat: true, flags: [])
        try check(log.values.map(\.0) == [.adjust(-5), .adjust(-5)], "Same-route update invalidated gesture")
    }

    try scenario("shortcut modifiers added during an owned press suppress actions") { state, log in
        state.route(to: 10)
        _ = state.handle(code: down, isDown: true, isRepeat: false, flags: [])
        try check(state.handle(code: down, isDown: true, isRepeat: true, flags: .maskAlternate), "Lost owned repeat")
        try check(log.values.count == 1, "Reserved modifier emitted action")
    }

    try scenario("stop clears route and press ownership") { state, log in
        state.route(to: 10)
        _ = state.handle(code: down, isDown: true, isRepeat: false, flags: [])
        state.clear()
        try check(!state.handle(code: down, isDown: false, isRepeat: false, flags: []), "Stop left owned release")
        try check(!state.handle(code: up, isDown: true, isRepeat: false, flags: []), "Stop left active routing")
        try check(log.values.count == 1, "Stop emitted action")
    }
    try scenario("replaced tap ignores a queued disable notification from its predecessor") { state, _ in
        let predecessor = state.disable()
        try check(state.isCurrentLifecycle(predecessor), "Current disable notification was rejected")
        state.clear()
        state.route(to: 10)
        try check(!state.isCurrentLifecycle(predecessor), "Old tap failure could disable a replacement tap")
    }
    try scenario("system-defined decoder recognizes only volume transitions") { state, log in
        state.route(to: 10)
        func send(code: Int, transition: Int, subtype: Int16 = 8) throws -> Bool {
            guard
                let native = NSEvent.otherEvent(
                    with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, subtype: subtype,
                    data1: (code << 16) | (transition << 8), data2: -1
                ), let event = native.cgEvent
            else {
                throw KeyTestFailure(description: "Could not construct an unposted event fixture")
            }
            let proxy = OpaquePointer(bitPattern: 1)!
            return volumeKeyTapCallback(
                proxy, event.type, event, Unmanaged.passUnretained(state).toOpaque()) == nil
        }
        try check(!(try send(code: up, transition: 0x0a, subtype: 7)), "Captured non-key system event")
        try check(!(try send(code: Int(NX_KEYTYPE_PLAY), transition: 0x0a)), "Captured playback control")
        try check(!(try send(code: up, transition: 0x09)), "Captured unknown transition")
        try check(try send(code: up, transition: 0x0a), "Volume down event was not decoded")
        try check(try send(code: up, transition: 0x0b), "Owned volume up event was not decoded")
        try check(log.values.count == 1 && log.values[0].0 == .adjust(5), "Decoded event emitted wrong action")
    }
    return count
}

@main
struct MonitorAppSystemTestRunner {
    @MainActor
    static func main() async {
        do {
            let keyCount = try runVolumeKeyMonitorTests()
            let modelCount = try await runMonitorVolumeModelTests()
            let count = keyCount + modelCount
            print("Monitor app system tests passed: \(count). No event tap or audio playback was started.")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }
}
