import AppKit
import SwiftUI

@main
struct DeskWeaveApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            Text("PadWire · \(model.deviceName)")
            Text(model.status)
            if let activeTransport = model.activeTransport {
                Text("Connection: \(activeTransport)")
            }
            Text("\(model.preferredFrameRate) fps selected · \(model.activeFrameRate) fps active")
            if model.isTabletConnected {
                Text(model.statistics)
            }
            if let fallbackReason = model.fallbackReason {
                Text(fallbackReason)
            }

            Divider()

            Toggle("Tablet Touch", isOn: Binding(
                get: { model.touchEnabled },
                set: { model.setTouchEnabled($0) }
            ))
            if model.touchEnabled && !model.hasTouchPermission {
                Button("Allow Touch Control…") { model.requestTouchPermission() }
            }
            Toggle("Send Audio to Tablet", isOn: Binding(
                get: { model.audioEnabled },
                set: { model.setAudioEnabled($0) }
            ))

            Divider()

            Button("Pair Tablet over Wi-Fi…") {
                model.beginWirelessPairing()
                openWindow(id: "pairing")
            }
            if model.hasWirelessPairing {
                Button("Forget Wi-Fi Pairing") {
                    model.forgetWirelessPairing()
                }
            }

            Divider()

            if model.needsTabletInstall {
                Button("Install PadWire on Tablet…") {
                    Task { await model.installTabletApp() }
                }
            }

            if model.isRunning && !model.isPaused {
                Button("Disconnect") {
                    Task { await model.disconnect() }
                }
            }

            if !model.isRunning || model.isPaused || !model.isTabletConnected {
                Button(model.isPaused ? "Resume Connection" :
                    model.isRunning ? "Reconnect Tablet" : "Connect") {
                    model.connect()
                }
                .disabled(model.needsTabletInstall || model.hasMultipleDevices)
            }

            Menu("Refresh Rate") {
                Button {
                    Task { await model.setPreferredFrameRate(120) }
                } label: {
                    if model.preferredFrameRate == 120 {
                        Label("120 fps", systemImage: "checkmark")
                    } else {
                        Text("120 fps")
                    }
                }
                Button {
                    Task { await model.setPreferredFrameRate(60) }
                } label: {
                    if model.preferredFrameRate == 60 {
                        Label("60 fps", systemImage: "checkmark")
                    } else {
                        Text("60 fps")
                    }
                }
            }

            if model.needsCapturePermission {
                Button("Allow Screen Recording…") {
                    model.requestCapturePermission()
                }
            }

            if model.hasMultipleDevices {
                Menu("Choose Tablet") {
                    ForEach(model.availableDevices) { device in
                        Button(device.name) { model.selectDevice(device.serial) }
                    }
                }
            }

            Divider()
            Button("Open Display Settings…") {
                model.openDisplaySettings()
            }
            SettingsLink { Text("Settings…") }
            Button("Quit PadWire") {
                Task {
                    await model.shutdown()
                    NSApplication.shared.terminate(nil)
                }
            }
        } label: {
            Image(nsImage: menuIcon)
                .accessibilityLabel("PadWire: \(model.status)")
        }

        Settings {
            PadWireSettingsView(model: model)
                .frame(width: 440)
        }

        Window("Pair over Wi-Fi", id: "pairing") {
            WirelessPairingView(model: model)
                .frame(width: 390)
        }
    }

    private var menuIcon: NSImage {
        let icon = NSImage(named: "PadWireMenu")
            ?? NSImage(systemSymbolName: "display.2", accessibilityDescription: "PadWire")!
        icon.isTemplate = true
        icon.size = NSSize(width: 18, height: 18)
        return icon
    }
}

private struct PadWireSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "display.2")
                    .font(.system(size: 28))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading) {
                    Text("PadWire").font(.title2.weight(.semibold))
                    Text("A second display over USB or Wi-Fi").foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Connection").font(.headline)
                Text(model.status)
                Text("USB is preferred when connected. To use Wi-Fi, pair once with the code shown in PadWire's menu, then open PadWire on the tablet while both devices are on the same local network.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Launch PadWire when I sign in", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            Toggle("Tablet Touch", isOn: Binding(
                get: { model.touchEnabled },
                set: { model.setTouchEnabled($0) }
            ))
            Toggle("Send Audio to Tablet", isOn: Binding(
                get: { model.audioEnabled },
                set: { model.setAudioEnabled($0) }
            ))
            if let loginError = model.loginError {
                Text(loginError).foregroundStyle(.red)
            }

            Divider()
            Text("PadWire captures its virtual display and, when enabled, mirrors Mac audio to the tablet. Touch requires Accessibility permission. Wi-Fi streaming is encrypted and limited to paired tablets.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }
}

private struct WirelessPairingView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Pair your tablet", systemImage: "wifi")
                .font(.title2.weight(.semibold))
            Text("On the tablet, open PadWire, choose Pair over Wi-Fi, select this Mac, and enter the code below.")
                .foregroundStyle(.secondary)
            if let code = model.pairingCode, let expiry = model.pairingExpiresAt {
                Text(code)
                    .font(.system(size: 39, weight: .semibold, design: .monospaced))
                    .tracking(4)
                    .textSelection(.enabled)
                    .accessibilityLabel("Pairing code \(code)")
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Expires in \(max(0, Int(expiry.timeIntervalSince(context.date)))) seconds")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Generate a new code to pair another tablet.")
                    .foregroundStyle(.secondary)
            }
            Text("Manual address: \(model.wirelessPairingAddress):5902")
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Text("Mac identity: \(model.wirelessPairingIdentity)")
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Text(model.wirelessStatus)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Generate New Code") { model.generateNewPairingCode() }
        }
        .padding(24)
    }
}
