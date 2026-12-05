import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class TabletInputController {
    var enabled = true {
        didSet { if !enabled { releaseButton() } }
    }
    private var displayID: CGDirectDisplayID?
    private var buttonDown = false
    private var lastPoint = CGPoint.zero
    private var zoomRemainder = 0.0
    private var rotationRemainder = 0.0

    var hasPermission: Bool { AXIsProcessTrusted() }

    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func useDisplay(_ id: CGDirectDisplayID?) {
        releaseButton()
        displayID = id
        zoomRemainder = 0
        rotationRemainder = 0
    }

    func connectionEnded() { releaseButton() }

    func handleTouch(_ payload: Data) {
        guard enabled, hasPermission, payload.count == 16, let displayID else { return }
        let bytes = [UInt8](payload)
        let phase = bytes[0]
        let tool = bytes[1]
        let button = bytes[2]
        let x = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let y = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        let pressure = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        let tiltX = Int16(bitPattern: UInt16(bytes[10]) << 8 | UInt16(bytes[11]))
        let tiltY = Int16(bitPattern: UInt16(bytes[12]) << 8 | UInt16(bytes[13]))
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let point = CGPoint(x: bounds.minX + CGFloat(x) / 65535 * bounds.width,
                            y: bounds.minY + CGFloat(y) / 65535 * bounds.height)
        lastPoint = point

        if phase == 4 { // Stylus hover.
            postMouse(.mouseMoved, at: point, pressure: pressure, tiltX: tiltX,
                      tiltY: tiltY, stylus: tool != 0)
            return
        }
        if button & 1 != 0 && phase == 0 { // Side button or eraser.
            postMouse(.rightMouseDown, at: point, pressure: pressure,
                      tiltX: tiltX, tiltY: tiltY, stylus: tool != 0)
            postMouse(.rightMouseUp, at: point, pressure: 0,
                      tiltX: tiltX, tiltY: tiltY, stylus: tool != 0)
            return
        }
        switch phase {
        case 0:
            guard !buttonDown else { return }
            buttonDown = true
            postMouse(.leftMouseDown, at: point, pressure: pressure,
                      tiltX: tiltX, tiltY: tiltY, stylus: tool != 0)
        case 1:
            postMouse(buttonDown ? .leftMouseDragged : .mouseMoved, at: point,
                      pressure: pressure, tiltX: tiltX, tiltY: tiltY, stylus: tool != 0)
        case 2, 3:
            releaseButton()
        default: break
        }
    }

    func handleGesture(_ payload: Data) {
        guard enabled, hasPermission, payload.count == 8 else { return }
        let bytes = [UInt8](payload)
        let kind = bytes[0]
        let dx = Int16(bitPattern: UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
        let dy = Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        switch kind {
        case 1: // Pixel scroll, sent in both axes.
            if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                   wheelCount: 2, wheel1: Int32(-dy),
                                   wheel2: Int32(-dx), wheel3: 0) {
                event.post(tap: .cghidEventTap)
            }
        case 2: // Pinch is mapped to each app's discrete zoom commands.
            guard app == "com.apple.Safari" || app == "com.apple.Preview" else { return }
            zoomRemainder += Double(dy) / 1000
            let flags: CGEventFlags = app == "com.apple.Preview" ?
                [.maskCommand, .maskAlternate] : [.maskCommand]
            while abs(zoomRemainder) >= 0.13 {
                postKey(zoomRemainder > 0 ? 24 : 27, flags: flags)
                zoomRemainder += zoomRemainder > 0 ? -0.13 : 0.13
            }
        case 3: // Preview rotates in 90-degree steps.
            guard app == "com.apple.Preview" else { return }
            rotationRemainder += Double(dy) / 100
            while abs(rotationRemainder) >= 45 {
                postKey(rotationRemainder > 0 ? 15 : 37, flags: .maskCommand)
                rotationRemainder += rotationRemainder > 0 ? -90 : 90
            }
        case 4: // Safari history navigation.
            guard app == "com.apple.Safari", abs(dx) >= 80 else { return }
            postKey(dx > 0 ? 33 : 30, flags: .maskCommand)
        case 5: // Two-finger tap opens the context menu.
            postMouse(.rightMouseDown, at: lastPoint, pressure: 0,
                      tiltX: 0, tiltY: 0, stylus: false)
            postMouse(.rightMouseUp, at: lastPoint, pressure: 0,
                      tiltX: 0, tiltY: 0, stylus: false)
        default: break
        }
    }

    private func releaseButton() {
        guard buttonDown else { return }
        buttonDown = false
        postMouse(.leftMouseUp, at: lastPoint, pressure: 0,
                  tiltX: 0, tiltY: 0, stylus: false)
    }

    private func postMouse(_ type: CGEventType, at point: CGPoint, pressure: UInt16,
                           tiltX: Int16, tiltY: Int16, stylus: Bool) {
        let mouseButton: CGMouseButton = (type == .rightMouseDown || type == .rightMouseUp)
            ? .right : .left
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: mouseButton) else { return }
        if stylus {
            let value = Double(pressure) / 65535
            event.setDoubleValueField(.mouseEventPressure, value: value)
            event.setDoubleValueField(.tabletEventPointPressure, value: value)
            event.setDoubleValueField(.tabletEventTiltX, value: Double(tiltX) / 32767)
            event.setDoubleValueField(.tabletEventTiltY, value: Double(tiltY) / 32767)
        }
        event.post(tap: .cghidEventTap)
    }

    private func postKey(_ key: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }
}
