@preconcurrency import AppKit
import Darwin
import Foundation
import TopDropCore

@MainActor
protocol MonitorAudioObserving: AnyObject {
    var onChange: ((MonitorAudioOutput?) -> Void)? { get set }
    func verifiedOutputUID() async -> String?
    func currentOutput() -> MonitorAudioOutput?
    func start()
    func stop()
}

extension MonitorAudioObserving {
    func verifiedOutputUID() async -> String? { currentOutput()?.uid }
}

extension AudioOutputObserver: MonitorAudioObserving {}

@MainActor
protocol MonitorKeyMonitoring: AnyObject {
    var onAction: ((MonitorVolumeKeyAction, UInt64) -> Void)? { get set }
    var onStatusChange: ((String?) -> Void)? { get set }
    func requestPermission()
    func refresh()
    func update(enabled: Bool, generation: UInt64?)
    func invalidateRoute()
    func stop()
}

extension VolumeKeyMonitor: MonitorKeyMonitoring {}

@MainActor
protocol MonitorVolumeOwnership: AnyObject {
    func acquire() -> Bool
    func release()
}

/// One owner and one command stream for the menu, Settings, and media keys.
@MainActor
final class MonitorVolumeModel: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var output: MonitorAudioOutput?
    @Published private(set) var displays: [MonitorDisplay] = []
    @Published private(set) var target: MonitorDisplay?
    @Published private(set) var status = "Off"
    @Published private(set) var keyboardStatus: String?
    @Published private(set) var volume = 0.0
    @Published private(set) var canControl = false
    @Published private(set) var canMute = false
    @Published private(set) var isBusy = false
    @Published private(set) var lastUpdated: Date?

    // Power and volume deliberately share this owner's client, queue, and lock.
    @Published private(set) var powerDisplays: [MonitorDisplay] = []
    @Published private(set) var powerStatuses: [String: String] = [:]
    @Published private(set) var powerModes: [String: Int] = [:]
    @Published private(set) var powerBusy = false
    @Published private(set) var powerDiscoveryStatus = ""
    private var powerTask: Task<Void, Never>?
    private var powerOperationUUID: String?
    private var powerBlocked: Set<String> = []

    private enum Intent {
        case absolute(Double), relative(Double), mute
    }

    private let client: any MonitorDDCControlling
    private let audio: any MonitorAudioObserving
    private let keys: any MonitorKeyMonitoring
    private let ownership: any MonitorVolumeOwnership
    private var configuration = MonitorVolumeSettings()
    private var session: MonitorVolumeSession?
    private var generation: UInt64 = 0
    private var discovery: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var intents: [Intent] = []
    private var observers: [NSObjectProtocol] = []
    private var screenRefresh: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var started = false
    private var stopping = false
    private var sleeping = false

    init(
        client: (any MonitorDDCControlling)? = nil,
        audio: (any MonitorAudioObserving)? = nil,
        keys: (any MonitorKeyMonitoring)? = nil,
        ownership: (any MonitorVolumeOwnership)? = nil
    ) {
        let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: "/unavailable"))
            .deletingLastPathComponent().appendingPathComponent("TopDropMonitorDDC")
        self.client = client ?? MonitorDDCProcess(executable: executable)
        self.audio = audio ?? AudioOutputObserver()
        self.keys = keys ?? VolumeKeyMonitor()
        self.ownership = ownership ?? MonitorVolumeFileOwnership()
        self.audio.onChange = { [weak self] output in
            guard let self else { return }
            let sameOutput = self.output == output
            refresh(manual: false, preserveMute: sameOutput)
        }
        self.keys.onStatusChange = { [weak self] message in self?.keyboardStatus = message }
        self.keys.onAction = { [weak self] action, revision in
            guard let self, revision == generation, canControl else { return }
            switch action {
            case .adjust(let amount): enqueue(.relative(amount))
            case .mute: enqueue(.mute)
            }
        }
    }

    var canAssociate: Bool {
        guard let output else { return false }
        return enabled && !output.hasNativeVolume && output.transport != .other
    }

    func apply(_ value: MonitorVolumeSettings) {
        let first = !started
        if first { startObservers() }
        guard first || value != configuration else { return }
        let keyboardPreferenceChanged =
            value.keyboardEnabled != configuration.keyboardEnabled
            || value.enabled != configuration.enabled
        configuration = value
        enabled = value.enabled
        if first || keyboardPreferenceChanged {
            if enabled { audio.start() } else { audio.stop() }
        }
        if keyboardPreferenceChanged { keys.refresh() }
        refresh(manual: false)
    }

    func requestKeyboardPermission() {
        keys.requestPermission()
        keys.refresh()
        updateKeyRoute()
    }

    func controlsOpened() {
        guard enabled, !isBusy, !sleeping else { return }
        refresh(manual: false)
    }

    func refresh(manual: Bool = true, preserveMute: Bool = true) {
        guard !stopping else { return }
        let previousSession = preserveMute ? session : nil
        let previousTarget = target
        let previousOutputUID = output?.uid
        invalidate()
        if !configuration.keyboardEnabled { keys.update(enabled: false, generation: nil) }
        if manual { keys.refresh() }
        output = audio.currentOutput()
        guard enabled else {
            keys.update(enabled: false, generation: nil)
            status = "Off"
            if powerTask == nil { ownership.release() }
            return
        }
        guard !sleeping else {
            keys.update(enabled: false, generation: nil)
            status = "Waiting for wake"
            return
        }
        guard ownership.acquire() else {
            keys.update(enabled: false, generation: nil)
            status = "Another TopDrop is controlling monitor volume. Quit that copy, then Refresh."
            return
        }
        guard powerOperationUUID == nil else {
            status = "Waiting for monitor power request"
            return
        }
        guard let output else {
            keys.update(enabled: false, generation: nil)
            status = "No sound output available"
            return
        }
        if output.hasNativeVolume || output.transport == .other {
            keys.update(enabled: false, generation: nil)
            status = "Controlled by macOS"
            return
        }
        status = "Finding monitor…"
        isBusy = true
        let revision = generation
        discovery = Task { [weak self] in
            guard let self else { return }
            do {
                let found = try await retry { try await self.client.displays() }
                guard isCurrent(revision) else { return }
                displays = found
                switch MonitorRouteResolver.resolve(output: output, displays: found, settings: configuration) {
                case .native:
                    status = "Controlled by macOS"
                case .unavailable(let message):
                    status = message
                case .display(let display):
                    // A panel can remain online after DDC off. Inspect power before
                    // claiming its volume keys; unsupported power leaves volume usable.
                    let power = try? await self.client.readPower(displayID: display.id)
                    guard isCurrent(revision) else { return }
                    if let power { recordPower(power, for: display.id) }
                    if powerBlocked.contains(display.id) {
                        status = "Monitor off or power state uncertain · use power button, then Refresh"
                        isBusy = false
                        discovery = nil
                        updateKeyRoute()
                        return
                    }
                    status = "Reading \(display.identity.name)…"
                    let reading = try await retry {
                        try await self.client.readVolume(displayID: display.identity.uuid)
                    }
                    guard await audio.verifiedOutputUID() == output.uid, isCurrent(revision) else { return }
                    target = display
                    if reading.current == 0, previousTarget == display, previousOutputUID == output.uid,
                        var previousSession
                    {
                        previousSession.confirm(reading)
                        session = previousSession
                    } else {
                        session = MonitorVolumeSession(reading: reading)
                    }
                    lastUpdated = Date()
                    canControl = true
                    status = "Connected · \(display.identity.name)"
                    updatePresentation()
                }
                isBusy = false
                discovery = nil
                updateKeyRoute()
            } catch {
                guard isCurrent(revision) else { return }
                fail(error)
            }
        }
    }

    func refreshPowerControls() {
        guard !stopping, !sleeping, powerTask == nil else { return }
        guard ownership.acquire() else {
            powerDiscoveryStatus = "Another TopDrop is controlling monitors. Quit that copy, then Refresh."
            return
        }
        powerBusy = true
        powerDiscoveryStatus = "Reading displays…"
        powerTask = Task { [weak self] in
            guard let self else { return }
            defer {
                powerBusy = false
                powerTask = nil
                if !enabled || stopping { ownership.release() }
            }
            do {
                let found = try await client.displays()
                try Task.checkCancellation()
                guard !stopping, !sleeping else { return }
                powerDisplays = found
                powerDiscoveryStatus = found.isEmpty ? "No external monitors connected" : ""
                for display in found {
                    try Task.checkCancellation()
                    guard display.ddcSupported else {
                        powerStatuses[display.id] = "DDC unavailable"
                        continue
                    }
                    do {
                        let reading = try await client.readPower(displayID: display.id)
                        try Task.checkCancellation()
                        recordPower(reading, for: display.id)
                    } catch {
                        try Task.checkCancellation()
                        powerModes[display.id] = nil
                        powerStatuses[display.id] =
                            powerBlocked.contains(display.id)
                            ? "Power state unavailable · use power button"
                            : "Power control unavailable"
                    }
                }
                if enabled { refresh(manual: false) }
            } catch {
                guard !Task.isCancelled, !stopping else { return }
                powerDiscoveryStatus = "Could not read displays. Refresh to try again."
            }
        }
    }

    func canPowerOff(_ display: MonitorDisplay) -> Bool {
        !powerBusy && !sleeping && !stopping && display.ddcSupported
            && powerModes[display.id] == 1 && !powerBlocked.contains(display.id)
    }

    func powerOff(_ display: MonitorDisplay) {
        guard canPowerOff(display), powerDisplays.filter({ $0.id == display.id }).count == 1,
            ownership.acquire()
        else { return }
        let uuid = display.id
        let previousWriter = writer
        invalidate()
        keys.update(enabled: false, generation: nil)
        powerOperationUUID = uuid
        powerBlocked.insert(uuid)
        powerBusy = true
        powerStatuses[uuid] = "Turning off…"
        powerTask = Task { [weak self] in
            guard let self else { return }
            // Cancelled volume intents must finish leaving the shared queue first.
            await previousWriter?.value
            do {
                try Task.checkCancellation()
                let result = try await client.powerOff(displayID: uuid)
                try Task.checkCancellation()
                if let mode = result.observedMode, mode != 1 {
                    recordPower(try MonitorPowerReading(mode: mode), for: uuid)
                } else {
                    powerModes[uuid] = nil
                    powerStatuses[uuid] = "Power-off requested · check monitor"
                }
            } catch {
                powerModes[uuid] = nil
                powerStatuses[uuid] = "Power-off unconfirmed · check monitor, then Refresh"
            }
            powerOperationUUID = nil
            powerBusy = false
            powerTask = nil
            if !enabled || stopping { ownership.release() }
            if !stopping, !sleeping { refresh(manual: false) }
        }
    }

    private func recordPower(_ reading: MonitorPowerReading, for uuid: String) {
        powerModes[uuid] = reading.mode
        if reading.isOn {
            powerBlocked.remove(uuid)
            powerStatuses[uuid] = "On"
        } else {
            powerBlocked.insert(uuid)
            powerStatuses[uuid] = "Off / low power · use power button"
        }
    }

    func setVolume(_ percentage: Double) { enqueue(.absolute(percentage)) }
    func toggleMute() { enqueue(.mute) }

    private func enqueue(_ intent: Intent) {
        guard canControl, target != nil, !stopping, !sleeping else { return }
        // Collapse high-frequency drags/repeats without losing mute ordering.
        if let last = intents.last {
            switch (last, intent) {
            case (.absolute, .absolute): intents.removeLast()
            default: break
            }
        }
        guard intents.count < 128 else { return }
        intents.append(intent)
        updatePresentation()
        guard writer == nil else { return }
        let revision = generation
        writer = Task { [weak self] in await self?.drain(revision: revision) }
    }

    private func drain(revision: UInt64) async {
        guard let target, let output else { return }
        isBusy = true
        status = "Updating volume…"
        do {
            // Hardware controls may have changed since the last visible read.
            if lastUpdated.map({ Date().timeIntervalSince($0) > 2 }) ?? true {
                let reading = try await retry {
                    try await self.client.readVolume(displayID: target.identity.uuid)
                }
                guard isCurrent(revision) else { return }
                session?.confirm(reading)
                lastUpdated = Date()
            }
            while isCurrent(revision), !intents.isEmpty {
                try await Task.sleep(for: .milliseconds(80))
                guard isCurrent(revision) else { return }
                let activeUID = await audio.verifiedOutputUID()
                guard isCurrent(revision) else { return }
                guard activeUID == output.uid else {
                    refresh(manual: false)
                    return
                }
                let pending = intents
                intents.removeAll()
                guard var next = session else { return }
                for intent in pending { apply(intent, to: &next) }
                session = next
                updatePresentation()
                if next.desiredRaw != next.reading.current {
                    let desired = next.desiredRaw
                    let reading = try await retry {
                        try await self.client.setVolume(displayID: target.identity.uuid, rawValue: desired)
                    }
                    guard isCurrent(revision) else { return }
                    session?.confirm(reading)
                    lastUpdated = Date()
                    updatePresentation()
                }
            }
            guard isCurrent(revision) else { return }
            writer = nil
            isBusy = false
            status = "Connected · \(target.identity.name)"
            updatePresentation()
        } catch {
            guard isCurrent(revision) else { return }
            fail(error)
        }
    }

    private func apply(_ intent: Intent, to value: inout MonitorVolumeSession) {
        switch intent {
        case .absolute(let percentage): value.setPercentage(percentage)
        case .relative(let amount): value.adjust(percentagePoints: amount)
        case .mute: _ = value.toggleMute()
        }
    }

    private func updatePresentation() {
        guard var preview = session else { return }
        for intent in intents { apply(intent, to: &preview) }
        volume = preview.percentage
        canMute = preview.desiredRaw > 0 || preview.preMuteRaw != nil
    }

    private func retry<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() } catch {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(200))
            return try await operation()
        }
    }

    private func isCurrent(_ revision: UInt64) -> Bool {
        !Task.isCancelled && !stopping && enabled && !sleeping && generation == revision
    }

    private func fail(_ error: Error) {
        invalidate()
        keys.update(enabled: false, generation: nil)
        status = "Monitor unavailable: \(error.localizedDescription) Refresh to retry."
    }

    private func invalidate() {
        generation &+= 1
        discovery?.cancel()
        writer?.cancel()
        discovery = nil
        writer = nil
        intents.removeAll()
        session = nil
        target = nil
        canControl = false
        canMute = false
        isBusy = false
        lastUpdated = nil
        keys.invalidateRoute()
    }

    private func updateKeyRoute() {
        guard enabled, configuration.keyboardEnabled, !sleeping, !stopping else {
            keys.update(enabled: false, generation: nil)
            return
        }
        if canControl {
            keys.update(enabled: true, generation: generation)
        } else if discovery != nil {
            keys.invalidateRoute()
        } else {
            keys.update(enabled: false, generation: nil)
        }
    }

    private func startObservers() {
        started = true
        let center = NSWorkspace.shared.notificationCenter
        observers.append(
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.sleeping = true
                    self.powerTask?.cancel()
                    self.invalidate()
                    self.keys.update(enabled: false, generation: nil)
                    self.status = self.enabled ? "Waiting for wake" : "Off"
                }
            })
        observers.append(
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.sleeping = false
                    self?.refresh(manual: false)
                }
            })
        observers.append(
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor in self?.updateKeyRoute() }
            })
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleScreenRefresh() }
        }
    }

    private func scheduleScreenRefresh() {
        guard enabled, !stopping, !sleeping else { return }
        if screenRefresh == nil { invalidate() }
        screenRefresh?.cancel()
        screenRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self else { return }
            screenRefresh = nil
            guard enabled, !stopping, !sleeping else { return }
            refresh(manual: false, preserveMute: false)
        }
    }

    func stop() {
        stopping = true
        screenRefresh?.cancel()
        screenRefresh = nil
        powerTask?.cancel()
        invalidate()
        keys.stop()
        audio.stop()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        ownership.release()
    }
}

@MainActor
private final class MonitorVolumeFileOwnership: MonitorVolumeOwnership {
    private var ownerFD: Int32 = -1

    func acquire() -> Bool {
        if ownerFD >= 0 { return true }
        do {
            let directory = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            ).appendingPathComponent("TopDrop", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = open(
                directory.appendingPathComponent("monitor-volume.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            ownerFD = fd
            return true
        } catch { return false }
    }

    func release() {
        guard ownerFD >= 0 else { return }
        flock(ownerFD, LOCK_UN)
        close(ownerFD)
        ownerFD = -1
    }

}
