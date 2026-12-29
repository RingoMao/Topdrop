import SwiftUI
import TopDropCore

struct MonitorSettingsView: View {
    @ObservedObject var settings: AppSettingsModel
    @ObservedObject var monitor: MonitorVolumeModel

    var body: some View {
        Form {
            Section("Monitor volume") {
                Toggle("Enable monitor volume control", isOn: settings.binding(for: \.monitorVolume.enabled))
                LabeledContent("Current sound output", value: monitor.output?.name ?? "Unavailable")
                Picker("Monitor for this output", selection: association) {
                    Text("Automatic").tag("")
                    if let saved = savedAssociation,
                        !monitor.displays.contains(where: { $0.identity.uuid == saved.uuid })
                    {
                        Text("\(saved.name) · disconnected").tag(saved.uuid)
                    }
                    ForEach(monitor.displays) { display in
                        Text(displayLabel(display)).tag(display.identity.uuid)
                            .disabled(!display.ddcSupported)
                    }
                }
                .disabled(!monitor.canAssociate)
                Text(
                    "Always follows the sound output selected in macOS. Choose a monitor here only to correct its association with this output."
                )
                .font(.caption).foregroundStyle(.secondary)
                MonitorVolumeControl(monitor: monitor)
                HStack {
                    Text(monitor.status).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("Refresh") { monitor.refresh() }
                        .disabled(!monitor.enabled)
                }
                if let updated = monitor.lastUpdated {
                    LabeledContent("Last read from monitor") { Text(updated, style: .time) }
                }
            }
            Section("Display power") {
                MonitorPowerControl(monitor: monitor)
                Text(
                    "Turn off an individual monitor while its cable stays connected. Press its physical power button to turn it back on. macOS may keep its desktop active; this does not disconnect the display or guarantee GPU savings."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Keyboard") {
                Toggle("Use keyboard volume keys", isOn: keyboardEnabled)
                    .disabled(!monitor.enabled)
                if settings.value.monitorVolume.keyboardEnabled, let message = monitor.keyboardStatus {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    Button("Allow / Recheck Volume Keys") { monitor.requestKeyboardPermission() }
                        .disabled(!monitor.enabled)
                }
                Text(
                    "Volume keys control the current monitor. With Mac speakers or headphones selected, macOS handles the keys normally. Option–Shift adjusts in smaller steps."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Text(
                    "Requires DDC/CI volume support from the monitor and its connection. Enable DDC/CI in the monitor’s own settings if necessary. Refresh reads its current volume; reconnecting never restores an old volume."
                )
                Text(
                    "If another display app handles volume keys, turn off that app’s volume-key control to avoid duplicate adjustments."
                )
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear {
            monitor.controlsOpened(); monitor.refreshPowerControls()
        }
    }

    private var savedAssociation: MonitorDisplayIdentity? {
        guard let uid = monitor.output?.uid else { return nil }
        return settings.value.monitorVolume.associations[uid]
    }

    private var association: Binding<String> {
        Binding(
            get: { savedAssociation?.uuid ?? "" },
            set: { uuid in
                guard let output = monitor.output, monitor.canAssociate else { return }
                let identity = monitor.displays.first(where: { $0.identity.uuid == uuid })?.identity
                settings.update { $0.monitorVolume.associations[output.uid] = identity }
            }
        )
    }

    private var keyboardEnabled: Binding<Bool> {
        Binding(
            get: { settings.value.monitorVolume.keyboardEnabled },
            set: { enabled in
                settings.update { $0.monitorVolume.keyboardEnabled = enabled }
                if enabled { monitor.requestKeyboardPermission() }
            }
        )
    }

    private func displayLabel(_ display: MonitorDisplay) -> String {
        let identity = display.identity
        let duplicateName = monitor.displays.filter { $0.identity.name == identity.name }.count > 1
        let suffix =
            duplicateName
            ? " · \(identity.serial == 0 ? String(identity.uuid.prefix(8)) : String(identity.serial))" : ""
        return identity.name + suffix + (display.ddcSupported ? "" : " · DDC unavailable")
    }
}

struct MonitorVolumeControl: View {
    @ObservedObject var monitor: MonitorVolumeModel

    var body: some View {
        HStack(spacing: 10) {
            Button(action: monitor.toggleMute) {
                Image(systemName: monitor.volume <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(monitor.volume <= 0 ? "Unmute monitor" : "Mute monitor")
            .help(monitor.canMute ? "Mute or restore monitor volume" : "Use the slider to raise volume")
            .disabled(!monitor.canControl || !monitor.canMute)
            Slider(
                value: Binding(get: { monitor.volume }, set: { monitor.setVolume($0) }),
                in: 0...100
            )
            .accessibilityLabel("Monitor volume")
            .disabled(!monitor.canControl)
            Text(monitor.canControl ? "\(Int(monitor.volume.rounded()))%" : "—")
                .monospacedDigit().frame(width: 42, alignment: .trailing)
                .foregroundStyle(monitor.canControl ? .primary : .secondary)
        }
    }
}

struct MonitorPowerControl: View {
    @ObservedObject var monitor: MonitorVolumeModel
    @State private var pending: MonitorDisplay?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(monitor.powerDisplays) { display in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(display.identity.name).lineLimit(2)
                        Spacer()
                        Button("Turn Off…") { pending = display }
                            .disabled(!monitor.canPowerOff(display))
                            .accessibilityLabel("Turn off \(display.identity.name)")
                    }
                    Text(monitor.powerStatuses[display.id] ?? "Checking power support…")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                if !monitor.powerDiscoveryStatus.isEmpty {
                    Text(monitor.powerDiscoveryStatus).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Displays") { monitor.refreshPowerControls() }
                    .disabled(monitor.powerBusy)
            }
        }
        .alert(
            "Turn off \(pending?.identity.name ?? "monitor")?",
            isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending
        ) { display in
            Button("Turn Off", role: .destructive) {
                monitor.powerOff(display); pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { _ in
            Text(
                "Press the monitor’s physical power button to turn it back on. If this is your only visible screen, it will go dark until you do so. Its desktop and HDMI audio may remain selected in macOS."
            )
        }
    }
}
