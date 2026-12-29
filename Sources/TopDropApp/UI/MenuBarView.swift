@preconcurrency import AppKit
import SwiftUI
import TopDropCore

struct MenuBarView: View {
    @ObservedObject var clipboard: ClipboardMonitor
    @ObservedObject var launchAtLogin: LaunchAtLoginManager
    @ObservedObject var monitorVolume: MonitorVolumeModel
    let toggleTray: () -> Void
    let cleanClipboard: () -> Void
    let toggleClipboardPause: () -> Void
    let showSettings: () -> Void
    let quit: () -> Void
    var showWindowLayouts: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("TopDrop").font(.headline)
                    Text("Ready at the top edge").font(.caption).foregroundStyle(.secondary)
                }
            }

            Button("Open TopDrop", action: toggleTray)
                .buttonStyle(MonochromeProminentButtonStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Clean Clipboard Formatting", action: cleanClipboard)
            Button(
                clipboard.isPaused ? "Resume Clipboard History" : "Pause Clipboard History",
                action: toggleClipboardPause
            )
            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                )
            )

            if monitorVolume.enabled {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(monitorVolume.output?.name ?? "Monitor volume").font(.subheadline.weight(.medium))
                    MonitorVolumeControl(monitor: monitorVolume)
                    Text(monitorVolume.status).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()
            Button("Window Layouts…", action: showWindowLayouts)
            DisclosureGroup("Display Power") {
                MonitorPowerControl(monitor: monitorVolume)
                    .padding(.top, 6)
                    .onAppear { monitorVolume.refreshPowerControls() }
            }
            Divider()
            HStack {
                Button("Settings…", action: showSettings)
                Spacer()
                Button("Quit", action: quit)
            }
        }
        .padding(14)
        .frame(width: 300)
        .tint(.primary)
    }
}
