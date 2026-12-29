import Foundation
import TopDropCore

private func monitorDisplay(
    _ uuid: String = "display-a", name: String = "LG HDR 4K", vendor: UInt32 = 30,
    model: UInt32 = 100, serial: UInt32 = 200, supported: Bool = true
) -> MonitorDisplay {
    .init(
        identity: .init(uuid: uuid, name: name, vendor: vendor, model: model, serial: serial), ddcSupported: supported)
}

private func monitorOutput(
    _ name: String = "LG HDR 4K", transport: MonitorAudioTransport = .hdmi,
    native: Bool = false
) -> MonitorAudioOutput {
    .init(uid: "opaque:audio:uid", name: name, transport: transport, hasNativeVolume: native)
}

private func isUnavailable(_ route: MonitorVolumeRoute) -> Bool {
    if case .unavailable = route { return true }
    return false
}

private func withMonitorFixture(_ script: String, body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "TopDropMonitorTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("fixture")
    try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    try await body(file)
}

let monitorVolumeTests: [UnitTest] = [
    UnitTest("Monitor volume settings migrate disabled and associations roundtrip") {
        var migrated = try PropertyListDecoder().decode(
            AppSettings.self,
            from: PropertyListEncoder().encode(["completedOnboarding": true]))
        try expectEqual(migrated.monitorVolume, MonitorVolumeSettings())
        migrated.monitorVolume = .init(
            enabled: true, keyboardEnabled: true,
            associations: ["opaque:audio:uid": monitorDisplay().identity])
        let decoded = try PropertyListDecoder().decode(AppSettings.self, from: PropertyListEncoder().encode(migrated))
        try expectEqual(decoded.monitorVolume, migrated.monitorVolume)
        let partial = try JSONDecoder().decode(MonitorVolumeSettings.self, from: Data("{\"enabled\":true}".utf8))
        try expect(partial.enabled && !partial.keyboardEnabled && partial.associations.isEmpty)
    },
    UnitTest("Monitor route keeps native and non-display outputs with macOS") {
        let settings = MonitorVolumeSettings(
            enabled: true,
            associations: ["opaque:audio:uid": monitorDisplay().identity])
        for output in [monitorOutput(native: true), monitorOutput(transport: .other)] {
            try expectEqual(
                MonitorRouteResolver.resolve(output: output, displays: [monitorDisplay()], settings: settings), .native)
        }
        try expect(isUnavailable(MonitorRouteResolver.resolve(output: nil, displays: [], settings: settings)))
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(output: monitorOutput(), displays: [monitorDisplay()], settings: .init())))
    },
    UnitTest("Monitor route normalizes only case and whitespace and retains model digits") {
        let settings = MonitorVolumeSettings(enabled: true)
        let expected = monitorDisplay()
        try expectEqual(
            MonitorRouteResolver.resolve(
                output: monitorOutput("  lg  HDR\t4k "),
                displays: [expected, monitorDisplay("display-b", name: "LG HDR 5K")], settings: settings),
            .display(expected))
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput("LG-HDR-4K"),
                    displays: [expected], settings: settings)))
    },
    UnitTest("Monitor route rejects duplicate names even when only one supports DDC") {
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput(),
                    displays: [monitorDisplay(), monitorDisplay("display-b", supported: false)],
                    settings: .init(enabled: true))))
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput(),
                    displays: [monitorDisplay(supported: false)], settings: .init(enabled: true))))
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput(),
                    displays: [monitorDisplay(), monitorDisplay(name: "Different Name")], settings: .init(enabled: true)
                )))
    },
    UnitTest("Monitor saved association precedes name matching without pinning other outputs") {
        let saved = monitorDisplay("display-b", name: "Other Monitor")
        let settings = MonitorVolumeSettings(enabled: true, associations: ["opaque:audio:uid": saved.identity])
        let displays = [monitorDisplay(), saved]
        try expectEqual(
            MonitorRouteResolver.resolve(output: monitorOutput(), displays: displays, settings: settings),
            .display(saved))
        let otherOutput = MonitorAudioOutput(
            uid: "another-uid", name: "LG HDR 4K", transport: .displayPort, hasNativeVolume: false)
        try expectEqual(
            MonitorRouteResolver.resolve(output: otherOutput, displays: displays, settings: settings),
            .display(displays[0]))
    },
    UnitTest("Monitor missing binding never falls back to another same-name monitor") {
        let saved = monitorDisplay()
        let replacement = monitorDisplay("replacement", serial: 999)
        let settings = MonitorVolumeSettings(enabled: true, associations: ["opaque:audio:uid": saved.identity])
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(output: monitorOutput(), displays: [replacement], settings: settings)))
        let reusedUUID = monitorDisplay(serial: 999)
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(output: monitorOutput(), displays: [reusedUUID], settings: settings)))
    },
    UnitTest("Monitor reconnect needs unique complete hardware identity when UUID changes") {
        let saved = monitorDisplay()
        let reconnect = monitorDisplay("new-uuid")
        var settings = MonitorVolumeSettings(enabled: true, associations: ["opaque:audio:uid": saved.identity])
        try expectEqual(
            MonitorRouteResolver.resolve(output: monitorOutput(), displays: [reconnect], settings: settings),
            .display(reconnect))
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput(),
                    displays: [reconnect, monitorDisplay("duplicate-hardware")], settings: settings)))
        settings.associations["opaque:audio:uid"] = monitorDisplay(serial: 0).identity
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(
                    output: monitorOutput(),
                    displays: [monitorDisplay("new-uuid", serial: 0)], settings: settings)))
        settings.associations["opaque:audio:uid"] = saved.identity
        try expect(
            isUnavailable(
                MonitorRouteResolver.resolve(output: monitorOutput(), displays: [saved, saved], settings: settings)))
    },
    UnitTest("Monitor volume validates helper ranges and safely normalizes percentage") {
        for json in [
            "{\"current\":1,\"maximum\":0}", "{\"current\":-1,\"maximum\":100}",
            "{\"current\":101,\"maximum\":100}", "{\"current\":0,\"maximum\":65536}",
            "{\"current\":2.5,\"maximum\":100}", "{\"maximum\":100}",
        ] {
            try await expectThrows { _ = try JSONDecoder().decode(MonitorVolumeReading.self, from: Data(json.utf8)) }
        }
        let reading = try MonitorVolumeReading(current: 127, maximum: 254)
        try expectEqual(reading.percentage, 50)
        try expectEqual(reading.rawValue(forPercentage: 25), 64)
        try expectEqual(reading.rawValue(forPercentage: -50), 0)
        try expectEqual(reading.rawValue(forPercentage: 900), 254)
        try expectEqual(reading.rawValue(forPercentage: .nan), 127)
    },
    UnitTest("Monitor session repeated keys accumulate desired volume with one-step minimum") {
        var session = MonitorVolumeSession(reading: try .init(current: 5, maximum: 10))
        session.adjust(percentagePoints: 1)
        session.adjust(percentagePoints: 1)
        try expectEqual(session.desiredRaw, 7)
        try expectEqual(session.reading.current, 5)
        session.adjust(percentagePoints: -1)
        try expectEqual(session.desiredRaw, 6)
        session.adjust(percentagePoints: 1e100)
        try expectEqual(session.desiredRaw, 10)
        session.adjust(percentagePoints: -1e100)
        try expectEqual(session.desiredRaw, 0)
        session.setPercentage(60)
        session.setPercentage(.nan)
        session.adjust(percentagePoints: .infinity)
        try expectEqual(session.desiredRaw, 6)
    },
    UnitTest("Monitor mute restores confirmed current-connection volume and never invents unmute") {
        var session = MonitorVolumeSession(reading: try .init(current: 30, maximum: 100))
        session.setPercentage(80)
        try expect(session.toggleMute())
        try expectEqual(session.desiredRaw, 0)
        try expectEqual(session.preMuteRaw, 30)
        session.confirm(try .init(current: 0, maximum: 100))
        try expect(session.toggleMute())
        try expectEqual(session.desiredRaw, 30)
        try expectEqual(session.preMuteRaw, nil)
        var startupMuted = MonitorVolumeSession(reading: try .init(current: 0, maximum: 100))
        try expect(!startupMuted.toggleMute())
        try expectEqual(startupMuted.desiredRaw, 0)
        startupMuted.setPercentage(50)
        try expect(startupMuted.toggleMute())
        try expectEqual(startupMuted.desiredRaw, 0)
        try expect(!startupMuted.toggleMute())
    },
    UnitTest("Monitor confirmations preserve pending commands and adapt range changes") {
        var session = MonitorVolumeSession(reading: try .init(current: 30, maximum: 100))
        session.setPercentage(70)
        session.confirm(try .init(current: 40, maximum: 100), preserveDesired: true)
        try expectEqual(session.desiredRaw, 70)
        session.confirm(try .init(current: 140, maximum: 200), preserveDesired: false)
        try expectEqual(session.percentage, 70)
        try expect(session.toggleMute())
        session.confirm(try .init(current: 0, maximum: 100), preserveDesired: true)
        try expectEqual(session.preMuteRaw, 70)
        try expect(session.toggleMute())
        try expectEqual(session.desiredRaw, 70)
    },
    UnitTest("Monitor helper uses structured commands and validates set arguments") {
        try await withMonitorFixture(
            """
            case "$1" in
            list) printf '%s' '{"displays":[{"identity":{"uuid":"display-a","name":"LG HDR 4K","vendor":30,"model":100,"serial":200},"ddcSupported":true}]}' ;;
            readVolume) [ "$2" = 'display a;literal' ] || exit 4; printf '%s' '{"current":25,"maximum":100}' ;;
            setVolume) [ "$2" = 'display-a' ] && [ "$3" = '40' ] || exit 4; printf '%s' '{"current":40,"maximum":100}' ;;
            esac
            """
        ) { file in
            let runner = MonitorDDCProcess(executable: file)
            let displays = try await runner.displays()
            try expectEqual(displays, [monitorDisplay()])
            let read = try await runner.readVolume(displayID: "display a;literal")
            try expectEqual(read.current, 25)
            let written = try await runner.setVolume(displayID: "display-a", rawValue: 40)
            try expectEqual(written.current, 40)
            try await expectThrows { _ = try await runner.readVolume(displayID: "") }
            try await expectThrows { _ = try await runner.setVolume(displayID: "display-a", rawValue: -1) }
        }
    },
    UnitTest("Monitor helper rejects malformed success and preserves structured failure") {
        try await withMonitorFixture(
            """
            case "$1" in
            list) printf '%s' '{"displays":[]}' ;;
            readVolume) printf '%s' '{"current":200,"maximum":100}' ;;
            setVolume) printf '%s' '{"error":"Monitor is disconnected."}' >&2; exit 7 ;;
            esac
            """
        ) { file in
            let runner = MonitorDDCProcess(executable: file)
            try await expectThrows { _ = try await runner.readVolume(displayID: "display-a") }
            do {
                _ = try await runner.setVolume(displayID: "display-a", rawValue: 40)
                throw TestFailure(description: "Expected helper failure")
            } catch let error as MonitorDDCError { try expectEqual(error, .failed("Monitor is disconnected.")) }
        }
        try await withMonitorFixture("printf '%s' 'not-json'") { file in
            try await expectThrows { _ = try await MonitorDDCProcess(executable: file).displays() }
        }
    },
    UnitTest("Monitor helper diagnostic codes become actionable user messages") {
        try await withMonitorFixture("printf '%s' '{\"error\":\"volumeReadFailed\"}' >&2; exit 1") { file in
            do {
                _ = try await MonitorDDCProcess(executable: file).readVolume(displayID: "display-a")
                throw TestFailure(description: "Expected diagnostic failure")
            } catch let error as MonitorDDCError {
                try expect(error.localizedDescription.contains("DDC/CI"))
                try expect(!error.localizedDescription.contains("volumeReadFailed"))
            }
        }
    },
    UnitTest("Monitor helper drains stderr while running and bounds combined output") {
        try await withMonitorFixture(
            """
            /bin/dd if=/dev/zero bs=1024 count=40 >&2 2>/dev/null
            printf '%s' '{"displays":[]}'
            """
        ) { file in
            let displays = try await MonitorDDCProcess(executable: file, timeout: 1).displays()
            try expect(displays.isEmpty)
        }
        try await withMonitorFixture("/bin/dd if=/dev/zero bs=1024 count=100 2>/dev/null") { file in
            do {
                _ = try await MonitorDDCProcess(executable: file, timeout: 1).displays()
                throw TestFailure(description: "Expected output bound")
            } catch let error as MonitorDDCError { try expectEqual(error, .outputTooLarge) }
        }
    },
    UnitTest("Monitor helper timeout has bounded kill grace and allows subsequent command") {
        try await withMonitorFixture(
            """
            case "$1" in
            readVolume) trap '' TERM; exec /bin/sleep 10 ;;
            list) printf '%s' '{"displays":[]}' ;;
            esac
            """
        ) { file in
            let runner = MonitorDDCProcess(executable: file, timeout: 0.1)
            let started = ContinuousClock.now
            do {
                _ = try await runner.readVolume(displayID: "display-a")
                throw TestFailure(description: "Expected timeout")
            } catch let error as MonitorDDCError { try expectEqual(error, .timedOut) }
            try expect(ContinuousClock.now - started < .seconds(2))
            let displays = try await runner.displays()
            try expect(displays.isEmpty)
        }
    },
    UnitTest("Monitor helper cancellation releases serial queue and discards cancelled queued writes") {
        try await withMonitorFixture(
            """
            case "$1" in
            readVolume) exec /bin/sleep 10 ;;
            list) printf '%s' '{"displays":[]}' ;;
            setVolume) printf '%s' 'written' > "$0.marker"; printf '%s' '{"current":40,"maximum":100}' ;;
            esac
            """
        ) { file in
            let runner = MonitorDDCProcess(executable: file)
            let active = Task { try await runner.readVolume(displayID: "display-a") }
            try await Task.sleep(for: .milliseconds(30))
            let queued = Task { try await runner.setVolume(displayID: "display-a", rawValue: 40) }
            try await Task.sleep(for: .milliseconds(30))
            queued.cancel()
            let cancelledAt = ContinuousClock.now
            active.cancel()
            for task in [active, queued] {
                do {
                    _ = try await task.value; throw TestFailure(description: "Expected cancellation")
                } catch is CancellationError {}
            }
            try expect(ContinuousClock.now - cancelledAt < .seconds(2))
            let displays = try await runner.displays()
            try expect(displays.isEmpty)
            try expect(!FileManager.default.fileExists(atPath: file.path + ".marker"))
        }
    },
]
