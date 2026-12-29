@preconcurrency import AppKit
import Foundation
import SwiftUI
import TopDropCore

private struct PreviewFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
private final class PreviewAudio: MonitorAudioObserving {
    var onChange: ((MonitorAudioOutput?) -> Void)?
    func currentOutput() -> MonitorAudioOutput? {
        .init(uid: "preview-audio", name: "LG HDR 4K", transport: .hdmi, hasNativeVolume: false)
    }
    func start() {}
    func stop() {}
}

@MainActor
private final class PreviewKeys: MonitorKeyMonitoring {
    var onAction: ((MonitorVolumeKeyAction, UInt64) -> Void)?
    var onStatusChange: ((String?) -> Void)?
    func requestPermission() {}
    func refresh() {}
    func update(enabled: Bool, generation: UInt64?) {}
    func invalidateRoute() {}
    func stop() {}
}

@MainActor
private final class PreviewOwnership: MonitorVolumeOwnership {
    func acquire() -> Bool { true }
    func release() {}
}

private actor PreviewClient: MonitorDDCControlling {
    let unavailable: Bool
    init(unavailable: Bool) { self.unavailable = unavailable }
    func readPower(displayID: String) async throws -> MonitorPowerReading {
        if displayID == "preview-lg-dual" { throw MonitorDDCError.failed("powerReadFailed") }
        return try .init(mode: 1)
    }
    func displays() async throws -> [MonitorDisplay] {
        [
            .init(
                identity: .init(uuid: "preview-lg-hdr", name: "LG HDR 4K", vendor: 30, model: 100, serial: 200),
                ddcSupported: true),
            .init(
                identity: .init(uuid: "preview-lg-dual", name: "LG SDQHD", vendor: 30, model: 101, serial: 201),
                ddcSupported: true),
        ]
    }
    func readVolume(displayID: String) async throws -> MonitorVolumeReading {
        if unavailable { throw MonitorDDCError.failed("volumeReadFailed") }
        return try .init(current: 35, maximum: 100)
    }
    func setVolume(displayID: String, rawValue: Int) async throws -> MonitorVolumeReading {
        throw PreviewFailure(description: "Preview must not send volume changes")
    }
}

@MainActor
private final class PreviewPasteboard: ClipboardPasteboardClient {
    var changeCount: Int { 0 }
    var accessState: ClipboardAccessState { .allowed }
    func requestAccess() -> ClipboardAccessState { .allowed }
    func readSupportedContents() throws -> ClipboardRawContents { .init(items: []) }
    func write(_ payload: ClipboardPayload) throws -> Int { 0 }
    func cleanFormatting() throws -> ClipboardCleanFormattingOutcome { .noText }
}

@MainActor
private final class PreviewClipboardSource: ClipboardSourceApplicationProviding {
    func currentSourceApplication() -> ClipboardSourceApplication? { nil }
}

private actor PreviewHistory: ClipboardHistoryPersisting {
    func load() async throws -> [ClipboardItem] { [] }
    func save(_ items: [ClipboardItem]) async throws {}
}

/// Native offscreen rendering of production views. All audio, DDC, keys, and
/// clipboard dependencies are inert fixtures; settings are never loaded or saved.
@main
private enum MonitorVolumePreview {
    @MainActor
    static func main() async {
        do {
            guard let outputPath = CommandLine.arguments.dropFirst().first, outputPath.hasPrefix("/") else {
                throw PreviewFailure(description: "Pass an absolute output directory for native previews")
            }
            let output = URL(fileURLWithPath: outputPath, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            NSApp.finishLaunching()
            let model = try await makeModel(unavailable: false)
            let unavailable = try await makeModel(unavailable: true)
            defer { model.stop(); unavailable.stop() }
            let settings = AppSettingsModel(
                store: UserDefaultsSettingsStore(suiteName: "TopDrop.preview.\(UUID().uuidString)"))
            var value = AppSettings()
            value.monitorVolume = .init(enabled: true, keyboardEnabled: true)
            settings.replace(with: value)
            // didLoad stays false, so replace cannot persist any preferences.
            try await render(
                MonitorSettingsView(settings: settings, monitor: model),
                size: NSSize(width: 820, height: 820), dark: false,
                to: output.appendingPathComponent("settings-light.png"))
            try await render(
                MonitorSettingsView(settings: settings, monitor: model),
                size: NSSize(width: 820, height: 820), dark: true,
                to: output.appendingPathComponent("settings-dark.png"))
            let clipboard = ClipboardMonitor(
                pasteboard: PreviewPasteboard(), sourceApplications: PreviewClipboardSource(),
                historyStore: PreviewHistory())
            try await render(
                MenuBarView(
                    clipboard: clipboard, launchAtLogin: LaunchAtLoginManager(), monitorVolume: model,
                    toggleTray: {}, cleanClipboard: {}, toggleClipboardPause: {}, showSettings: {}, quit: {}),
                size: NSSize(width: 300, height: 360), dark: false,
                to: output.appendingPathComponent("menu.png"), useFittingHeight: true)
            try await render(
                MonitorSettingsView(settings: settings, monitor: unavailable),
                size: NSSize(width: 820, height: 820), dark: false,
                to: output.appendingPathComponent("unavailable.png"))
            print("Rendered four production SwiftUI views offscreen with fixture hardware state: \(output.path)")
        } catch {
            print("Native monitor preview failed: \(error)")
            exit(1)
        }
    }

    @MainActor
    private static func makeModel(unavailable: Bool) async throws -> MonitorVolumeModel {
        let model = MonitorVolumeModel(
            client: PreviewClient(unavailable: unavailable), audio: PreviewAudio(), keys: PreviewKeys(),
            ownership: PreviewOwnership())
        model.apply(.init(enabled: true, keyboardEnabled: true))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.isBusy {
            if ContinuousClock.now > deadline { throw PreviewFailure(description: "Preview model did not settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard unavailable ? !model.canControl : model.canControl else {
            throw PreviewFailure(description: "Unexpected preview model state: \(model.status)")
        }
        model.refreshPowerControls()
        while model.powerBusy { try await Task.sleep(for: .milliseconds(10)) }
        return model
    }

    @MainActor
    private static func render<Content: View>(
        _ content: Content, size: NSSize, dark: Bool, to url: URL, useFittingHeight: Bool = false
    ) async throws {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let host = NSHostingView(
            rootView: content.environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: size.width).background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        // Never order this window on screen or activate the preview application.
        host.layoutSubtreeIfNeeded()
        // Production onAppear refresh includes one 200 ms recovery interval.
        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        if useFittingHeight {
            let height = max(1, ceil(host.fittingSize.height))
            window.setContentSize(NSSize(width: size.width, height: height))
            host.frame.size = NSSize(width: size.width, height: height)
            host.layoutSubtreeIfNeeded()
        }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw PreviewFailure(description: "No native bitmap for \(url.lastPathComponent)")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]), png.count > 1024 else {
            throw PreviewFailure(description: "Empty native render for \(url.lastPathComponent)")
        }
        try png.write(to: url)
        window.close()
        print("\(url.lastPathComponent): \(bitmap.pixelsWide) × \(bitmap.pixelsHigh), \(png.count) bytes")
    }
}
