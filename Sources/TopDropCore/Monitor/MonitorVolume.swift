import Foundation

public struct MonitorDisplayIdentity: Codable, Equatable, Sendable {
    public let uuid: String
    public let name: String
    public let vendor: UInt32
    public let model: UInt32
    public let serial: UInt32

    public init(uuid: String, name: String, vendor: UInt32, model: UInt32, serial: UInt32) {
        self.uuid = uuid
        self.name = name
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }
}

public struct MonitorDisplay: Codable, Equatable, Sendable, Identifiable {
    public let identity: MonitorDisplayIdentity
    public let ddcSupported: Bool
    public var id: String { identity.uuid }

    public init(identity: MonitorDisplayIdentity, ddcSupported: Bool) {
        self.identity = identity
        self.ddcSupported = ddcSupported
    }
}

public struct MonitorVolumeSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var keyboardEnabled: Bool
    public var associations: [String: MonitorDisplayIdentity]

    public init(
        enabled: Bool = false, keyboardEnabled: Bool = false,
        associations: [String: MonitorDisplayIdentity] = [:]
    ) {
        self.enabled = enabled
        self.keyboardEnabled = keyboardEnabled
        self.associations = associations
    }

    private enum CodingKeys: CodingKey { case enabled, keyboardEnabled, associations }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        keyboardEnabled = try values.decodeIfPresent(Bool.self, forKey: .keyboardEnabled) ?? false
        associations = try values.decodeIfPresent([String: MonitorDisplayIdentity].self, forKey: .associations) ?? [:]
    }
}

public enum MonitorAudioTransport: String, Codable, Equatable, Sendable {
    case hdmi, displayPort, other
}

public struct MonitorAudioOutput: Equatable, Sendable {
    public let uid: String
    public let name: String
    public let transport: MonitorAudioTransport
    public let hasNativeVolume: Bool

    public init(uid: String, name: String, transport: MonitorAudioTransport, hasNativeVolume: Bool) {
        self.uid = uid
        self.name = name
        self.transport = transport
        self.hasNativeVolume = hasNativeVolume
    }
}

public enum MonitorVolumeRoute: Equatable, Sendable {
    case native
    case unavailable(String)
    case display(MonitorDisplay)
}

public enum MonitorRouteResolver {
    public static func resolve(
        output: MonitorAudioOutput?, displays: [MonitorDisplay],
        settings: MonitorVolumeSettings
    ) -> MonitorVolumeRoute {
        guard settings.enabled else { return .unavailable("Monitor volume control is off.") }
        guard let output else { return .unavailable("No sound output is available.") }
        guard !output.hasNativeVolume, output.transport == .hdmi || output.transport == .displayPort else {
            return .native
        }
        let matches: [MonitorDisplay]
        if let saved = settings.associations[output.uid] {
            let uuidMatches = displays.filter { $0.identity.uuid == saved.uuid }
            if uuidMatches.count > 1 {
                return .unavailable("The saved monitor is ambiguous. Select a monitor in Settings.")
            }
            if let exact = uuidMatches.first, descriptorsAgree(saved, exact.identity) {
                matches = [exact]
            } else if saved.serial != 0, saved.vendor != 0, saved.model != 0 {
                matches = displays.filter {
                    $0.identity.serial == saved.serial && $0.identity.vendor == saved.vendor
                        && $0.identity.model == saved.model
                }
            } else {
                matches = []
            }
            guard !matches.isEmpty else {
                return .unavailable(
                    "The monitor saved for this sound output is disconnected. Select a monitor or Refresh.")
            }
        } else {
            let name = normalizedName(output.name)
            guard !name.isEmpty else { return .unavailable("Select the monitor for this sound output in Settings.") }
            // Match all displays before checking support: support is not identity.
            matches = displays.filter { normalizedName($0.identity.name) == name }
            guard !matches.isEmpty else { return .unavailable("Select the monitor for this sound output in Settings.") }
        }
        guard matches.count == 1 else {
            return .unavailable("More than one monitor matches this sound output. Select a monitor in Settings.")
        }
        guard let display = matches.first, display.ddcSupported else {
            return .unavailable("This monitor does not have a supported DDC connection.")
        }
        guard displays.filter({ $0.id == display.id }).count == 1 else {
            return .unavailable("The monitor identity is ambiguous. Refresh or reconnect the monitor.")
        }
        return .display(display)
    }

    private static func descriptorsAgree(_ saved: MonitorDisplayIdentity, _ live: MonitorDisplayIdentity) -> Bool {
        (saved.vendor == 0 || saved.vendor == live.vendor)
            && (saved.model == 0 || saved.model == live.model)
            && (saved.serial == 0 || saved.serial == live.serial)
    }

    private static func normalizedName(_ name: String) -> String {
        name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

public struct MonitorVolumeReading: Codable, Equatable, Sendable {
    public let current: Int
    public let maximum: Int
    public var percentage: Double { Double(current) * 100 / Double(maximum) }

    public init(current: Int, maximum: Int) throws {
        guard (1...65_535).contains(maximum), (0...maximum).contains(current) else {
            throw MonitorDDCError.invalidVolume
        }
        self.current = current
        self.maximum = maximum
    }

    private enum CodingKeys: CodingKey { case current, maximum }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            current: values.decode(Int.self, forKey: .current),
            maximum: values.decode(Int.self, forKey: .maximum))
    }

    public func rawValue(forPercentage percentage: Double) -> Int {
        guard percentage.isFinite else { return current }
        return Int((min(100, max(0, percentage)) * Double(maximum) / 100).rounded())
    }
}

/// Volatile state for one connection. Discard the entire session when its route changes.
public struct MonitorVolumeSession: Equatable, Sendable {
    public private(set) var reading: MonitorVolumeReading
    public private(set) var desiredRaw: Int
    public private(set) var preMuteRaw: Int?
    public var percentage: Double { Double(desiredRaw) * 100 / Double(reading.maximum) }

    public init(reading: MonitorVolumeReading) {
        self.reading = reading
        desiredRaw = reading.current
        preMuteRaw = nil
    }

    public mutating func setPercentage(_ percentage: Double) {
        guard percentage.isFinite else { return }
        desiredRaw = reading.rawValue(forPercentage: percentage)
        if desiredRaw > 0 { preMuteRaw = nil }
    }

    public mutating func adjust(percentagePoints: Double) {
        guard percentagePoints.isFinite, percentagePoints != 0 else { return }
        let magnitude = max(1, Int((min(100, abs(percentagePoints)) * Double(reading.maximum) / 100).rounded()))
        desiredRaw = min(reading.maximum, max(0, desiredRaw + (percentagePoints > 0 ? magnitude : -magnitude)))
        if desiredRaw > 0 { preMuteRaw = nil }
    }

    @discardableResult public mutating func toggleMute() -> Bool {
        if desiredRaw > 0 {
            // A pending slider value has not yet been heard. Restore only confirmed volume.
            preMuteRaw = reading.current > 0 ? reading.current : nil
            desiredRaw = 0
            return true
        }
        guard let restore = preMuteRaw, restore > 0 else { return false }
        desiredRaw = min(reading.maximum, restore)
        preMuteRaw = nil
        return true
    }

    public mutating func confirm(_ reading: MonitorVolumeReading, preserveDesired: Bool = false) {
        let desiredPercentage = percentage
        let priorMaximum = self.reading.maximum
        self.reading = reading
        desiredRaw = preserveDesired ? reading.rawValue(forPercentage: desiredPercentage) : reading.current
        if let restore = preMuteRaw {
            preMuteRaw = min(
                reading.maximum,
                max(
                    1,
                    Int((Double(restore) / Double(priorMaximum) * Double(reading.maximum)).rounded())))
        }
    }
}
