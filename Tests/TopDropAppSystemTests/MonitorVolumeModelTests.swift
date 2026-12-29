import AppKit
import Foundation
import TopDropCore

private struct MonitorModelFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
private func checkMonitor(_ condition: Bool, _ message: String) throws {
    if !condition { throw MonitorModelFailure(description: message) }
}

@MainActor
private func waitForMonitor(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !predicate() {
        if ContinuousClock.now > deadline { throw MonitorModelFailure(description: "Model did not settle") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private final class FakeMonitorAudio: MonitorAudioObserving {
    var onChange: ((MonitorAudioOutput?) -> Void)?
    var output: MonitorAudioOutput?
    init(_ output: MonitorAudioOutput?) { self.output = output }
    func currentOutput() -> MonitorAudioOutput? { output }
    func start() {}
    func stop() {}
    func select(_ output: MonitorAudioOutput?) {
        self.output = output
        onChange?(output)
    }
}

@MainActor
private final class FakeMonitorKeys: MonitorKeyMonitoring {
    var onAction: ((MonitorVolumeKeyAction, UInt64) -> Void)?
    var onStatusChange: ((String?) -> Void)?
    var generation: UInt64?
    var enabled = false
    func requestPermission() {}
    func refresh() {}
    func invalidateRoute() { generation = nil }
    func update(enabled: Bool, generation: UInt64?) { self.enabled = enabled; self.generation = generation }
    func stop() { enabled = false; generation = nil }
}

@MainActor
private final class FakeMonitorOwnership: MonitorVolumeOwnership {
    var available = true
    var released = false
    func acquire() -> Bool { available }
    func release() { released = true }
}

private actor FakeMonitorClient: MonitorDDCControlling {
    let connected: [MonitorDisplay]
    var values: [String: MonitorVolumeReading]
    var writes: [(String, Int)] = []
    var powers: [String: Int] = [:]
    var powerWrites: [String] = []
    var failPower = false
    var calls = 0
    var failWrites = false
    var writeDelay = false

    init(_ displays: [MonitorDisplay], values: [String: MonitorVolumeReading]) {
        connected = displays
        self.values = values
    }

    func readPower(displayID: String) async throws -> MonitorPowerReading {
        try .init(mode: powers[displayID] ?? 1)
    }
    func powerOff(displayID: String) async throws -> MonitorPowerRequestResult {
        powerWrites.append(displayID)
        if failPower { throw MonitorDDCError.timedOut }
        powers[displayID] = 5
        return try .init(requested: true, observedMode: 5)
    }
    func configurePower(_ uuid: String, mode: Int, fail: Bool = false) {
        powers[uuid] = mode
        failPower = fail
    }
    func powerTargets() -> [String] { powerWrites }
    func displays() async throws -> [MonitorDisplay] { calls += 1; return connected }
    func readVolume(displayID: String) async throws -> MonitorVolumeReading {
        calls += 1
        guard let value = values[displayID] else { throw MonitorModelFailure(description: "Missing fixture") }
        return value
    }
    func setVolume(displayID: String, rawValue: Int) async throws -> MonitorVolumeReading {
        calls += 1
        writes.append((displayID, rawValue))
        if failWrites { throw MonitorModelFailure(description: "Injected write failure") }
        guard let current = values[displayID] else { throw MonitorModelFailure(description: "Missing fixture") }
        let value = try MonitorVolumeReading(current: rawValue, maximum: current.maximum)
        values[displayID] = value
        if writeDelay {
            // Deliberately return even after cancellation, like a completed hardware request.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { continuation.resume() }
            }
        }
        return value
    }
    func configure(failWrites: Bool = false, writeDelay: Bool = false) {
        self.failWrites = failWrites
        self.writeDelay = writeDelay
    }
    func writtenValues() -> [Int] { writes.map { $0.1 } }
    func writtenTargets() -> [String] { writes.map { $0.0 } }
    func callCount() -> Int { calls }
}

@MainActor
func runMonitorVolumeModelTests() async throws -> Int {
    let first = MonitorDisplay(
        identity: .init(uuid: "display-a", name: "Monitor A", vendor: 1, model: 2, serial: 3), ddcSupported: true)
    let second = MonitorDisplay(
        identity: .init(uuid: "display-b", name: "Monitor B", vendor: 1, model: 4, serial: 5), ddcSupported: true)
    let outputA = MonitorAudioOutput(uid: "audio-a", name: "Monitor A", transport: .hdmi, hasNativeVolume: false)
    let outputB = MonitorAudioOutput(uid: "audio-b", name: "Monitor B", transport: .displayPort, hasNativeVolume: false)
    let native = MonitorAudioOutput(uid: "speakers", name: "Speakers", transport: .other, hasNativeVolume: true)
    let active = MonitorVolumeSettings(enabled: true, keyboardEnabled: true)
    var count = 0

    func fixture(maximum: Int = 100, current: Int = 30) throws -> (
        MonitorVolumeModel, FakeMonitorClient, FakeMonitorAudio, FakeMonitorKeys, FakeMonitorOwnership
    ) {
        let client = FakeMonitorClient(
            [first, second],
            values: [
                "display-a": try .init(current: current, maximum: maximum),
                "display-b": try .init(current: 70, maximum: 100),
            ])
        let audio = FakeMonitorAudio(outputA)
        let keys = FakeMonitorKeys()
        let ownership = FakeMonitorOwnership()
        return (
            MonitorVolumeModel(client: client, audio: audio, keys: keys, ownership: ownership),
            client, audio, keys, ownership
        )
    }

    do {
        let (model, client, _, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(.init())
        try checkMonitor(await client.callCount() == 0, "Off must not invoke hardware helper")
        try checkMonitor(!keys.enabled && !model.canControl, "Off must not own volume keys")
        count += 1
    }
    do {
        let (model, client, audio, keys, _) = try fixture()
        defer { model.stop() }
        audio.select(native)
        model.apply(active)
        try checkMonitor(await client.callCount() == 0, "Native outputs must not invoke DDC")
        try checkMonitor(!keys.enabled && model.status == "Controlled by macOS", "Native keys must pass through")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        try checkMonitor(model.volume == 30 && keys.enabled, "Startup should read actual volume")
        try checkMonitor(await client.writtenValues().isEmpty, "Startup must never restore/write volume")
        for value in 31...65 { model.setVolume(Double(value)) }
        try await Task.sleep(for: .milliseconds(160))
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(await client.writtenValues() == [65], "Consecutive slider changes must coalesce")
        count += 1
    }
    do {
        let (model, client, _, _, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        model.toggleMute()
        try await Task.sleep(for: .milliseconds(150))
        try await waitForMonitor { !model.isBusy }
        model.controlsOpened()
        try await waitForMonitor { model.canControl }
        try checkMonitor(model.volume == 0 && model.canMute, "Reopening menu must preserve unmute value")
        model.refresh()
        try await waitForMonitor { model.canControl }
        model.toggleMute()
        try await Task.sleep(for: .milliseconds(150))
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(
            await client.writtenValues() == [0, 30], "Mute/Refresh/unmute must restore actual prior level")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture(maximum: 10, current: 0)
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        try checkMonitor(!model.canMute, "Startup zero must not invent unmute level")
        for _ in 0..<5 { keys.onAction?(.adjust(1), keys.generation!) }
        try await Task.sleep(for: .milliseconds(150))
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(await client.writtenValues() == [5], "Fine key steps must retain minimum hardware increment")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture(current: 100)
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        keys.onAction?(.adjust(5), keys.generation!)
        keys.onAction?(.adjust(-5), keys.generation!)
        try await Task.sleep(for: .milliseconds(150))
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(await client.writtenValues() == [95], "Key direction change at a limit must not cancel out")
        count += 1
    }
    do {
        let (model, client, audio, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        let oldGeneration = keys.generation!
        await client.configure(writeDelay: true)
        model.setVolume(45)
        try await Task.sleep(for: .milliseconds(120))
        try checkMonitor(await client.writtenValues() == [45], "Fixture should have an in-flight write")
        model.setVolume(55)
        audio.select(outputB)
        try await waitForMonitor { model.target == second && model.canControl }
        keys.onAction?(.adjust(5), oldGeneration)
        try await Task.sleep(for: .milliseconds(350))
        try checkMonitor(model.target == second && model.volume == 70, "Stale write must not overwrite new target UI")
        try checkMonitor(
            await client.writtenTargets() == ["display-a"], "Old queued slider/key must never reach new monitor")
        count += 1
    }
    do {
        let (model, client, _, keys, ownership) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        model.setVolume(80)
        model.apply(.init())
        try await Task.sleep(for: .milliseconds(120))
        try checkMonitor(await client.writtenValues().isEmpty, "Off must cancel queued writes")
        try checkMonitor(!keys.enabled && ownership.released, "Off must release key/instance ownership")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        await client.configure(failWrites: true)
        model.setVolume(80)
        try await Task.sleep(for: .milliseconds(400))
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(!model.canControl && !keys.enabled, "Write failure must release interception")
        try checkMonitor(await client.writtenValues().count == 2, "Write failure must retry only once")
        await client.configure()
        model.refresh()
        try await waitForMonitor { model.canControl }
        try checkMonitor(model.volume == 30, "Refresh must read actual value after failure")
        count += 1
    }
    do {
        let (model, client, _, _, ownership) = try fixture()
        defer { model.stop() }
        ownership.available = false
        model.apply(active)
        try checkMonitor(
            await client.callCount() == 0 && !model.canControl, "Other TopDrop owner must block hardware access")
        count += 1
    }
    do {
        let (model, _, audio, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        let previousGeneration = keys.generation
        model.refresh(manual: false)
        try checkMonitor(
            keys.enabled && keys.generation == nil,
            "Automatic rediscovery must retain the tap while suspending its route")
        try await waitForMonitor { model.canControl }
        try checkMonitor(
            keys.enabled && keys.generation != previousGeneration,
            "Completed rediscovery must require a fresh route generation")
        audio.select(native)
        try checkMonitor(!keys.enabled, "Switching to native audio must release the tap")
        audio.select(outputA)
        try await waitForMonitor { model.canControl }
        audio.select(nil)
        try checkMonitor(!keys.enabled, "Losing the audio output must release the tap")
        count += 1
    }
    do {
        let (model, client, audio, _, _) = try fixture()
        defer { model.stop() }
        audio.select(native)
        model.apply(.init())
        model.refreshPowerControls()
        try await waitForMonitor { !model.powerBusy }
        try checkMonitor(model.canPowerOff(first), "Power must work with volume disabled and native audio")
        model.powerOff(first)
        try await waitForMonitor { !model.powerBusy }
        try checkMonitor(await client.powerTargets() == [first.id], "Power must target the explicit monitor once")
        try checkMonitor(model.powerModes[first.id] == 5, "Power state must use observed readback")
        count += 1
    }
    do {
        let (model, client, audio, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        model.refreshPowerControls()
        try await waitForMonitor { !model.powerBusy && model.canControl }
        let oldGeneration = keys.generation!
        model.setVolume(85)
        model.powerOff(first)
        audio.select(outputB)
        keys.onAction?(.adjust(5), oldGeneration)
        try await waitForMonitor { !model.powerBusy && model.target == second }
        try checkMonitor(await client.writtenValues().isEmpty, "Power must cancel pending slider/key writes")
        try checkMonitor(await client.powerTargets() == [first.id], "Audio changes must never redirect power")
        audio.select(outputA)
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(!model.canControl && !keys.enabled, "Off panel remaining online must not own volume keys")
        await client.configurePower(first.id, mode: 1)
        model.refreshPowerControls()
        try await waitForMonitor { !model.powerBusy && model.canControl }
        try checkMonitor(model.powerModes[first.id] == 1, "Refresh must recover after physical power-on")
        count += 1
    }
    do {
        let (model, client, _, _, _) = try fixture()
        defer { model.stop() }
        model.apply(.init())
        model.refreshPowerControls()
        try await waitForMonitor { !model.powerBusy }
        await client.configurePower(first.id, mode: 1, fail: true)
        model.powerOff(first)
        model.powerOff(second)
        try await waitForMonitor { !model.powerBusy }
        try checkMonitor(
            await client.powerTargets() == [first.id], "Timeout must not retry or accept another power command")
        try checkMonitor(!model.canPowerOff(first), "Uncertain result must require a fresh read before retry")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture()
        defer { model.stop() }
        await client.configurePower(first.id, mode: 5)
        model.apply(active)
        try await waitForMonitor { !model.isBusy }
        try checkMonitor(!model.canControl && !keys.enabled, "App startup must detect an already-off panel")
        try checkMonitor(await client.powerTargets().isEmpty, "Launch must never replay power actions")
        count += 1
    }
    do {
        let (model, client, _, keys, _) = try fixture()
        defer { model.stop() }
        model.apply(active)
        try await waitForMonitor { model.canControl }
        let before = await client.callCount()
        for _ in 0..<40 {
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        try checkMonitor(keys.generation == nil, "Hub reconfiguration must invalidate the old route immediately")
        try await waitForMonitor { model.canControl }
        try checkMonitor(await client.callCount() == before + 2, "A burst should discover and read volume only once")
        count += 1
    }
    print("PASS \(count) monitor model integration scenarios")
    return count
}
