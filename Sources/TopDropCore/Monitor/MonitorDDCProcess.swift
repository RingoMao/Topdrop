import Darwin
import Foundation

public protocol MonitorDDCControlling: Sendable {
    func readPower(displayID: String) async throws -> MonitorPowerReading
    func powerOff(displayID: String) async throws -> MonitorPowerRequestResult
    func displays() async throws -> [MonitorDisplay]
    func readVolume(displayID: String) async throws -> MonitorVolumeReading
    func setVolume(displayID: String, rawValue: Int) async throws -> MonitorVolumeReading
}

public struct MonitorPowerReading: Decodable, Equatable, Sendable {
    public let mode: Int
    public var isOn: Bool { mode == 1 }
    public init(mode: Int) throws {
        guard (1...5).contains(mode) else { throw MonitorDDCError.malformedResponse }
        self.mode = mode
    }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(mode: container.decode(Int.self, forKey: .mode))
    }
    private enum CodingKeys: String, CodingKey { case mode }
}

public struct MonitorPowerRequestResult: Decodable, Sendable {
    public let requested: Bool
    public let observedMode: Int?
    public init(requested: Bool, observedMode: Int?) throws {
        guard requested, observedMode.map({ (1...5).contains($0) }) ?? true else {
            throw MonitorDDCError.malformedResponse
        }
        self.requested = requested
        self.observedMode = observedMode
    }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            requested: container.decode(Bool.self, forKey: .requested),
            observedMode: container.decodeIfPresent(Int.self, forKey: .observedMode))
    }
    private enum CodingKeys: String, CodingKey { case requested, observedMode }
}

// Clients without power support retain their existing volume behavior.
extension MonitorDDCControlling {
    public func readPower(displayID: String) async throws -> MonitorPowerReading {
        throw MonitorDDCError.failed("powerReadFailed")
    }
    public func powerOff(displayID: String) async throws -> MonitorPowerRequestResult {
        throw MonitorDDCError.failed("powerReadFailed")
    }
}

public enum MonitorDDCError: Error, LocalizedError, Equatable, Sendable {
    case timedOut
    case outputTooLarge
    case malformedResponse
    case invalidVolume
    case invalidDisplayID
    case failed(String)
    case launchFailure(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut: "The monitor did not respond in time. Refresh to try again."
        case .outputTooLarge: "The monitor helper returned too much data."
        case .malformedResponse: "The monitor helper returned an invalid response."
        case .invalidVolume: "The monitor returned an invalid volume range."
        case .invalidDisplayID: "Select a connected monitor before changing its volume."
        case .failed(let message): Self.helperMessage(message)
        case .launchFailure: "The monitor helper could not start. Reinstall TopDrop or Refresh."
        }
    }

    private static func helperMessage(_ code: String) -> String {
        switch code {
        case "invalidArguments", "invalidDisplayIdentity", "invalidVolume":
            "The monitor request could not be understood."
        case "displayEnumerationFailed": "Connected monitors could not be found."
        case "timeout": "The monitor did not respond in time."
        case "displayUnavailable": "The selected monitor is disconnected."
        case "ambiguousDisplayIdentity": "More than one connected monitor has the same identity."
        case "ddcUnavailable": "This monitor connection does not support DDC control."
        case "powerReadFailed": "This monitor did not report a supported power state."
        case "monitorAlreadyOff": "The monitor already reports a low-power state. Use its power button to turn it on."
        case "powerOutcomeUnknown": "Power-off could not be confirmed. Check the monitor before trying again."
        case "volumeReadFailed":
            "The monitor did not report its volume. Check that DDC/CI is enabled in the monitor menu."
        case "volumeOutOfRange": "The monitor reported an invalid volume range."
        case "volumeWriteFailed":
            "The monitor did not accept the volume change. Check that DDC/CI is enabled in the monitor menu."
        case "volumeReadbackFailed": "The volume change could not be confirmed."
        case "responseTooLarge": "The monitor helper returned too much data."
        default: code
        }
    }
}

/// Each instance owns a serial worker. Both pipes are drained while the child runs,
/// and Foundation reaps exited children without an unbounded synchronous wait.
public final class MonitorDDCProcess: MonitorDDCControlling, @unchecked Sendable {
    public static let maximumOutputBytes = 65_536
    private let executable: URL
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "com.personal.TopDrop.monitor-ddc", qos: .userInitiated)
    // Accessed only on queue. An uninterruptible driver call must not allow a
    // second helper to enter the same transport after our response deadline.
    private var pendingTermination: Process?

    public init(executable: URL, timeout: TimeInterval = 4) {
        self.executable = executable
        self.timeout = timeout.isFinite ? max(0.05, timeout) : 4
    }

    public func displays() async throws -> [MonitorDisplay] {
        struct Response: Decodable { let displays: [MonitorDisplay] }
        let response: Response = try Self.decode(await run(["list"]))
        guard
            response.displays.allSatisfy({
                !$0.id.isEmpty && $0.id.utf8.count <= 256
                    && !$0.identity.name.isEmpty && $0.identity.name.utf8.count <= 1024
            })
        else {
            throw MonitorDDCError.malformedResponse
        }
        return response.displays
    }

    public func readVolume(displayID: String) async throws -> MonitorVolumeReading {
        try validate(displayID: displayID)
        return try Self.decode(await run(["readVolume", displayID]))
    }

    public func setVolume(displayID: String, rawValue: Int) async throws -> MonitorVolumeReading {
        try validate(displayID: displayID)
        guard (0...65_535).contains(rawValue) else { throw MonitorDDCError.invalidVolume }
        return try Self.decode(await run(["setVolume", displayID, String(rawValue)]))
    }

    public func readPower(displayID: String) async throws -> MonitorPowerReading {
        try validate(displayID: displayID)
        return try Self.decode(await run(["readPower", displayID]))
    }

    public func powerOff(displayID: String) async throws -> MonitorPowerRequestResult {
        try validate(displayID: displayID)
        return try Self.decode(await run(["powerOff", displayID]))
    }

    private func validate(displayID: String) throws {
        guard !displayID.isEmpty, displayID.utf8.count <= 256,
            !displayID.contains(where: { $0.isNewline || $0 == "\0" })
        else {
            throw MonitorDDCError.invalidDisplayID
        }
    }

    private static func decode<Response: Decodable>(_ data: Data) throws -> Response {
        do { return try JSONDecoder().decode(Response.self, from: data) } catch let error as MonitorDDCError {
            throw error
        } catch { throw MonitorDDCError.malformedResponse }
    }

    private func run(_ arguments: [String]) async throws -> Data {
        let cancellation = MonitorDDCCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        continuation.resume(returning: try execute(arguments: arguments, cancellation: cancellation))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func execute(arguments: [String], cancellation: MonitorDDCCancellation) throws -> Data {
        guard !cancellation.isCancelled else { throw CancellationError() }
        if let previous = pendingTermination {
            guard !previous.isRunning else {
                throw MonitorDDCError.failed(
                    "The previous monitor request is still stopping. Reconnect the monitor if it does not recover.")
            }
            pendingTermination = nil
        }
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        var launched = false
        defer {
            if launched { finish(process) }
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForReading.close()
            try? stderr.fileHandleForWriting.close()
        }
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        // Foundation owns child termination monitoring and reaping. Do not call
        // waitUntilExit: a driver stuck in the kernel can outlive SIGKILL.
        process.terminationHandler = { _ in }
        for handle in [stdout.fileHandleForReading, stderr.fileHandleForReading] {
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            guard flags >= 0, fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw MonitorDDCError.launchFailure("Cannot configure helper pipes.")
            }
        }
        do { try process.run(); launched = true } catch {
            throw MonitorDDCError.launchFailure(error.localizedDescription)
        }
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var out = Data(), err = Data()
        var outEnded = false, errEnded = false
        var remaining = Self.maximumOutputBytes
        while process.isRunning || !outEnded || !errEnded {
            if cancellation.isCancelled { throw CancellationError() }
            if ContinuousClock.now >= deadline { throw MonitorDDCError.timedOut }
            if !outEnded { outEnded = try Self.drain(stdout.fileHandleForReading, into: &out, remaining: &remaining) }
            if !errEnded { errEnded = try Self.drain(stderr.fileHandleForReading, into: &err, remaining: &remaining) }
            if process.isRunning || !outEnded || !errEnded { Thread.sleep(forTimeInterval: 0.005) }
        }
        if cancellation.isCancelled { throw CancellationError() }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            struct Failure: Decodable { let error: String }
            let failure =
                (try? JSONDecoder().decode(Failure.self, from: out))
                ?? (try? JSONDecoder().decode(Failure.self, from: err))
            if let message = failure?.error, !message.isEmpty {
                throw MonitorDDCError.failed(String(message.prefix(512)))
            }
            throw MonitorDDCError.failed("The monitor helper failed. Refresh to try again.")
        }
        return out
    }

    private func finish(_ process: Process) {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        let grace = ContinuousClock.now.advanced(by: .milliseconds(50))
        while process.isRunning, ContinuousClock.now < grace { Thread.sleep(forTimeInterval: 0.005) }
        if process.isRunning { pendingTermination = process }
    }

    private static func drain(_ handle: FileHandle, into data: inout Data, remaining: inout Int) throws -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                guard count <= remaining else { throw MonitorDDCError.outputTooLarge }
                data.append(contentsOf: buffer.prefix(count))
                remaining -= count
            } else if count == 0 {
                return true
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return false
            } else if errno != EINTR {
                throw MonitorDDCError.malformedResponse
            }
        }
    }
}

private final class MonitorDDCCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
