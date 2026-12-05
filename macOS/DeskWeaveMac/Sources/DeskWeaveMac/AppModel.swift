import AppKit
import CoreGraphics
import Foundation
import Network
import ServiceManagement
import VirtualDisplayBridge

struct ConnectedDevice: Identifiable {
    let serial: String
    let name: String
    var id: String { serial }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isTabletConnected = false
    @Published private(set) var isPaused = false
    @Published private(set) var status = "Connect your tablet by USB"
    @Published private(set) var statistics = "Waiting for stream"
    @Published private(set) var deviceName = "No tablet"
    @Published private(set) var availableDevices: [ConnectedDevice] = []
    @Published private(set) var hasMultipleDevices = false
    @Published private(set) var needsTabletInstall = false
    @Published private(set) var needsCapturePermission = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginError: String?
    @Published private(set) var preferredFrameRate = 120
    @Published private(set) var activeFrameRate = 0
    @Published private(set) var fallbackReason: String?
    @Published private(set) var activeTransport: String?
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingExpiresAt: Date?
    @Published private(set) var wirelessStatus = "Wi-Fi is ready for pairing."
    @Published private(set) var hasWirelessPairing = false
    @Published private(set) var touchEnabled = true
    @Published private(set) var audioEnabled = true
    @Published private(set) var hasTouchPermission = false

    private let port: UInt16 = 5901
    private let captureWidth = 1792
    private let captureHeight = 1120
    private let averageBitRate = 12_000_000
    private let androidPackage = "dev.local.padwire.android"
    private let androidActivity = "app.deskweave.android.MainActivity"
    private let requiredAndroidVersion = 5
    private let wirelessService = WirelessService()
    private let inputController = TabletInputController()
    private var virtualDisplay: UnsafeMutableRawPointer?
    private var broadcaster: FrameBroadcaster?
    private var captureService: CaptureService?
    private var monitorTask: Task<Void, Never>?
    private var selectedSerial: String?
    private var preparedSerial: String?
    private var disconnectedAt: Date?
    private var lastPackageCheckAt: Date?
    private var deviceDisplayNames: [String: String] = [:]
    private var installedVersion = 0
    private var isStarting = false
    private var isInstalling = false
    private var isChangingRate = false
    private var isFallingBack = false
    private var installationError: String?

    init() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        selectedSerial = UserDefaults.standard.string(forKey: "PadWire.selectedDevice")
        let savedRate = UserDefaults.standard.integer(forKey: "PadWire.preferredFrameRate")
        preferredFrameRate = savedRate == 60 ? 60 : 120
        touchEnabled = UserDefaults.standard.object(forKey: "PadWire.touchEnabled") as? Bool ?? true
        audioEnabled = UserDefaults.standard.object(forKey: "PadWire.audioEnabled") as? Bool ?? true
        inputController.enabled = touchEnabled
        hasTouchPermission = inputController.hasPermission
        hasWirelessPairing = wirelessService.hasPairing
        wirelessService.onCodeChanged = { [weak self] code, expiry in
            self?.pairingCode = code
            self?.pairingExpiresAt = expiry
        }
        wirelessService.onStatus = { [weak self] message in
            self?.wirelessStatus = message
            self?.hasWirelessPairing = self?.wirelessService.hasPairing ?? false
        }
        wirelessService.onAuthenticated = { [weak self] connection, tabletID in
            Task { await self?.attachWireless(connection, tabletID: tabletID) }
        }
        wirelessService.start()
        monitorTask = Task { await monitorUSB() }
    }

    func beginWirelessPairing() { wirelessService.beginPairing() }

    func setTouchEnabled(_ enabled: Bool) {
        touchEnabled = enabled
        inputController.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: "PadWire.touchEnabled")
        hasTouchPermission = inputController.hasPermission
    }

    func requestTouchPermission() {
        inputController.requestPermission()
        hasTouchPermission = inputController.hasPermission
    }

    func setAudioEnabled(_ enabled: Bool) {
        audioEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "PadWire.audioEnabled")
        broadcaster?.setAudioEnabled(enabled)
        Task { await captureService?.setAudioEnabled(enabled) }
    }

    var wirelessPairingAddress: String { wirelessService.localAddress }
    var wirelessPairingIdentity: String { wirelessService.macID }

    func generateNewPairingCode() { wirelessService.beginPairing() }

    func forgetWirelessPairing() {
        broadcaster?.closeWirelessClients()
        wirelessService.forgetPairing()
        hasWirelessPairing = false
    }

    func connect() {
        isPaused = false
        preparedSerial = nil
        status = "Preparing connection…"
    }

    func disconnect() async {
        isPaused = true
        await stopDisplay()
        fallbackReason = nil
        status = "Disconnected. Choose Resume Connection to reconnect."
    }

    func setPreferredFrameRate(_ rate: Int) async {
        guard (rate == 60 || rate == 120),
              rate != preferredFrameRate || activeFrameRate != rate else { return }
        isChangingRate = true
        preferredFrameRate = rate
        UserDefaults.standard.set(rate, forKey: "PadWire.preferredFrameRate")
        fallbackReason = nil
        await stopDisplay()
        status = "Switching to \(rate) fps…"
        isChangingRate = false
    }

    func shutdown() async {
        monitorTask?.cancel()
        monitorTask = nil
        await stopDisplay()
        wirelessService.stop()
    }

    func selectDevice(_ serial: String) {
        selectedSerial = serial
        UserDefaults.standard.set(serial, forKey: "PadWire.selectedDevice")
        preparedSerial = nil
        lastPackageCheckAt = nil
        hasMultipleDevices = false
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = enabled
            loginError = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginError = error.localizedDescription
        }
    }

    func requestCapturePermission() {
        if CGRequestScreenCaptureAccess() {
            status = "Screen Recording allowed. Restart PadWire if macOS asks."
        } else {
            status = "Allow PadWire in System Settings → Privacy & Security → Screen Recording."
        }
    }

    func openDisplaySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        }
    }

    func installTabletApp() async {
        guard let serial = selectedSerial, !isInstalling else { return }
        guard let apk = Bundle.main.url(forResource: "PadWire", withExtension: "apk") else {
            status = "The tablet installer is missing from PadWire.app."
            return
        }
        isInstalling = true
        status = "Installing PadWire on the tablet…"
        let result = await ADBRunner.run(["-s", serial, "install", "-r", apk.path], timeout: 90)
        isInstalling = false
        if result.succeeded {
            installedVersion = requiredAndroidVersion
            needsTabletInstall = false
            installationError = nil
            lastPackageCheckAt = nil
            preparedSerial = nil
            status = "Tablet app installed. Preparing display…"
        } else {
            installationError = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            status = "Installation failed. \(installationError ?? "Check the tablet.")"
        }
    }

    private func monitorUSB() async {
        while !Task.isCancelled {
            let result = await ADBRunner.run(["devices", "-l"])
            if result.succeeded {
                await processDeviceList(result.output)
            } else {
                await processDeviceList("")
                status = "USB service unavailable. \(result.output)"
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func processDeviceList(_ output: String) async {
        hasTouchPermission = inputController.hasPermission
        var authorized: [ConnectedDevice] = []
        var hasUnauthorized = false
        for line in output.split(whereSeparator: \.isNewline).dropFirst() {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2 else { continue }
            if fields[1] == "unauthorized" {
                hasUnauthorized = true
                continue
            }
            guard fields[1] == "device" else { continue }
            let model = fields.first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
                ?? "Android tablet"
            authorized.append(ConnectedDevice(serial: fields[0], name: model))
        }

        availableDevices = authorized.map {
            ConnectedDevice(serial: $0.serial, name: deviceDisplayNames[$0.serial] ?? $0.name)
        }
        let preferred = authorized.first(where: { $0.serial == selectedSerial })
        let device = preferred ?? (authorized.count == 1 ? authorized.first : nil)
        hasMultipleDevices = device == nil && authorized.count > 1

        guard let device else {
            needsTabletInstall = false
            needsCapturePermission = false
            if activeTransport == "Wi-Fi" {
                disconnectedAt = nil
                preparedSerial = nil
                deviceName = "Paired tablet"
                status = "Connected over Wi-Fi"
                return
            }
            if isRunning {
                if disconnectedAt == nil { disconnectedAt = Date() }
                if Date().timeIntervalSince(disconnectedAt!) >= 30 {
                    await stopDisplay()
                }
            }
            preparedSerial = nil
            isTabletConnected = false
            activeTransport = nil
            deviceName = "No tablet"
            status = hasMultipleDevices
                ? "Choose a tablet from the menu."
                : hasUnauthorized
                    ? "Unlock the tablet and allow USB debugging."
                    : isRunning ? "USB disconnected. Reconnecting…" : "Connect your tablet by USB."
            return
        }

        disconnectedAt = nil
        if selectedSerial != device.serial {
            selectDevice(device.serial)
        }
        if deviceDisplayNames[device.serial] == nil {
            let marketName = await ADBRunner.run([
                "-s", device.serial, "shell", "getprop", "ro.product.marketname"
            ])
            let name = marketName.output.isEmpty ? device.name : marketName.output
            deviceDisplayNames[device.serial] = name
            availableDevices = authorized.map {
                ConnectedDevice(serial: $0.serial, name: deviceDisplayNames[$0.serial] ?? $0.name)
            }
        }
        deviceName = deviceDisplayNames[device.serial] ?? device.name
        if isPaused {
            status = "Disconnected. Choose Resume Connection to reconnect."
            return
        }
        if isInstalling || isChangingRate || isFallingBack { return }

        if lastPackageCheckAt == nil || Date().timeIntervalSince(lastPackageCheckAt!) > 10 {
            let package = await ADBRunner.run([
                "-s", device.serial, "shell", "dumpsys", "package", androidPackage
            ])
            guard package.succeeded else {
                status = "Could not check the tablet app. \(package.output)"
                return
            }
            if let marker = package.output.range(of: "versionCode=") {
                let digits = package.output[marker.upperBound...].prefix(while: { $0.isNumber })
                installedVersion = Int(digits) ?? 0
            } else {
                installedVersion = 0
            }
            lastPackageCheckAt = Date()
        }
        needsTabletInstall = installedVersion < requiredAndroidVersion
        if needsTabletInstall {
            status = installationError.map { "Installation failed. \($0)" }
                ?? (installedVersion == 0
                    ? "Install PadWire on the tablet."
                    : "Update PadWire on the tablet.")
            return
        }

        needsCapturePermission = !CGPreflightScreenCaptureAccess()
        if needsCapturePermission {
            status = "Allow Screen Recording for PadWire."
            return
        }

        if !isRunning {
            guard await startRequestedDisplay() else { return }
        }

        let reverse = await ADBRunner.run(["-s", device.serial, "reverse", "--list"])
        let mapping = "tcp:\(port) tcp:\(port)"
        if preparedSerial != device.serial || !reverse.output.contains(mapping) {
            let usbToken: Data
            do { usbToken = try PairCrypto.random(count: 32) }
            catch { status = "Could not secure USB input: \(error.localizedDescription)"; return }
            broadcaster?.setUSBToken(usbToken)
            let tokenHex = usbToken.map { String(format: "%02x", $0) }.joined()
            let forwarded = await ADBRunner.run([
                "-s", device.serial, "reverse", "tcp:\(port)", "tcp:\(port)"
            ])
            guard forwarded.succeeded else {
                status = "Could not prepare USB forwarding. \(forwarded.output)"
                return
            }
            let launched = await ADBRunner.run([
                "-s", device.serial, "shell", "am", "start",
                "-n", "\(androidPackage)/\(androidActivity)",
                "--ez", "padwire_auto_connect", "true",
                "--es", "padwire_usb_token", tokenHex
            ])
            guard launched.succeeded else {
                status = "Unlock the tablet to open PadWire. \(launched.output)"
                return
            }
            preparedSerial = device.serial
            status = "Connecting to \(deviceName)…"
        } else {
            status = activeTransport == "USB"
                ? "Connected over USB"
                : "Waiting for PadWire on the tablet."
        }
    }

    private func startRequestedDisplay() async -> Bool {
        if await startDisplay(at: preferredFrameRate) { return true }
        guard preferredFrameRate == 120 else { return false }
        let reason = status
        try? await Task.sleep(for: .milliseconds(250))
        guard await startDisplay(at: 60) else { return false }
        fallbackReason = "120 fps unavailable on Mac: \(reason)"
        return true
    }

    private func attachWireless(_ connection: NWConnection, tabletID: String) async {
        guard !isPaused, availableDevices.isEmpty else {
            connection.cancel()
            return
        }
        if !isRunning {
            guard await startRequestedDisplay() else {
                connection.cancel()
                return
            }
        }
        hasWirelessPairing = true
        deviceName = "Paired tablet"
        broadcaster?.attachAuthenticatedWireless(connection)
        status = "Connected over Wi-Fi"
    }

    private func decoderRejectedRate() {
        guard activeFrameRate == 120 && !isFallingBack else { return }
        isFallingBack = true
        Task {
            await stopDisplay()
            try? await Task.sleep(for: .milliseconds(250))
            if await startDisplay(at: 60) {
                fallbackReason = "The tablet rejected 120 fps."
                status = "Using 60 fps fallback."
            }
            isFallingBack = false
        }
    }

    private func startDisplay(at frameRate: Int) async -> Bool {
        guard !isRunning && !isStarting else { return isRunning }
        isStarting = true
        defer { isStarting = false }
        status = "Creating second display…"
        guard SSVVirtualDisplayAPIAvailable() else {
            status = "This macOS version cannot create the virtual display."
            return false
        }
        guard let display = SSVCreateVirtualDisplay(
            UInt32(captureWidth), UInt32(captureHeight), Double(frameRate)
        ) else {
            status = "macOS could not create the second display."
            return false
        }
        virtualDisplay = display
        let displayID = SSVVirtualDisplayID(display)
        inputController.useDisplay(displayID)
        let broadcaster = FrameBroadcaster(
            statusHandler: { [weak self] usb, wireless in
                self?.isTabletConnected = usb + wireless > 0
                self?.activeTransport = usb > 0 ? "USB" : wireless > 0 ? "Wi-Fi" : nil
                if usb > 0 {
                    self?.broadcaster?.closeWirelessClients()
                    self?.status = "Connected over USB"
                } else if wireless > 0 {
                    self?.status = "Connected over Wi-Fi"
                }
            },
            unsupportedRateHandler: { [weak self] in
                self?.decoderRejectedRate()
            },
            controlHandler: { [weak self] type, payload in
                guard let self else { return }
                if type == 2 { self.inputController.handleTouch(payload) }
                else if type == 3 { self.inputController.handleGesture(payload) }
                else if type == 255 { self.inputController.connectionEnded() }
            }
        )
        broadcaster.setAudioEnabled(audioEnabled)
        do {
            try broadcaster.start(port: port)
        } catch {
            SSVReleaseVirtualDisplay(display)
            virtualDisplay = nil
            inputController.useDisplay(nil)
            status = "Could not open display stream: \(error.localizedDescription)"
            return false
        }
        self.broadcaster = broadcaster
        let captureService = CaptureService(broadcaster: broadcaster, audioEnabled: audioEnabled) {
            [weak self] captured, encoded, kbps in
            self?.statistics = "\(captured) captured · \(encoded) encoded fps · \(kbps) kbit/s"
        }
        self.captureService = captureService
        isRunning = true
        activeFrameRate = frameRate
        do {
            try await Task.sleep(for: .milliseconds(700))
            guard isRunning && virtualDisplay != nil && !isPaused else {
                return false
            }
            try await captureService.start(
                displayID: displayID,
                width: captureWidth,
                height: captureHeight,
                framesPerSecond: frameRate,
                averageBitRate: averageBitRate
            )
            return true
        } catch {
            let message = "Capture failed: \(error.localizedDescription)"
            await stopDisplay()
            status = message
            return false
        }
    }

    private func stopDisplay() async {
        guard isRunning || virtualDisplay != nil else { return }
        await captureService?.stop()
        captureService = nil
        broadcaster?.stop()
        broadcaster = nil
        inputController.useDisplay(nil)
        if let virtualDisplay {
            SSVReleaseVirtualDisplay(virtualDisplay)
            self.virtualDisplay = nil
        }
        isRunning = false
        isTabletConnected = false
        activeTransport = nil
        activeFrameRate = 0
        preparedSerial = nil
        statistics = "Waiting for stream"
    }
}
